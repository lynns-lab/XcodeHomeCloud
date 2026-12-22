import CryptoKit
import Foundation
import SecretsManagerKit
import Security
import XcodeRunnerHostProtocol

/// A reference to an identity on the manager. Two certificates can have the same common name.
package struct DeveloperIdentity: Codable, Equatable, Identifiable, Sendable {
    package let name: String
    package let id: String
    package private(set) var teamID: String?
    package private(set) var expiration: Date?
    private(set) var selector: String?

    init?(_ certificates: [SecCertificate]) {
        // TN3127 identifies Developer ID Application by both the leaf and issuer extensions.
        func hasExtension(_ oid: String, on certificate: SecCertificate) -> Bool {
            let values = SecCertificateCopyValues(certificate, [oid] as CFArray, nil) as? [String: Any]
            return values?[oid] != nil
        }
        guard let certificate = certificates.first, hasExtension("1.2.840.113635.100.6.1.13", on: certificate),
              let summary = SecCertificateCopySubjectSummary(certificate) as String? else { return nil }
        var anchors: CFArray?
        var trust: SecTrust?
        guard SecTrustCopyAnchorCertificates(&anchors) == errSecSuccess, let roots = anchors as? [SecCertificate],
              let policy = SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil),
              SecTrustCreateWithCertificates(certificates as CFArray, policy, &trust) == errSecSuccess,
              let trust else { return nil }
        let apple = roots.filter { (SecCertificateCopySubjectSummary($0) as String?)?.hasPrefix("Apple Root CA") == true }
        guard SecTrustSetAnchorCertificates(trust, apple as CFArray) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], chain.count > 1,
              hasExtension("1.2.840.113635.100.6.2.6", on: chain[1]) else { return nil }
        name = summary
        let der = SecCertificateCopyData(certificate) as Data
        id = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined()
        // codesign accepts a SHA-1 certificate selector. Trust is evaluated above.
        selector = Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined()
        let fields = [kSecOIDX509V1SubjectName, kSecOIDX509V1ValidityNotAfter] as CFArray
        if let values = SecCertificateCopyValues(certificate, fields, nil) as? [String: [String: Any]] {
            let subject = values[kSecOIDX509V1SubjectName as String]?[kSecPropertyKeyValue as String] as? [[String: Any]]
            let unit = subject?.first { $0[kSecPropertyKeyLabel as String] as? String == kSecOIDOrganizationalUnitName as String }
            teamID = unit?[kSecPropertyKeyValue as String] as? String
            if let time = values[kSecOIDX509V1ValidityNotAfter as String]?[kSecPropertyKeyValue as String] as? Double {
                expiration = Date(timeIntervalSinceReferenceDate: time)
            }
        }
    }

    package static func preferred(for team: String, in identities: [Self]) -> Self? {
        identities.filter { $0.teamID == team && $0.expiration != nil && $0.selector != nil }
            .max { ($0.expiration ?? .distantPast) < ($1.expiration ?? .distantPast) }
    }

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    package static func installed() throws -> [Self] {
        try identityPairs().map(\.0).sorted { $0.id < $1.id }
    }

    private static func identityPairs() throws -> [(Self, SecIdentity)] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassIdentity, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let identities = result as? [SecIdentity] else {
            throw HostSettingsError("Could not list signing identities on the manager (OSStatus \(status)).")
        }
        var available: [(Self, SecIdentity)] = []
        for item in identities {
            var certificate: SecCertificate?
            let status = SecIdentityCopyCertificate(item, &certificate)
            guard status == errSecSuccess, let certificate else {
                throw HostSettingsError("Could not read a signing certificate (OSStatus \(status)).")
            }
            if let identity = Self([certificate]), !available.contains(where: { $0.0 == identity }) {
                available.append((identity, item))
            }
        }
        return available
    }
}

/// A PKCS#12 transfer, held in memory or inside an app-scoped Keychain item.
/// No user password or filesystem copy is required.
struct ReleaseIdentity: Codable, Sendable {
    let data: Data
    let password: String
    var expiration: Date? = nil

    static func export(_ identity: SecIdentity, expiration: Date? = nil) throws -> Self {
        let password = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        let passphrase = password as CFString
        var parameters = SecItemImportExportKeyParameters()
        parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
        parameters.passphrase = Unmanaged.passUnretained(passphrase)
        var result: CFData?
        let status = withExtendedLifetime(passphrase) {
            SecItemExport(identity, .formatPKCS12, [], &parameters, &result)
        }
        guard status == errSecSuccess, let result else {
            throw HostSettingsError("Could not export the Developer ID private key (OSStatus \(status)). Check Keychain access and whether the key is exportable.")
        }
        return Self(data: result as Data, password: password, expiration: expiration)
    }

    func install(matching id: String) throws {
        let type = "Developer ID Application"
        let certificates = try SigningUpdate.importIdentity(data, password: password, install: false, type: type)
        guard DeveloperIdentity(certificates)?.id == id else {
            throw HostSettingsError("The Developer ID certificate is invalid, expired or changed.")
        }
        _ = try SigningUpdate.importIdentity(data, password: password, install: true, type: type)
    }
}

extension DeveloperIdentity {
    static func transfer(_ fingerprint: String) throws -> ReleaseIdentity {
        guard let item = try identityPairs().first(where: { $0.0.id == fingerprint }) else {
            throw HostSettingsError("This Developer ID identity is no longer installed.")
        }
        return try ReleaseIdentity.export(item.1, expiration: item.0.expiration)
    }

    @concurrent package static func onThisMac() async throws -> [Self] { try installed() }

    @concurrent package static func registration(_ fingerprint: String) async throws -> ReleaseKeyRequest.Material {
        let identity = try transfer(fingerprint)
        return .certificate(identity.data, password: identity.password)
    }
}

package struct SigningUser: Codable, Identifiable, Equatable, Sendable {
    package let id: Int
    package let login: String
    package let type: String
}

package struct AutomaticSigning: Codable, Equatable, Sendable {
    package let teamID: String
    package var users: [SigningUser] = []

    package func permits(actor: SigningUser, triggeringActor: SigningUser) -> Bool {
        [actor, triggeringActor].allSatisfy { account in
            account.type == "User" && users.contains { $0.id == account.id }
        }
    }
}

/// Only metadata and grants travel back to a dashboard.
package struct ReleaseKey: Codable, Identifiable, Equatable, Sendable {
    package enum Kind: Codable, Equatable, Sendable {
        case developerID(DeveloperIdentity)
        case notarization(keyID: String, issuerID: UUID)
    }

    package let id: UUID
    package var revision: UUID
    package var name: String
    package var kind: Kind
    package var repositories: [GitHubRepository] = []
    package var signing: AutomaticSigning?

    package func allows(_ repository: GitHubRepository) -> Bool {
        repositories.contains(repository)
    }
}

package enum ReleaseKeyRequest: Codable, Sendable {
    package enum Material: Codable, Sendable {
        case installed(fingerprint: String)
        case certificate(Data, password: String)
        case notarization(keyID: String, issuerID: UUID, pem: Data)
    }

    case list
    case identities
    case add(name: String, material: Material)
    case edit(id: UUID, revision: UUID, name: String, replacement: Material?)
    case access(id: UUID, revision: UUID, repository: GitHubRepository, allow: Bool)
    case automatic(id: UUID, revision: UUID, team: String?)
    case addUser(id: UUID, revision: UUID, login: String)
    case removeUser(id: UUID, revision: UUID, user: Int)
    case remove(id: UUID, revision: UUID)
}

package struct ReleaseKeyReport: Codable, Sendable {
    package var keys: [ReleaseKey] = []
    package var identities: [DeveloperIdentity] = []
    package var saved: UUID?
    package var sync: ReleaseSync?
    package var testedIdentity: String?
}

/// Serialize the read, revision check and write across all windows and paired Macs.
/// Store grants with their key so a failed edit never leaves a partially updated permission list.
package actor ReleaseKeychain {
    struct LocalIdentity: Codable, Sendable {
        let fingerprint: String
        let archive: ReleaseIdentity
    }

    struct Entry: Codable, Sendable {
        var key: ReleaseKey
        var privateKey: Data?
        // Only local registries store this here. Cloud enrollment moves it
        // into the existing shared certificate collection.
        var localIdentity: LocalIdentity?
    }

    let store: any SecretStore
    let cloud: any SynchronizedSecrets
    var generation = UUID()
    var activating = false
    let identities: @Sendable () throws -> [DeveloperIdentity]
    let transfer: @Sendable (String) throws -> ReleaseIdentity
    let checkSigning: @Sendable (ReleaseIdentity, String) async throws -> Void
    let installIdentity: @Sendable (ReleaseIdentity, String) throws -> Void

    package init(store: any SecretStore, cloud: any SynchronizedSecrets = ICloudReleaseStore(),
                 identities: @escaping @Sendable () throws -> [DeveloperIdentity] = DeveloperIdentity.installed) {
        self.init(store: store, cloud: cloud, identities: identities, transfer: DeveloperIdentity.transfer,
                  install: { try $0.install(matching: $1) })
    }

    init(store: any SecretStore, cloud: any SynchronizedSecrets, identities: @escaping @Sendable () throws -> [DeveloperIdentity],
         transfer: @escaping @Sendable (String) throws -> ReleaseIdentity,
         install: @escaping @Sendable (ReleaseIdentity, String) throws -> Void,
         checkSigning: @escaping @Sendable (ReleaseIdentity, String) async throws -> Void = { try await $0.checkSigning(selector: $1) }) {
        self.store = store
        self.cloud = cloud
        self.identities = identities
        self.transfer = transfer
        self.installIdentity = install
        self.checkSigning = checkSigning
    }

    package func answer(_ request: ReleaseKeyRequest,
                        resolve: @MainActor @Sendable (String) async throws -> SigningUser = { _ in
                            throw HostSettingsError("Connect GitHub on the manager.")
                        },
                        installed: @Sendable (String) -> Void = { _ in },
                        committed: @Sendable ([ReleaseKey], [ReleaseKey]) -> Void = { _, _ in },
                        authorize: @MainActor @Sendable () throws -> [GitHubRepository]) async throws -> ReleaseKeyReport {
        try Task.checkCancellation()
        if case .identities = request {
            let installed = try identities()
            _ = try await authorize()
            return ReleaseKeyReport(identities: installed)
        }
        let base = generation
        let current = try registry()
        var entries = current.entries
        var saved: UUID?
        var install: ReleaseKeyRequest.Material?
        var prepareTeam: String?
        var certificate: DeveloperIdentity?
        var testedIdentity: String?

        func index(_ id: UUID, _ revision: UUID) throws -> Int {
            guard let i = entries.firstIndex(where: { $0.key.id == id && $0.key.revision == revision }) else {
                throw HostSettingsError("This key changed. Refresh the list and review the current settings.")
            }
            return i
        }

        switch request {
        case .list, .identities:
            _ = try await authorize()
            return ReleaseKeyReport(keys: entries.map(\.key), sync: current.cloud?.summary)
        case .add(let name, let material):
            let entry = try makeEntry(name, material: material, excluding: nil, entries: entries, install: &install)
            entries.append(entry)
            if case .developerID(let identity) = entry.key.kind { certificate = identity }
            saved = entry.key.id
        case .edit(let id, let revision, let name, let replacement):
            let i = try index(id, revision)
            if let replacement {
                var updated = try makeEntry(name, material: replacement, excluding: entries[i].key, entries: entries, install: &install)
                updated.localIdentity = entries[i].localIdentity
                entries[i] = updated
                if case .developerID(let identity) = updated.key.kind { certificate = identity }
            } else {
                let name = try checkedName(name, excluding: id, entries: entries)
                entries[i].key.name = name
                entries[i].key.revision = UUID()
            }
            saved = id
        case .access(let id, let revision, let repository, let allow):
            let i = try index(id, revision)
            if allow {
                entries[i].key.repositories.removeAll { $0.id == repository.id }
                entries[i].key.repositories.append(repository)
            } else {
                entries[i].key.repositories.removeAll { $0 == repository }
            }
            entries[i].key.revision = UUID()
        case .automatic(let id, let revision, let team):
            let i = try index(id, revision)
            guard case .notarization = entries[i].key.kind else { throw HostSettingsError("Choose a notarization key.") }
            if entries[i].key.signing?.teamID != team { entries[i].key.revision = UUID() }
            if let team {
                guard !entries.contains(where: { $0.key.id != id && $0.key.signing?.teamID == team }) else {
                    throw HostSettingsError("Another key already manages signing for this team.")
                }
                prepareTeam = team
                if entries[i].key.signing?.teamID != team { entries[i].key.signing = AutomaticSigning(teamID: team) }
            } else {
                entries[i].key.signing = nil
                entries[i].localIdentity = nil
            }
        case .addUser(let id, let revision, let login):
            let i = try index(id, revision)
            guard var signing = entries[i].key.signing else { throw HostSettingsError("Select a team first.") }
            let user = try await resolve(login)
            guard user.type == "User" else { throw HostSettingsError("Choose a personal GitHub account.") }
            signing.users.removeAll { $0.id == user.id }
            signing.users.append(user)
            entries[i].key.signing = signing
            entries[i].key.revision = UUID()
        case .removeUser(let id, let revision, let user):
            let i = try index(id, revision)
            entries[i].key.signing?.users.removeAll { $0.id == user }
            entries[i].key.revision = UUID()
        case .remove(let id, let revision):
            let i = try index(id, revision)
            entries.remove(at: i)
        }

        func validate(_ repositories: [GitHubRepository]) throws {
            try Task.checkCancellation()
            guard generation == base else { throw HostSettingsError("Release keys changed. Refresh and try again.") }
            if case .access(_, _, let repo, true) = request, !repositories.contains(repo) {
                throw HostSettingsError("The repository changed or is no longer selected on the manager. Refresh and try again.")
            }
        }
        // Keychain reads and certificate validation may have blocked behind other requests.
        try validate(await authorize())
        if case .certificate(let data, let password) = install {
            _ = try SigningUpdate.importIdentity(data, password: password, install: true, type: "Developer ID Application")
            if let certificate { installed(certificate.id) }
        }
        let sync: ReleaseSync?
        do {
            if let certificate, let team = certificate.teamID,
               entries.contains(where: { $0.key.signing?.teamID == team }),
               try DeveloperIdentity.preferred(for: team, in: identities()) == certificate {
                prepareTeam = team
            }
            if var record = current.cloud {
                record.entries = entries
                await record.updateIdentities(replacing: current.cloud, team: prepareTeam, certificate: certificate?.id,
                                              installed: identities, transfer: transfer, checkSigning: checkSigning)
                if let prepareTeam {
                    if let problem = record.problems[prepareTeam] { throw HostSettingsError(problem) }
                    testedIdentity = record.automatic[prepareTeam]
                }
                // A Keychain export prompt can outlive the dashboard's approval.
                try validate(await authorize())
                sync = try saveChanges(&record)
            } else {
                if let team = prepareTeam, let index = entries.firstIndex(where: { $0.key.signing?.teamID == team }) {
                    let identity = try signingIdentity(for: team)
                    let archive = try await Self.localArchive(entries[index].localIdentity, for: identity.id, transfer: transfer)
                    try await checkSigning(archive, identity.selector)
                    testedIdentity = identity.id
                    entries[index].localIdentity = LocalIdentity(fingerprint: identity.id, archive: archive)
                    try validate(await authorize())
                }
                if entries.isEmpty { try store.remove() }
                else { try store.write(JSONEncoder().encode(entries)) }
                sync = nil
            }
            generation = UUID()
        } catch where install != nil {
            throw HostSettingsError("The identity is installed, but registration failed. Select it from the manager’s Keychain to retry. \(error.localizedDescription)")
        }
        committed(current.entries.map(\.key), entries.map(\.key))
        return ReleaseKeyReport(keys: entries.map(\.key), saved: saved, sync: sync, testedIdentity: testedIdentity)
    }

    package func signingKey(for repository: GitHubRepository, team: String) throws -> ReleaseKey {
        try signingAuthorization(for: repository, team: team).get()
    }

    /// Read failures throw. A readable registry can still deny access or belong to a different manager.
    package func signingAuthorization(for repository: GitHubRepository, team: String) throws -> Result<ReleaseKey, HostSettingsError> {
        try registryAccess().flatMap { registry in
            guard let entry = registry.entries.first(where: { $0.key.signing?.teamID == team && $0.key.allows(repository) }),
                  entry.key.signing?.users.isEmpty == false, entry.privateKey != nil else {
                return .failure(HostSettingsError("Review the team, repository and GitHub accounts in Manager Keychain."))
            }
            return .success(entry.key)
        }
    }

    @concurrent private static func localArchive(_ local: LocalIdentity?, for id: String,
                                                 transfer: @Sendable (String) throws -> ReleaseIdentity) async throws -> ReleaseIdentity {
        if let local, local.fingerprint == id { return local.archive }
        return try transfer(id)
    }

    private func signingIdentity(for team: String) throws -> (id: String, selector: String) {
        guard let identity = DeveloperIdentity.preferred(for: team, in: try identities()), let selector = identity.selector else {
            throw HostSettingsError("Install a valid Developer ID Application identity for this team on the manager.")
        }
        return (identity.id, selector)
    }

    package func sign(_ input: URL, with key: ReleaseKey, in directory: URL, lease: Int32,
                      progress: @MainActor @Sendable (ReleaseSigningProgress) -> Void = { _ in },
                      before: @MainActor @Sendable (ReleaseSigningStep) async throws -> Void) async throws -> SignedRelease {
        let current = try registry()
        guard let team = key.signing?.teamID, case .notarization(let keyID, let issuer) = key.kind,
              let entry = current.entries.first(where: { $0.key == key }), let raw = entry.privateKey else {
            throw HostSettingsError("Signing permissions changed.")
        }
        let identity = try signingIdentity(for: team)
        let material: ReleaseIdentity?
        if let cloud = current.cloud {
            material = cloud.preparedIdentity(for: team, fingerprint: identity.id)
        } else {
            material = entry.localIdentity?.fingerprint == identity.id ? entry.localIdentity?.archive : nil
        }
        guard let archive = material else {
            throw HostSettingsError("The current Developer ID is not prepared. Open Manager Keychain and run Prepare and Test Signing.")
        }
        await progress(.identity(identity.selector))
        return try await ReleaseSigner(root: directory, lease: lease, identity: identity.selector, keyID: keyID, issuer: issuer,
                                       privateKey: raw).sign(input, using: archive, progress: progress, before: before)
    }

    private func checkedName(_ raw: String, excluding id: UUID?, entries: [Entry]) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !entries.contains(where: {
            $0.key.id != id && $0.key.name.caseInsensitiveCompare(name) == .orderedSame
        }) else { throw HostSettingsError("Enter a unique name for this key.") }
        return name
    }

    private func makeEntry(_ rawName: String, material: ReleaseKeyRequest.Material, excluding old: ReleaseKey?,
                           entries: [Entry], install: inout ReleaseKeyRequest.Material?) throws -> Entry {
        let name = try checkedName(rawName, excluding: old?.id, entries: entries)
        let kind: ReleaseKey.Kind
        var secret: Data?
        switch material {
        case .installed(let fingerprint):
            guard let identity = try identities().first(where: { $0.id == fingerprint }) else {
                throw HostSettingsError("Choose an identity installed on the manager.")
            }
            kind = .developerID(identity)
        case .certificate(let data, let password):
            let chain = try SigningUpdate.importIdentity(data, password: password, install: false, type: "Developer ID Application")
            guard let identity = DeveloperIdentity(chain) else { throw HostSettingsError("Choose a valid Developer ID Application identity trusted by this Mac.") }
            if try !identities().contains(identity) { install = material }
            kind = .developerID(identity)
        case .notarization(let keyID, let issuerID, let pem):
            let keyID = keyID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyID.isEmpty, keyID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
                throw HostSettingsError("Enter the App Store Connect key ID using letters and digits.")
            }
            let key: P256.Signing.PrivateKey
            do { key = try P256.Signing.PrivateKey(pemRepresentation: String(decoding: pem, as: UTF8.self)) }
            catch { throw HostSettingsError("Choose an App Store Connect team API key (.p8).") }
            secret = key.rawRepresentation
            kind = .notarization(keyID: keyID, issuerID: issuerID)
        }
        if let old {
            switch (old.kind, kind) {
            case (.developerID, .developerID), (.notarization, .notarization): break
            default: throw HostSettingsError("Replace a key with another key of the same type.")
            }
        }
        guard !entries.contains(where: { $0.key.id != old?.id && ($0.key.kind == kind || (secret != nil && $0.privateKey == secret)) })
        else { throw HostSettingsError("This key is already registered. Use its Allowed Repositories list.") }

        let key = ReleaseKey(id: old?.id ?? UUID(), revision: UUID(), name: name, kind: kind,
                             repositories: old?.repositories ?? [], signing: old?.signing)
        return Entry(key: key, privateKey: secret)
    }
}
