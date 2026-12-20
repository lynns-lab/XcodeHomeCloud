import CryptoKit
import Foundation
import SecretsManagerKit
import Security
import XcodeRunnerHostProtocol

/// A reference to an identity on the manager. Two certificates can have the same common name.
package struct DeveloperIdentity: Codable, Equatable, Identifiable, Sendable {
    package let name: String
    package let id: String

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
        id = SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02X", $0) }.joined()
    }

    static func installed() throws -> [Self] {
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
    package init(store: any SecretStore) { self.store = store }

    package func answer(_ request: ReleaseKeyRequest,
                        authorize: @MainActor @Sendable () throws -> [GitHubRepository]) async throws -> ReleaseKeyReport {
        try Task.checkCancellation()
        if case .identities = request { return ReleaseKeyReport(identities: try DeveloperIdentity.installed()) }
        let base = generation
        var entries = try store.read().map { try JSONDecoder().decode([Entry].self, from: $0) } ?? []
        var saved: UUID?
        var install: ReleaseKeyRequest.Material?

        func index(_ id: UUID, _ revision: UUID) throws -> Int {
            guard let i = entries.firstIndex(where: { $0.key.id == id && $0.key.revision == revision }) else {
                throw HostSettingsError("This key changed. Refresh the list and review the current settings.")
            }
            return i
        }

        switch request {
        case .list, .identities: return ReleaseKeyReport(keys: entries.map(\.key))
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
            guard let identity = try DeveloperIdentity.installed().first(where: { $0.id == fingerprint }) else {
                throw HostSettingsError("Choose an identity installed on the manager.")
            }
            kind = .developerID(identity)
        case .certificate(let data, let password):
            let chain = try SigningUpdate.importIdentity(data, password: password, install: false, type: "Developer ID Application")
            guard let identity = DeveloperIdentity(chain) else { throw HostSettingsError("Choose a valid Developer ID Application identity trusted by this Mac.") }
            if try !DeveloperIdentity.installed().contains(identity) { install = material }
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
                             repositories: old?.repositories ?? [])
        return Entry(key: key, privateKey: secret)
    }
}
