import CryptoKit
import Foundation
import SecretsManagerKit
import Security
import XcodeRunnerHostProtocol

/// A reference to an identity on the coordinator. Two certificates can have the same common name.
package struct DeveloperIdentity: Codable, Equatable, Identifiable, Sendable {
    package let name: String
    package let id: String
    package private(set) var teamID: String?
    package private(set) var expiration: Date?
    private(set) var selector: String?

    enum Purpose {
        case release, development

        var leaf: String {
            switch self {
            case .release: "1.2.840.113635.100.6.1.13"
            case .development: "1.2.840.113635.100.6.1.12"
            }
        }

        var issuer: String {
            switch self {
            case .release: "1.2.840.113635.100.6.2.6"
            case .development: "1.2.840.113635.100.6.2.1"
            }
        }
    }

    static func fingerprint(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    init?(_ certificates: [SecCertificate], purpose: Purpose = .release) {
        // TN3127 identifies a signing identity by both the leaf and issuer extensions.
        func hasExtension(_ oid: String, on certificate: SecCertificate) -> Bool {
            let values = SecCertificateCopyValues(certificate, [oid] as CFArray, nil) as? [String: Any]
            return values?[oid] != nil
        }
        guard let certificate = certificates.first, hasExtension(purpose.leaf, on: certificate),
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
              hasExtension(purpose.issuer, on: chain[1]) else { return nil }
        name = summary
        let der = SecCertificateCopyData(certificate) as Data
        id = Self.fingerprint(of: der)
        // codesign accepts a SHA-1 certificate selector. Trust is evaluated above.
        selector = Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined()
        let fields = [kSecOIDX509V1SubjectName, kSecOIDX509V1ValidityNotAfter] as CFArray
        if let values = SecCertificateCopyValues(certificate, fields, nil) as? [String: [String: Any]] {
            teamID = Self.teamID(in: values)
            if let time = values[kSecOIDX509V1ValidityNotAfter as String]?[kSecPropertyKeyValue as String] as? Double {
                expiration = Date(timeIntervalSinceReferenceDate: time)
            }
        }
    }

    @concurrent package static func teamID(in data: Data, password: String) async throws -> String? {
        let chain = try SigningUpdate.importIdentity(data, password: password, install: false, type: "Developer ID Application")
        return chain.first.flatMap(teamID(in:))
    }

    static func teamID(in certificate: Data) -> String? {
        SecCertificateCreateWithData(nil, certificate as CFData).flatMap(teamID(in:))
    }

    private static func teamID(in leaf: SecCertificate) -> String? {
        guard let values = SecCertificateCopyValues(leaf, [kSecOIDX509V1SubjectName] as CFArray, nil) as? [String: [String: Any]]
        else { return nil }
        return teamID(in: values)
    }

    private static func teamID(in values: [String: [String: Any]]) -> String? {
        let subject = values[kSecOIDX509V1SubjectName as String]?[kSecPropertyKeyValue as String] as? [[String: Any]]
        let unit = subject?.first { $0[kSecPropertyKeyLabel as String] as? String == kSecOIDOrganizationalUnitName as String }
        return unit?[kSecPropertyKeyValue as String] as? String
    }

    package static func preferred(for team: String, in identities: [Self]) -> Self? {
        identities.filter { $0.teamID == team && $0.expiration != nil && $0.selector != nil }
            .max { ($0.expiration ?? .distantPast) < ($1.expiration ?? .distantPast) }
    }

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    package static func installed() throws -> [Self] {
        try identityPairs().map(\.0).sorted { $0.id < $1.id }
    }

    static func identityPairs(for purpose: Purpose = .release) throws -> [(Self, SecIdentity)] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassIdentity, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let identities = result as? [SecIdentity] else {
            throw HostSettingsError("Could not list signing identities on the coordinator (OSStatus \(status)).")
        }
        var available: [(Self, SecIdentity)] = []
        for item in identities {
            var certificate: SecCertificate?
            let status = SecIdentityCopyCertificate(item, &certificate)
            guard status == errSecSuccess, let certificate else {
                throw HostSettingsError("Could not read a signing certificate (OSStatus \(status)).")
            }
            if let identity = Self([certificate], purpose: purpose), !available.contains(where: { $0.0 == identity }) {
                available.append((identity, item))
            }
        }
        return available
    }
}

/// A PKCS#12 transfer, held in memory or inside an app-scoped Keychain item.
/// No user password or filesystem copy is required.
package struct ReleaseIdentity: Codable, Equatable, Sendable {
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
            throw HostSettingsError("Could not export the signing private key (OSStatus \(status)). Check Keychain access and whether the key is exportable.")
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

    package init(id: Int, login: String, type: String) {
        self.id = id
        self.login = login
        self.type = type
    }
}

package struct AutomaticSigning: Codable, Equatable, Sendable {
    package let teamID: String
    package var identity: UUID?
    var identityRevision: UUID?
    package var users: [SigningUser] = []

    package func permits(actor: SigningUser, triggeringActor: SigningUser) -> Bool {
        [actor, triggeringActor].allSatisfy { account in
            account.type == "User" && users.contains { $0.id == account.id }
        }
    }
}

/// Only metadata and grants travel back to a paired Mac.
package struct ReleaseKey: Codable, Identifiable, Equatable, Sendable {
    package enum Kind: Codable, Equatable, Sendable {
        case developerID(DeveloperIdentity)
        case development(DevelopmentIdentity?)
        case distribution(fingerprint: String)
        case shared
        case notarization(keyID: String, issuerID: UUID)
    }

    package let id: UUID
    package var revision: UUID
    package var name: String
    package var kind: Kind
    package var repositories: [GitHubRepository] = []
    package var signing: AutomaticSigning?
    package var provisioning: DevelopmentProvisioning?
    package var provisioningIssue: String?
    var inactiveDevelopment: DevelopmentProvisioning.Inactive?
    package var grants: [KeyGrant]?
    package var localTest: Bool?
    package var localOnly: Bool?
    package var permissions: [KeyGrant] { grants ?? [] }

    package func allows(_ repository: GitHubRepository) -> Bool {
        repositories.contains(repository)
    }
}

package enum ReleaseKeyRequest: Codable, Sendable {
    package enum Material: Codable, Sendable {
        case installed(fingerprint: String)
        case shared(String)
        case distribution(Data, password: String)
        case certificate(Data, password: String)
        case development(archive: ReleaseIdentity?, profiles: [Data])
        case automaticDevelopment(DevelopmentProvisioning)
        case notarization(keyID: String, issuerID: UUID, pem: Data)
    }

    case list
    case workflowBranch(GitHubRepository, includeAccount: Bool = false)
    case lookupAccount(String)
    case connectedAccount
    case checkWorkflows(GitHubRepository, files: [String], branch: String?)
    case allowDistribution(DistributionAccess)
    case grant(UUID, UUID, KeyGrant, login: String)
    case revoke(UUID, UUID, UUID)
    case pin(UUID, UUID, identity: UUID)
    case localTest(UUID, UUID, allow: Bool)
    case test(UUID, UUID, grant: KeyGrant?)
    case identities
    case developmentMacs(DevelopmentProvisioning.APIKey)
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
    package var developmentMacs: [DevelopmentProvisioning.Mac]?
    package var saved: UUID?
    package var sync: ReleaseSync?
    package var environments: [SigningEnvironment]?
    package var macs: [AllowedMac]?
    package var warning: String?
    package var testedIdentity: String?
    package var connectedAccountID: Int?
    package var account: SigningUser?
    package var workflowBranch: String?
    package var branchIssue: String?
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
        var pendingDevelopmentKey: DevelopmentProvisioning.SigningRequest.PendingKey?
        // Keep the active enrollment and its grants intact until every new
        // profile is ready. This candidate stays in the local Keychain.
        var pendingProvisioning: DevelopmentProvisioning?
        var requestedProvisioning: DevelopmentProvisioning? { pendingProvisioning ?? key.provisioning }
        // Only local registries store this here. Cloud enrollment moves it
        // into the existing shared certificate collection.
        var localIdentity: LocalIdentity?

        func preparedIdentity(team: String, fingerprint: String, cloud: CloudReleases?) -> ReleaseIdentity? {
            if let cloud, key.localOnly != true {
                return cloud.preparedIdentity(for: team, fingerprint: fingerprint)
            }
            return localIdentity?.fingerprint == fingerprint ? localIdentity?.archive : nil
        }

        init(key: ReleaseKey, privateKey: Data? = nil, localIdentity: LocalIdentity? = nil) {
            self.key = key
            self.privateKey = privateKey
            self.localIdentity = localIdentity
        }

        // V1 editors would discard grants when re-encoding their old metadata.
        private enum CodingKeys: CodingKey { case key, managedKey, privateKey, localIdentity, pendingDevelopmentKey, pendingProvisioning }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            key = try container.decode(ReleaseKey.self, forKey: container.contains(.managedKey) ? .managedKey : .key)
            privateKey = try container.decodeIfPresent(Data.self, forKey: .privateKey)
            pendingDevelopmentKey = try container.decodeIfPresent(DevelopmentProvisioning.SigningRequest.PendingKey.self, forKey: .pendingDevelopmentKey)
            pendingProvisioning = try container.decodeIfPresent(DevelopmentProvisioning.self, forKey: .pendingProvisioning)
            localIdentity = try container.decodeIfPresent(LocalIdentity.self, forKey: .localIdentity)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(key, forKey: .managedKey)
            try container.encodeIfPresent(privateKey, forKey: .privateKey)
            try container.encodeIfPresent(pendingDevelopmentKey, forKey: .pendingDevelopmentKey)
            try container.encodeIfPresent(pendingProvisioning, forKey: .pendingProvisioning)
            try container.encodeIfPresent(localIdentity, forKey: .localIdentity)
        }
    }

    let store: any SecretStore
    let localStore: (any SecretStore)?
    let cloud: any SynchronizedSecrets
    let provisioningTransport: ProvisioningClient.Transport
    var renewals: [UUID: DevelopmentRenewal] = [:]
    var generation = UUID()
    var environmentRevision = UUID()
    var activating = false
    let distributionIdentities: @Sendable () throws -> Set<String>
    let identities: @Sendable () throws -> [DeveloperIdentity]
    let transfer: @Sendable (String) throws -> ReleaseIdentity
    let checkSigning: @Sendable (ReleaseIdentity, String) async throws -> Void
    let installIdentity: @Sendable (ReleaseIdentity, String) throws -> Void

    package init(store: any SecretStore, localStore: (any SecretStore)? = nil, cloud: any SynchronizedSecrets = ICloudReleaseStore(),
                 identities: @escaping @Sendable () throws -> [DeveloperIdentity] = DeveloperIdentity.installed,
                 distributionIdentities: (@Sendable () throws -> Set<String>)? = nil) {
        self.init(store: store, localStore: localStore, cloud: cloud, identities: identities, transfer: DeveloperIdentity.transfer,
                  install: { try $0.install(matching: $1) }, distributionIdentities: distributionIdentities ?? SigningUpdate.distributionIdentities)
    }

    init(store: any SecretStore, localStore: (any SecretStore)? = nil, cloud: any SynchronizedSecrets, identities: @escaping @Sendable () throws -> [DeveloperIdentity],
         transfer: @escaping @Sendable (String) throws -> ReleaseIdentity,
         install: @escaping @Sendable (ReleaseIdentity, String) throws -> Void,
         distributionIdentities: @escaping @Sendable () throws -> Set<String> = SigningUpdate.distributionIdentities,
         provisioningTransport: @escaping ProvisioningClient.Transport = ProvisioningClient.send,
         checkSigning: @escaping @Sendable (ReleaseIdentity, String) async throws -> Void = { try await $0.checkSigning(selector: $1) }) {
        self.store = store
        self.localStore = localStore
        self.cloud = cloud
        self.provisioningTransport = provisioningTransport
        self.identities = identities
        self.distributionIdentities = distributionIdentities
        self.transfer = transfer
        self.installIdentity = install
        self.checkSigning = checkSigning
    }

    package func answer(_ request: ReleaseKeyRequest,
                        resolve: @MainActor @Sendable (String) async throws -> SigningUser = { _ in
                            throw HostSettingsError("Connect GitHub on the coordinator.")
                        },
                        environment: RepositoryEnvironment? = nil,
                        installed: @Sendable (String) -> Void = { _ in },
                        committed: @Sendable ([ReleaseKey], [ReleaseKey], UUID?) -> Void = { _, _, _ in },
                        authorize: @MainActor @Sendable () throws -> [GitHubRepository]) async throws -> ReleaseKeyReport {
        try Task.checkCancellation()
        if case .identities = request {
            let installed = try identities()
            _ = try await authorize()
            return ReleaseKeyReport(identities: installed)
        }
        // A device list can invalidate other profiles. Apply it independently
        // of the edit, before taking the snapshot used to save the settings.
        let proposed: DevelopmentProvisioning?
        var verifyingImport = false
        switch request {
        case .add(_, .automaticDevelopment(let policy)):
            proposed = policy
        case .edit(let id, _, _, .automaticDevelopment(let policy)):
            let existing = try localKeys().first { $0.key.id == id }
            let active = existing?.key.provisioning
            verifyingImport = active == nil && existing?.privateKey != nil
            proposed = active?.matches(policy) == true ? nil : policy
        default: proposed = nil
        }
        var devices: [DevelopmentProvisioning.Device]?
        if let proposed {
            try proposed.validate()
            _ = try await authorize()
            let enabled = try await enabledDevices(for: proposed.api)
            // An unbound import needs the certificate lookup before a device
            // omission can be attributed to its team.
            guard verifyingImport || proposed.selectedDevices(in: enabled).count == proposed.macs.count else {
                throw HostSettingsError(DevelopmentProvisioning.missingMac)
            }
            devices = enabled
        }
        let base = generation
        let current = try registry()
        let previous = current.entries + (try localKeys())
        var entries = previous
        var saved: UUID?
        var renewal: Entry?
        var install: ReleaseKeyRequest.Material?
        var prepareTeam: String?
        var certificate: DeveloperIdentity?

        func index(_ id: UUID, _ revision: UUID) throws -> Int {
            guard let i = entries.firstIndex(where: { $0.key.id == id && $0.key.revision == revision }) else {
                throw HostSettingsError("This key changed. Refresh the list and review the current settings.")
            }
            return i
        }

        switch request {
        case .developmentMacs(let api):
            _ = try await authorize()
            let devices = try await enabledDevices(for: api)
            _ = try await authorize()
            return ReleaseKeyReport(developmentMacs: devices.map { .init(id: $0.id, name: $0.attributes.name, udid: $0.attributes.udid) })
        case .list, .workflowBranch, .identities, .checkWorkflows, .connectedAccount:
            _ = try await authorize()
            return ReleaseKeyReport(keys: entries.map(\.key), sync: current.cloud?.summary)
        case .lookupAccount(let login):
            let account = try await resolve(login)
            guard account.type == "User" else { throw HostSettingsError("Choose a personal GitHub account.") }
            _ = try await authorize()
            return ReleaseKeyReport(account: account)
        case .allowDistribution(let access):
            let account = try await resolve(access.account.login)
            guard account.type == "User", account == access.account else {
                throw HostSettingsError("The GitHub account changed. Review the account again.")
            }
            func select(_ selection: DistributionAccess.Selection) throws -> Int {
                switch selection {
                case .existing(let id, let revision): return try index(id, revision)
                case .register(let name, let material):
                    let entry = try makeEntry(name, material: material, excluding: nil, entries: entries, install: &install)
                    entries.append(entry)
                    if case .developerID(let identity) = entry.key.kind { certificate = identity }
                    return entries.count - 1
                }
            }
            let identity: Int
            let api: Int
            let team: String
            switch access.destination {
            case .release(let identityChoice, let apiChoice):
                identity = try select(identityChoice)
                api = try select(apiChoice)
                guard case .developerID(let selected) = entries[identity].key.kind, let teamID = selected.teamID,
                      case .notarization = entries[api].key.kind else {
                    throw HostSettingsError("Choose a Developer ID Application certificate and an App Store Connect key.")
                }
                team = teamID
                let pin = entries[api].key.signing
                guard pin == nil || (pin?.teamID == team && pin?.identity == entries[identity].key.id),
                      !entries.contains(where: { $0.key.id != entries[api].key.id && $0.key.signing?.teamID == team }) else {
                    throw HostSettingsError("This team already uses another key or signing identity. Review Automatic Signing in Release Keys.")
                }
                if pin == nil {
                    entries[api].key.signing = AutomaticSigning(teamID: team, identity: entries[identity].key.id)
                }
                let prepared = entries[api].preparedIdentity(team: team, fingerprint: selected.id, cloud: current.cloud)
                if pin == nil || prepared == nil {
                    entries[api].key.revision = UUID()
                    prepareTeam = team
                }
            case .testFlight(let target, _, let identityRevision, let apiRevision):
                guard target.id == access.repository.id, target.repository == access.repository.fullName,
                      let signingID = target.distributionIdentity, let apiID = target.apiKey else {
                    throw HostSettingsError("Review the app and signing keys in TestFlight.")
                }
                identity = try index(signingID, identityRevision)
                api = try index(apiID, apiRevision)
                _ = try Self.selected(target, in: entries, signing: true)
                team = target.teamID
            }
            for grant in try access.grants(team: team, keys: [entries[identity].key, entries[api].key]) {
                let i = grant.operation == .sign || grant.operation == .export ? identity : api
                try grant.validate(for: entries[i].key)
                if !entries[i].key.permits(grant) {
                    entries[i].key.grants = entries[i].key.permissions + [grant]
                    entries[i].key.revision = UUID()
                }
            }
        case .test:
            throw HostSettingsError("Request a signing test from the coordinator.")
        case .localTest(let id, let revision, let allow):
            let i = try index(id, revision)
            guard case .developerID = entries[i].key.kind else { throw HostSettingsError("Choose a Developer ID identity.") }
            entries[i].key.localTest = allow
            entries[i].key.revision = UUID()
        case .pin(let id, let revision, let identity):
            let i = try index(id, revision)
            guard case .notarization = entries[i].key.kind,
                  let selected = entries.first(where: { $0.key.id == identity }),
                  case .developerID(let certificate) = selected.key.kind, let team = certificate.teamID,
                  !entries.contains(where: { $0.key.id != id && $0.key.signing?.teamID == team }) else {
                throw HostSettingsError("Select a Developer ID and one API key per team.")
            }
            if entries[i].key.signing?.teamID != team { entries[i].key.signing = AutomaticSigning(teamID: team) }
            entries[i].key.signing?.identity = identity
            entries[i].key.revision = UUID()
            prepareTeam = team
        case .grant(let id, let revision, var grant, let login):
            let i = try index(id, revision)
            if case .developerID(let item) = entries[i].key.kind, grant.operation == .sign { grant.team = item.teamID }
            if grant.operation == .notarize { grant.team = entries[i].key.signing?.teamID }
            try grant.validate(for: entries[i].key)
            if grant.operation == .development {
                guard !entries.contains(where: { entry in
                    entry.key.permissions.contains { $0.operation == .development && $0.repository.id == grant.repository.id }
                }) else { throw HostSettingsError("Revoke the existing development signing permission for this repository first.") }
            }
            if grant.operation != .privateRun && grant.operation != .development {
                let user = try await resolve(login)
                guard user.type == "User" else { throw HostSettingsError("Choose a personal GitHub account.") }
                grant.user = user
            } else { grant.user = nil }
            if grant.operation != .secret && grant.operation != .privateRun { grant.alias = nil }
            if grant.operation == .privateRun, entries[i].key.permissions.contains(where: {
                $0.operation == .privateRun && $0.repository == grant.repository && $0.alias == grant.alias && $0.id != grant.id
            }) { throw HostSettingsError("This private run already has access.") }
            if let alias = grant.alias, entries.contains(where: { entry in
                entry.key.permissions.contains { $0.repository.id == grant.repository.id && $0.alias == alias
                    && entry.key.id != id }
            }) { throw HostSettingsError("Another shared secret already uses this name in the repository.") }
            entries[i].key.grants = entries[i].key.permissions.filter { $0.id != grant.id } + [grant]
            entries[i].key.revision = UUID()
        case .revoke(let id, let revision, let grant):
            let i = try index(id, revision)
            entries[i].key.grants?.removeAll { $0.id == grant }
            entries[i].key.revision = UUID()
        case .add(let name, let material):
            let development = try await prepareDevelopment(material, previous: nil)
            let entry = try makeEntry(name, material: material, excluding: nil, entries: entries,
                                      install: &install, development: development)
            entries.append(entry)
            if case .automaticDevelopment = material { renewal = entry }
            if case .developerID(let identity) = entry.key.kind { certificate = identity }
            saved = entry.key.id
        case .edit(let id, let revision, let name, let replacement):
            let i = try index(id, revision)
            if let replacement {
                let development = try await prepareDevelopment(replacement, previous: entries[i])
                var updated = try makeEntry(name, material: replacement, excluding: entries[i].key, entries: entries,
                                            install: &install, development: development)
                updated.localIdentity = entries[i].localIdentity
                entries[i] = updated
                if case .automaticDevelopment = replacement { renewal = updated }
                if case .developerID(let identity) = updated.key.kind {
                    certificate = identity
                    if let dependent = entries.first(where: { $0.key.signing?.identity == id }),
                       let team = dependent.key.signing?.teamID {
                        guard identity.teamID == team else {
                            throw HostSettingsError("Choose a replacement from the same team or turn off Automatic Signing first.")
                        }
                        prepareTeam = team
                    }
                }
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
            guard team == nil else { throw HostSettingsError("Update the paired Mac and select a signing identity.") }
            entries[i].key.signing = nil
            entries[i].localIdentity = nil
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
            if case .developerID(let identity) = entries[i].key.kind {
                for target in entries.indices {
                    guard let signing = entries[target].key.signing else { continue }
                    let prepared = entries[target].localIdentity?.fingerprint ?? current.cloud?.automatic[signing.teamID]
                    guard signing.identity == id || (signing.identity == nil && prepared == identity.id) else { continue }
                    entries[target].key.signing = nil
                    entries[target].key.revision = UUID()
                    entries[target].localIdentity = nil
                }
            }
            entries.remove(at: i)
        }

        func validate(_ repositories: [GitHubRepository]) throws {
            try Task.checkCancellation()
            guard generation == base else { throw HostSettingsError("Release keys changed. Refresh and try again.") }
            if let renewal, renewals[renewal.key.id] != nil {
                throw HostSettingsError("This identity is being renewed. Wait for renewal to finish, then refresh Release Keys.")
            }
            if case .allowDistribution(let access) = request, !repositories.contains(access.repository) {
                throw HostSettingsError("The repository changed or is no longer selected. Refresh and try again.")
            }
            if case .grant(_, _, let grant, _) = request, !repositories.contains(grant.repository) {
                throw HostSettingsError("Select this repository on the coordinator first.")
            }
            if case .access(_, _, let repo, true) = request, !repositories.contains(repo) {
                throw HostSettingsError("The repository changed or is no longer selected on the coordinator. Refresh and try again.")
            }
        }
        // Keychain reads and certificate validation may have blocked behind other requests.
        try validate(await authorize())
        if case .grant(_, _, let grant, _) = request, grant.operation == .privateRun, let name = grant.alias {
            guard let environment else { throw HostSettingsError("Select a repository environment for private runs.") }
            let values = try environment.executionValues()
            guard values.variables[name] == nil && values.secrets[name] == nil else {
                throw HostSettingsError("\(name) is already a repository secret or variable. Choose a different shared secret name.")
            }
        }
        if case .certificate(let data, let password) = install {
            _ = try SigningUpdate.importIdentity(data, password: password, install: true, type: "Developer ID Application")
            if let certificate { installed(certificate.id) }
        }
        if case .distribution(let data, let password) = install {
            installed(try SigningUpdate.fingerprint(of: data, password: password, install: true))
        }
        var sync = current.cloud?.summary
        do {
            if let team = prepareTeam, let index = entries.firstIndex(where: { $0.key.signing?.teamID == team }),
               current.cloud == nil || entries[index].key.localOnly == true {
                let identity = try signingIdentity(for: entries[index].key, in: entries)
                let archive = try await Self.localArchive(entries[index].localIdentity, for: identity.id, transfer: transfer)
                entries[index].localIdentity = LocalIdentity(fingerprint: identity.id, archive: archive)
                if certificate != nil { entries[index].key.revision = UUID() }
                try validate(await authorize())
            }
            let local = entries.filter { $0.key.localOnly == true }
            entries.removeAll { $0.key.localOnly == true }
            let previousLocal = previous.filter { $0.key.localOnly == true }
            let localChanged = local.map(\.key) != previousLocal.map(\.key)
            let registryChanged = entries.map(\.key) != current.entries.map(\.key)
            var record = current.cloud
            if registryChanged, var updated = record {
                updated.entries = entries
                await updated.updateIdentities(replacing: current.cloud, team: prepareTeam, certificate: certificate?.id,
                                               installed: identities, transfer: transfer)
                if let prepareTeam, let problem = updated.problems[prepareTeam] { throw HostSettingsError(problem) }
                // A Keychain export prompt can outlive the paired Mac's approval.
                try validate(await authorize())
                record = updated
            }
            // A synced Developer ID may be pinned by a local TestFlight import.
            // Keep the two writes together with no suspension between them.
            if localChanged { try saveLocal(local) }
            if registryChanged {
                do {
                    if var record { sync = try saveChanges(&record) }
                    else if entries.isEmpty { try store.remove() }
                    else { try store.write(JSONEncoder().encode(entries)) }
                } catch let failure {
                    if localChanged {
                        do { try saveLocal(previousLocal) }
                        catch {
                            throw HostSettingsError("Could not update the registry. \(failure.localizedDescription) Could not restore local signing settings. \(error.localizedDescription)")
                        }
                    }
                    throw failure
                }
            }
            generation = UUID()
            entries += local
        } catch where install != nil {
            let retry = if case .distribution = install { "Select the .p12 file again to retry." }
                        else { "Select it from the coordinator’s Keychain to retry." }
            throw HostSettingsError("The identity is installed, but registration failed. \(retry) \(error.localizedDescription)")
        }
        if let renewal {
            try await renewDevelopment(renewal, devices: devices)
            _ = try await authorize()
            entries = try registry().entries + localKeys()
        }
        committed(previous.map(\.key), entries.map(\.key), saved)
        return ReleaseKeyReport(keys: entries.map(\.key), saved: saved, sync: sync)
    }

    package func signingKey(for repository: GitHubRepository, team: String) throws -> ReleaseKey {
        try signingAuthorization(for: repository, team: team).get()
    }

    /// Read failures throw. A readable registry can still deny access or belong to a different coordinator.
    package func signingAuthorization(for repository: GitHubRepository, team: String) throws -> Result<ReleaseKey, HostSettingsError> {
        let local = try localKeys()
        return try registryAccess().flatMap { registry in
            let entries = registry.entries + local
            guard let entry = entries.first(where: { $0.key.signing?.teamID == team }),
                  entry.privateKey != nil,
                  let identity = entries.first(where: { $0.key.id == entry.key.signing?.identity }),
                  case .developerID(let certificate) = identity.key.kind,
                  certificate.teamID == team,
                  (entry.localIdentity?.fingerprint ?? registry.cloud?.automatic[team]) == certificate.id else {
                return .failure(HostSettingsError("Review the team, repository and GitHub accounts in Release Keys."))
            }
            var authorized = entry.key
            let users = entry.key.releasePermissions(with: identity.key, team: team)
                .filter { $0.repository == repository }.compactMap(\.user)
            guard !users.isEmpty else { return .failure(HostSettingsError("Allow Sign Release and Notarize Release for the same job and account.")) }
            authorized.signing?.identityRevision = identity.key.revision
            authorized.signing?.users = users
            return .success(authorized)
        }
    }

    @concurrent private static func localArchive(_ local: LocalIdentity?, for id: String,
                                                 transfer: @Sendable (String) throws -> ReleaseIdentity) async throws -> ReleaseIdentity {
        if let local, local.fingerprint == id { return local.archive }
        return try transfer(id)
    }

    private func signingIdentity(for key: ReleaseKey, in entries: [Entry]) throws -> (id: String, selector: String) {
        guard let signing = key.signing, let chosen = entries.first(where: { $0.key.id == signing.identity }),
              case .developerID(let pinned) = chosen.key.kind,
              let identity = try identities().first(where: { $0 == pinned && $0.teamID == signing.teamID }),
              let selector = identity.selector else {
            throw HostSettingsError("Select a valid Developer ID Application identity installed on the coordinator.")
        }
        return (identity.id, selector)
    }

    package func sign(_ input: URL, with key: ReleaseKey, in directory: URL, lease: Int32,
                      progress: @MainActor @Sendable (ReleaseSigningProgress) -> Void = { _ in },
                      before: @MainActor @Sendable (ReleaseSigningStep) async throws -> Void) async throws -> SignedRelease {
        let current = try registry()
        let entries = current.entries + (try localKeys())
        guard let team = key.signing?.teamID, case .notarization(let keyID, let issuer) = key.kind,
              let entry = entries.first(where: { $0.key.id == key.id && $0.key.revision == key.revision }),
              entries.contains(where: { $0.key.id == key.signing?.identity && $0.key.revision == key.signing?.identityRevision }),
              let raw = entry.privateKey else {
            throw HostSettingsError("Signing permissions changed.")
        }
        let identity = try signingIdentity(for: key, in: entries)
        guard let archive = entry.preparedIdentity(team: team, fingerprint: identity.id, cloud: current.cloud) else {
            throw HostSettingsError("The current Developer ID is not prepared. Open Release Keys and select the identity again.")
        }
        await progress(.identity(identity.selector))
        return try await ReleaseSigner(root: directory, lease: lease, identity: identity.selector, keyID: keyID, issuer: issuer,
                                       privateKey: raw).sign(input, using: archive, progress: progress, before: before)
    }

    package func testIdentity(_ key: ReleaseKey, grant: KeyGrant?,
                              authorize: @MainActor @Sendable () async throws -> Void) async throws -> String {
        guard case .developerID(let identity) = key.kind, let selector = identity.selector,
              grant.map({ $0.operation == .test && key.permissions.contains($0) }) ?? (key.localTest == true),
              try registry().entries.contains(where: { $0.key == key }) else { throw HostSettingsError("Review Test Signing permissions.") }
        try await authorize()
        guard try registry().entries.contains(where: { $0.key == key }) else { throw HostSettingsError("Signing access changed.") }
        let archive = try await Self.localArchive(nil, for: identity.id, transfer: transfer)
        try await authorize()
        guard try registry().entries.contains(where: { $0.key == key }) else { throw HostSettingsError("Signing access changed.") }
        try await checkSigning(archive, selector)
        return identity.id
    }

    private func checkedName(_ raw: String, excluding id: UUID?, entries: [Entry]) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !entries.contains(where: {
            $0.key.id != id && $0.key.name.caseInsensitiveCompare(name) == .orderedSame
        }) else { throw HostSettingsError("Enter a unique name for this key.") }
        return name
    }

    private func prepareDevelopment(_ material: ReleaseKeyRequest.Material, previous: Entry?) async throws -> DevelopmentSigning? {
        guard case .development(let archive, let profiles) = material else { return nil }
        let signing = try await DevelopmentSigning.prepare(archive: archive, profiles: profiles, previous: previous)
        if let old = previous?.key, let inactive = old.inactiveDevelopment, case .development(let identity?) = old.kind {
            let invalidProfiles: Set<UUID>
            switch inactive {
            case .certificate:
                guard signing.identity.certificate != identity.certificate else {
                    throw HostSettingsError("Replace the inactive development certificate.")
                }
                invalidProfiles = Set(identity.profiles.map(\.id))
            case .profiles(let ids): invalidProfiles = ids
            }
            guard invalidProfiles.isDisjoint(with: signing.identity.profiles.map(\.id)) else {
                throw HostSettingsError("Replace the inactive development profiles.")
            }
        }
        return signing
    }

    private func makeEntry(_ rawName: String, material: ReleaseKeyRequest.Material, excluding old: ReleaseKey?,
                           entries: [Entry], install: inout ReleaseKeyRequest.Material?, development: DevelopmentSigning? = nil) throws -> Entry {
        let name = try checkedName(rawName, excluding: old?.id, entries: entries)
        if case .automaticDevelopment(var policy) = material {
            try policy.validate()
            guard entries.contains(where: { DevelopmentProvisioning.APIKey($0.key) == policy.api }) else {
                throw HostSettingsError("Choose a current App Store Connect team API key.")
            }
            var entry: Entry
            if let old {
                guard case .development(let identity) = old.kind,
                      let existing = entries.first(where: { $0.key.id == old.id }) else {
                    throw HostSettingsError("Select an Apple Development identity.")
                }
                guard (identity?.certificate.teamID ?? old.provisioning?.team) == policy.team ||
                        (identity == nil && old.permissions.isEmpty) else {
                    throw HostSettingsError("Choose the same Apple Developer team or add a new signing identity.")
                }
                entry = existing
                entry.key.name = name
                entry.key.revision = UUID()
            } else {
                entry = Entry(key: ReleaseKey(id: UUID(), revision: UUID(), name: name, kind: .development(nil)))
            }
            if let registered = old?.provisioning, registered.matches(policy) { policy.enrollment = registered.enrollment }
            else { policy.enrollment = UUID() }
            entry.key.localOnly = true
            if entry.privateKey != nil, entry.key.provisioning?.enrollment != policy.enrollment {
                entry.pendingProvisioning = policy
            } else {
                entry.key.provisioning = policy
                entry.pendingProvisioning = nil
            }
            return entry
        }
        let kind: ReleaseKey.Kind
        var secret: Data?
        switch material {
        case .shared(let value):
            guard !value.isEmpty, !value.utf8.contains(0) else { throw HostSettingsError("Enter a nonempty secret.") }
            kind = .shared
            secret = Data(value.utf8)
        case .development, .automaticDevelopment:
            guard let development else { throw HostSettingsError("Register Apple Development identities in Release Keys.") }
            kind = .development(development.identity)
            secret = try PropertyListEncoder().encode(development)
        case .distribution(let data, let password):
            kind = .distribution(fingerprint: try SigningUpdate.fingerprint(of: data, password: password, install: false))
            install = material
        case .installed(let fingerprint):
            guard let identity = try identities().first(where: { $0.id == fingerprint }) else {
                throw HostSettingsError("Choose an identity installed on the coordinator.")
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
            case (.development(let before), .development(let after)):
                guard (before?.certificate.teamID ?? old.provisioning?.team) == after?.certificate.teamID || old.permissions.isEmpty else {
                    throw HostSettingsError("Revoke the development signing permissions before switching teams.")
                }
            case (.developerID, .developerID), (.notarization, .notarization), (.shared, .shared), (.distribution, .distribution): break
            default: throw HostSettingsError("Replace a key with another key of the same type.")
            }
        }
        guard kind == .shared || !entries.contains(where: { $0.key.id != old?.id && ($0.key.kind == kind || ($0.key.kind != .shared && secret != nil && $0.privateKey == secret)) })
        else { throw HostSettingsError("This key is already registered. Review its Permissions.") }

        var key = ReleaseKey(id: old?.id ?? UUID(), revision: UUID(), name: name, kind: kind,
                             repositories: old?.repositories ?? [], signing: old?.signing)
        key.grants = old?.grants
        key.localTest = old?.localTest
        key.localOnly = old?.localOnly
        switch kind {
        case .shared, .distribution, .development: key.localOnly = true
        default: break
        }
        return Entry(key: key, privateKey: secret)
    }
}
