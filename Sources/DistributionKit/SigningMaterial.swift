import CryptoKit
import Foundation
import Security
import Subprocess
import XcodeRunnerHostProtocol

/// Write-only on the paired link. The persisted environment contains identifiers, never these bytes.
package struct SigningUpdate: Codable, Sendable {
    package var certificate: Data?
    package var password = ""
    package var apiKey: Data?
    package var profiles: [Data] = []

    package init() {}

    static func importIdentity(_ data: Data, password: String, install: Bool, type: String) throws -> [SecCertificate] {
        var items: CFArray?
        var options: [CFString: Any] = [kSecImportExportPassphrase: password]
        if !install { options[kSecImportToMemoryOnly] = true }
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let list = items as? [[String: Any]], list.count == 1,
              let certificates = list.first?[kSecImportItemCertChain as String] as? [SecCertificate],
              let certificate = certificates.first,
              list.first?[kSecImportItemIdentity as String] != nil,
              (SecCertificateCopySubjectSummary(certificate) as String?)?.hasPrefix(type + ":") == true else {
            throw HostSettingsError("Check the .p12 password and \(type) identity (OSStatus \(status)).")
        }
        return certificates
    }

    static func distributionIdentities() throws -> Set<String> {
        let query: [CFString: Any] = [kSecClass: kSecClassIdentity, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let identities = result as? [SecIdentity] else {
            throw HostSettingsError("Could not check Apple Distribution identities (OSStatus \(status)).")
        }
        var fingerprints = Set<String>()
        for identity in identities {
            var certificate: SecCertificate?
            let status = SecIdentityCopyCertificate(identity, &certificate)
            guard status == errSecSuccess, let certificate else {
                throw HostSettingsError("Could not read a distribution certificate (OSStatus \(status)).")
            }
            if (SecCertificateCopySubjectSummary(certificate) as String?)?.hasPrefix("Apple Distribution:") == true {
                let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(certificate) as Data)
                fingerprints.insert(digest.map { String(format: "%02X", $0) }.joined())
            }
        }
        return fingerprints
    }

    static func fingerprint(of data: Data, password: String, install: Bool) throws -> String {
        let certificate = try importIdentity(data, password: password, install: install, type: "Apple Distribution")[0]
        return Insecure.SHA1.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02X", $0) }.joined()
    }

    struct Profile: Decodable {
        struct Entitlements: Decodable {
            let application: String
            enum CodingKeys: String, CodingKey { case application = "application-identifier" }
        }
        let uuid: UUID
        let teams: [String]
        let expires: Date
        let entitlements: Entitlements
        let certificates: [Data]
        enum CodingKeys: String, CodingKey {
            case uuid = "UUID", teams = "TeamIdentifier", expires = "ExpirationDate", entitlements = "Entitlements"
            case certificates = "DeveloperCertificates"
        }

        func bundle(for env: SigningEnvironment) throws -> String {
            let parts = entitlements.application.split(separator: ".", maxSplits: 1)
            guard parts.count == 2, !parts[1].contains("*"), teams.contains(env.teamID), expires > Date(),
                  certificates.contains(where: { data in
                      Insecure.SHA1.hash(data: data).map { String(format: "%02X", $0) }.joined() == env.fingerprint
                  }) else {
                throw HostSettingsError("Choose an unexpired, explicit App Store profile for this team and certificate.")
            }
            return String(parts[1])
        }
    }

    static func decodeProfile<P: Decodable>(_ type: P.Type, data: Data) async throws -> P {
        let result = try await Subprocess.run(.path("/usr/bin/security"), arguments: ["cms", "-D"],
            input: .array(Array(data)), output: .bytes(limit: 4_194_304), error: .discarded)
        guard result.terminationStatus.isSuccess else { throw HostSettingsError("Could not decode the provisioning profile.") }
        return try PropertyListDecoder().decode(type, from: Data(result.standardOutput))
    }

    @concurrent func prepare(_ proposed: SigningEnvironment, previous: SigningEnvironment?) async throws -> (SigningEnvironment, [UUID: Data]) {
        var files: [UUID: Data] = [:]
        var entry = proposed
        if let certificate { entry.fingerprint = try Self.fingerprint(of: certificate, password: password, install: false) }
        else if entry.distributionIdentity == nil && entry.fingerprint != previous?.fingerprint { throw HostSettingsError("Select an Apple Distribution .p12 file.") }
        if let apiKey {
            entry.keyID = entry.keyID.trimmingCharacters(in: .whitespaces)
            guard UUID(uuidString: entry.issuerID) != nil else { throw HostSettingsError("Enter the issuer UUID.") }
            _ = try P256.Signing.PrivateKey(pemRepresentation: String(decoding: apiKey, as: UTF8.self))
        } else if entry.apiKey == nil {
            throw HostSettingsError("Select an App Store Connect team key (.p8).")
        }
        if profiles.isEmpty {
            guard entry.profiles == previous?.profiles, entry.teamID == previous?.teamID, entry.fingerprint == previous?.fingerprint else { throw HostSettingsError("Select a provisioning profile for each target.") }
        } else {
            entry.profiles = [:]
            for data in profiles {
                let profile = try await Self.decodeProfile(Profile.self, data: data)
                let bundle = try profile.bundle(for: entry)
                files[profile.uuid] = data
                guard entry.profiles.updateValue(profile.uuid.uuidString, forKey: bundle) == nil else {
                    throw HostSettingsError("Choose only one profile per bundle ID.")
                }
            }
        }
        try entry.validate()
        return (entry, files)
    }

    func install(_ files: [UUID: Data], installed: (String) -> Void) throws {
        if let certificate { installed(try Self.fingerprint(of: certificate, password: password, install: true)) }
        if !profiles.isEmpty {
            let root = URL.homeDirectory.appending(path: "Library/Developer/Xcode/UserData/Provisioning Profiles")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for (id, data) in files {
                let file = root.appending(path: id.uuidString + ".mobileprovision")
                if FileManager.default.fileExists(atPath: file.path) {
                    guard try Data(contentsOf: file) == data else { throw HostSettingsError("A different profile already has this UUID.") }
                } else { try data.write(to: file, options: .withoutOverwriting) }
            }
        }
    }
}
