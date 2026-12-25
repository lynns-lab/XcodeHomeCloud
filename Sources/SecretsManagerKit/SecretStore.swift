import CryptoKit
import Foundation
import Security

/// A secret that the service keeps for one installation, such as GitHub credentials or a pairing key.
package protocol SecretStore: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
    func insert(_ data: Data) throws
    func remove() throws
}

/// A generic password in the login keychain, scoped to one XcodeHomeRunner installation.
package struct KeychainSecretStore: SecretStore {
    private let service: String
    private let account: String

    private init(service: String, hostRoot: URL, name: String) {
        self.service = service
        // The Spotlight suffix is a storage attribute, not part of the Keychain account.
        let installation = hostRoot.pathExtension == "noindex" ? hostRoot.deletingPathExtension() : hostRoot
        account = SHA256.hash(data: Data(installation.standardizedFileURL.path(percentEncoded: false).utf8))
            .map { String(format: "%02x", $0) }.joined() + "." + name
    }

    package static func repository(_ id: Int, hostRoot: URL) -> Self {
        Self(service: "lynnpd.xcodehomerunner.repository", hostRoot: hostRoot, name: String(id))
    }

    package static func localKeys(hostRoot: URL) -> Self {
        Self(service: "lynnpd.xcodehomerunner.managed-keys", hostRoot: hostRoot, name: "local")
    }

    package static func releaseKeys(hostRoot: URL) -> Self {
        Self(service: "lynnpd.xcodehomerunner.release-keys", hostRoot: hostRoot, name: "keys")
    }

    package static func appStoreConnect(repositoryID: Int, hostRoot: URL) -> Self {
        Self(service: "lynnpd.xcodehomerunner.distribution", hostRoot: hostRoot, name: "appstore-\(repositoryID)")
    }

    package static func githubCredentials(hostRoot: URL) -> Self {
        Self(service: "lynnpd.xcodehomerunner.github", hostRoot: hostRoot, name: "credentials")
    }

    /// This Mac's coordinator.
    package static func managingHost(hostRoot: URL) -> Self {
        Self(service: "lynnpd.xcodehomerunner.pairing", hostRoot: hostRoot, name: "managing-host")
    }

    /// The managed runners.
    package static func managedMacs(hostRoot: URL) -> Self {
        Self(service: "lynnpd.xcodehomerunner.pairing", hostRoot: hostRoot, name: "managed-macs")
    }

    /// The paired Mac’s coordinator. Keep the Keychain account used by earlier versions.
    package static func clientHost(hostRoot: URL) -> Self {
        Self(service: "lynnpd.xcodehomerunner.pairing", hostRoot: hostRoot, name: "dashboard-hosts")
    }

    package func read() throws -> Data? {
        var query = baseQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = result as? Data else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "The Keychain item has no data."])
        }
        return data
    }

    package func write(_ data: Data) throws {
        let attributes: [CFString: Any] = [kSecValueData: data]
        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = baseQuery
            item[kSecValueData] = data
            try Self.check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try Self.check(status)
        }
    }

    /// Claims an empty client pairing even when two processes finish pairing at the same time.
    package func insert(_ data: Data) throws {
        var item = baseQuery
        item[kSecValueData] = data
        try Self.check(SecItemAdd(item as CFDictionary, nil))
    }

    package func remove() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        if status != errSecItemNotFound { try Self.check(status) }
    }

    private var baseQuery: [CFString: Any] {
        // Pairings, credentials and local release settings stay in the login keychain.
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    fileprivate static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Keychain error"
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}

/// A whole release registry is one synchronizable item. The revision participates in
/// the update query so a locally delivered change cannot be overwritten by a stale edit.
package protocol SynchronizedSecrets: Sendable {
    func installationID() throws -> UUID
    func accounts() throws -> [UUID]
    func read(_ id: UUID) throws -> Data?
    func save(_ data: Data, id: UUID, revision: UUID, replacing previous: UUID?) throws
    func remove(_ id: UUID, revision: UUID) throws
}

package struct ICloudReleaseStore: SynchronizedSecrets {
    package init() {}

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "lynnpd.xcodehomerunner.icloud-release-keys",
         kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: true]
    }

    private func match(_ search: [CFString: Any]) throws -> CFTypeRef? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try KeychainSecretStore.check(status)
        return result
    }

    /// A login keychain copied to another Mac must not activate the coordinator there.
    package func installationID() throws -> UUID {
        var item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecUseDataProtectionKeychain: true,
            kSecAttrService: "lynnpd.xcodehomerunner.release-installation", kSecAttrAccount: "manager"
        ]
        var search = item
        search[kSecReturnData] = true
        if let result = try match(search) {
            guard let data = result as? Data, let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) else {
                throw CocoaError(.coderInvalidValue)
            }
            return id
        }
        let id = UUID()
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData] = Data(id.uuidString.utf8)
        try KeychainSecretStore.check(SecItemAdd(item as CFDictionary, nil))
        return id
    }

    package func accounts() throws -> [UUID] {
        var search = query
        search[kSecMatchLimit] = kSecMatchLimitAll
        search[kSecReturnAttributes] = true
        guard let result = try match(search) else { return [] }
        guard let rows = result as? [[String: Any]] else { throw CocoaError(.coderInvalidValue) }
        return try rows.map { row in
            guard let name = row[kSecAttrAccount as String] as? String, let id = UUID(uuidString: name) else {
                throw CocoaError(.coderInvalidValue)
            }
            return id
        }
    }

    package func read(_ id: UUID) throws -> Data? {
        var search = query
        search[kSecAttrAccount] = id.uuidString
        search[kSecReturnData] = true
        guard let result = try match(search) else { return nil }
        guard let data = result as? Data else { throw CocoaError(.coderInvalidValue) }
        return data
    }

    /// A client can check delivery of a particular revision without reading private data.
    package func received(_ id: UUID, revision: UUID) throws -> Bool {
        var search = query
        search[kSecAttrAccount] = id.uuidString
        search[kSecAttrGeneric] = Data(revision.uuidString.utf8)
        search[kSecReturnAttributes] = true
        return try match(search) != nil
    }

    package func save(_ data: Data, id: UUID, revision: UUID, replacing previous: UUID?) throws {
        var item = query
        item[kSecAttrAccount] = id.uuidString
        let updates: [CFString: Any] = [kSecValueData: data, kSecAttrGeneric: Data(revision.uuidString.utf8)]
        if let previous {
            item[kSecAttrGeneric] = Data(previous.uuidString.utf8)
            try KeychainSecretStore.check(SecItemUpdate(item as CFDictionary, updates as CFDictionary))
        } else {
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            item.merge(updates) { _, value in value }
            try KeychainSecretStore.check(SecItemAdd(item as CFDictionary, nil))
        }
    }

    package func remove(_ id: UUID, revision: UUID) throws {
        var item = query
        item[kSecAttrAccount] = id.uuidString
        item[kSecAttrGeneric] = Data(revision.uuidString.utf8)
        try KeychainSecretStore.check(SecItemDelete(item as CFDictionary))
    }
}
