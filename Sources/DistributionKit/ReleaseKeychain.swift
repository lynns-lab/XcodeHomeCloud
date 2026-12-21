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
    private(set) var expiration: Date?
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
        let query: [CFString: Any] = [
            kSecClass: kSecClassIdentity, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let identities = result as? [SecIdentity] else {
            throw HostSettingsError("Could not list signing identities on the manager (OSStatus \(status)).")
        }
        var available: [Self] = []
        for item in identities {
            var certificate: SecCertificate?
            let status = SecIdentityCopyCertificate(item, &certificate)
            guard status == errSecSuccess, let certificate else {
                throw HostSettingsError("Could not read a signing certificate (OSStatus \(status)).")
            }
            if let identity = Self([certificate]), !available.contains(identity) { available.append(identity) }
        }
        return available.sorted { $0.id < $1.id }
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
}

/// Serialize the read, revision check and write across all windows and paired Macs.
/// Store grants with their key so a failed edit never leaves a partially updated permission list.
package actor ReleaseKeychain {
    private struct Entry: Codable {
        var key: ReleaseKey
        var privateKey: Data?
    }

    private let store: any SecretStore
    private var generation = UUID()
    private let identities: @Sendable () throws -> [DeveloperIdentity]
    package init(store: any SecretStore, identities: @escaping @Sendable () throws -> [DeveloperIdentity] = DeveloperIdentity.installed) {
        self.store = store
        self.identities = identities
    }

    package func answer(_ request: ReleaseKeyRequest,
                        resolve: @MainActor @Sendable (String) async throws -> SigningUser = { _ in
                            throw HostSettingsError("Connect GitHub on the manager.")
                        },
                        authorize: @MainActor @Sendable () throws -> [GitHubRepository]) async throws -> ReleaseKeyReport {
        try Task.checkCancellation()
        if case .identities = request {
            let installed = try identities()
            _ = try await authorize()
            return ReleaseKeyReport(identities: installed)
        }
        let base = generation
        var entries = try entries()
        var saved: UUID?
        var install: ReleaseKeyRequest.Material?

        func index(_ id: UUID, _ revision: UUID) throws -> Int {
            guard let i = entries.firstIndex(where: { $0.key.id == id && $0.key.revision == revision }) else {
                throw HostSettingsError("This key changed. Refresh the list and review the current settings.")
            }
            return i
        }

        switch request {
        case .list, .identities:
            _ = try await authorize()
            return ReleaseKeyReport(keys: entries.map(\.key))
        case .add(let name, let material):
            let entry = try makeEntry(name, material: material, excluding: nil, entries: entries, install: &install)
            entries.append(entry)
            saved = entry.key.id
        case .edit(let id, let revision, let name, let replacement):
            let i = try index(id, revision)
            if let replacement {
                entries[i] = try makeEntry(name, material: replacement, excluding: entries[i].key, entries: entries, install: &install)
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
            if let team {
                guard !entries.contains(where: { $0.key.id != id && $0.key.signing?.teamID == team }) else {
                    throw HostSettingsError("Another key already manages signing for this team.")
                }
                guard DeveloperIdentity.preferred(for: team, in: try identities()) != nil else {
                    throw HostSettingsError("Install a valid Developer ID Application identity for this team on the manager.")
                }
                if entries[i].key.signing?.teamID != team { entries[i].key.signing = AutomaticSigning(teamID: team) }
            } else { entries[i].key.signing = nil }
            entries[i].key.revision = UUID()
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

        // Keychain reads and certificate validation may have blocked behind other requests.
        let repositories = try await authorize()
        try Task.checkCancellation()
        guard generation == base else { throw HostSettingsError("Release keys changed. Refresh and try again.") }
        if case .access(_, _, let repo, true) = request, !repositories.contains(repo) {
            throw HostSettingsError("The repository changed or is no longer selected on the manager. Refresh and try again.")
        }
        if case .certificate(let data, let password) = install {
            _ = try SigningUpdate.importIdentity(data, password: password, install: true, type: "Developer ID Application")
        }
        do {
            if entries.isEmpty { try store.remove() }
            else { try store.write(JSONEncoder().encode(entries)) }
            generation = UUID()
        } catch where install != nil {
            throw HostSettingsError("The identity is installed, but registration failed. Select it from the manager’s Keychain to retry. \(error.localizedDescription)")
        }
        return ReleaseKeyReport(keys: entries.map(\.key), saved: saved)
    }

    package func signingKey(for repository: GitHubRepository, team: String) throws -> ReleaseKey {
        guard let entry = try entries().first(where: { $0.key.signing?.teamID == team && $0.key.allows(repository) }),
              entry.key.signing?.users.isEmpty == false, entry.privateKey != nil else {
            throw HostSettingsError("Review the team, repository and GitHub accounts in Manager Keychain.")
        }
        return entry.key
    }

    private func entries() throws -> [Entry] {
        try store.read().map { try JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    package func sign(_ input: URL, with key: ReleaseKey, in directory: URL, lease: Int32,
                      before: @MainActor @Sendable (ReleaseSigningStep) async throws -> Void) async throws -> URL {
        guard let team = key.signing?.teamID,
              let identity = DeveloperIdentity.preferred(for: team, in: try identities()),
              let selector = identity.selector else {
            throw HostSettingsError("Install a Developer ID Application identity for this team on the manager.")
        }
        guard case .notarization(let keyID, let issuer) = key.kind,
              let raw = try entries().first(where: { $0.key == key })?.privateKey else {
            throw HostSettingsError("Signing permissions changed.")
        }
        return try await ReleaseSigner(root: directory, lease: lease, identity: selector, keyID: keyID, issuer: issuer,
                                       privateKey: raw).sign(input, before: before)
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
