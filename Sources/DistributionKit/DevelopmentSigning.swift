import Foundation
import Security
import Subprocess
import XcodeRunnerHostProtocol

/// Safe to show to an administrator. The profiles themselves contain device identifiers.
package struct DevelopmentIdentity: Codable, Equatable, Sendable {
    package struct Profile: Codable, Equatable, Identifiable, Sendable {
        package let id: UUID
        package let bundle: String
        package let expires: Date
    }

    package let certificate: DeveloperIdentity
    package let profiles: [Profile]

    @concurrent package static func onThisMac() async throws -> [DeveloperIdentity] {
        try DeveloperIdentity.identityPairs(for: .development).map(\.0)
    }

    @concurrent package static func registration(_ fingerprint: String, profiles: [Data]) async throws -> ReleaseKeyRequest.Material {
        guard let pair = try DeveloperIdentity.identityPairs(for: .development).first(where: { $0.0.id == fingerprint }) else {
            throw HostSettingsError("Choose an Apple Development identity installed on this Mac.")
        }
        let archive = try ReleaseIdentity.export(pair.1)
        return .development(certificate: archive.data, password: archive.password, profiles: profiles)
    }
}

/// Only the coordinator and the selected native runner handle these bytes.
package struct DevelopmentSigning: Codable, Equatable, Sendable {
    let identity: DevelopmentIdentity
    let archive: ReleaseIdentity
    let profiles: [Data]

    struct Profile: Decodable {
        struct Entitlements: Decodable {
            let application: String
            enum CodingKeys: String, CodingKey { case application = "com.apple.application-identifier" }
        }
        let uuid: UUID
        let teams: [String]
        let expires: Date
        let entitlements: Entitlements
        let certificates: [Data]
        let devices: [String]?

        enum CodingKeys: String, CodingKey {
            case uuid = "UUID", teams = "TeamIdentifier", expires = "ExpirationDate", entitlements = "Entitlements"
            case certificates = "DeveloperCertificates", devices = "ProvisionedDevices"
        }

        func includes(_ device: String, at date: Date) -> Bool {
            expires > date && devices?.contains { $0.caseInsensitiveCompare(device) == .orderedSame } == true
        }

        func summary(for certificate: Data, team: String) throws -> DevelopmentIdentity.Profile {
            let bundle = entitlements.application.split(separator: ".", maxSplits: 1)
            guard bundle.count == 2, devices?.isEmpty == false else {
                throw HostSettingsError("Select a Mac App Development profile with registered devices.")
            }
            guard teams.contains(team), certificates.contains(certificate) else {
                throw HostSettingsError("The profile for \(bundle[1]) does not include the selected Apple Development certificate.")
            }
            guard expires > .now else { throw HostSettingsError("Renew the expired Mac development profile for \(bundle[1]).") }
            return .init(id: uuid, bundle: String(bundle[1]), expires: expires)
        }
    }

    static func stored(in entry: ReleaseKeychain.Entry) throws -> Self {
        guard case .development(let identity) = entry.key.kind, let bytes = entry.privateKey,
              let value = try? PropertyListDecoder().decode(Self.self, from: bytes), value.identity == identity else {
            throw HostSettingsError("Reimport the Apple Development identity and profiles in Release Keys.")
        }
        return value
    }

    @concurrent static func prepare(certificate: Data?, password: String, profiles: [Data],
                                    previous: ReleaseKeychain.Entry?) async throws -> Self {
        let current = certificate == nil || profiles.isEmpty ? try previous.map(stored) : nil
        let archive = certificate.map { ReleaseIdentity(data: $0, password: password) } ?? current?.archive
        guard let archive else { throw HostSettingsError("Select an Apple Development identity with its private key.") }
        let chain = try SigningUpdate.importIdentity(archive.data, password: archive.password, install: false, type: "Apple Development")
        guard let leaf = chain.first, let identity = DeveloperIdentity(chain, purpose: .development),
              let team = identity.teamID, let expiration = identity.expiration, expiration > .now else {
            throw HostSettingsError("Choose a valid Apple Development identity. Check its expiration and the Apple WWDR intermediate certificate.")
        }
        let files = profiles.isEmpty ? current?.profiles ?? [] : profiles
        var summaries: [DevelopmentIdentity.Profile] = []
        for data in files {
            let profile: Profile
            do { profile = try await SigningUpdate.decodeProfile(Profile.self, data: data) }
            catch is DecodingError { throw HostSettingsError("Choose Mac App Development profiles for the test host and its extensions.") }
            let info = try profile.summary(for: SecCertificateCopyData(leaf) as Data, team: team)
            guard !summaries.contains(where: { $0.id == info.id }) else {
                throw HostSettingsError("The same profile for \(info.bundle) was selected twice.")
            }
            summaries.append(info)
        }
        return Self(identity: .init(certificate: identity, profiles: summaries), archive: archive, profiles: files)
    }

    @concurrent package func withIdentity(on runner: String, in directory: URL,
                                          perform: @Sendable () async throws -> Void) async throws {
        guard let expires = identity.certificate.expiration, expires > .now else {
            throw HostSettingsError("The Apple Development certificate expired. Replace it in Release Keys.")
        }
        let selected = try await profiles(on: runner)
        let folder = URL.homeDirectory.appending(path: "Library/Developer/Xcode/UserData/Provisioning Profiles")
        try await Self.withProfiles(selected, in: folder) {
            try await archive.withSigningKeychain(in: directory, forXcode: true) { _ in
                try await perform()
            }
        }
    }

    static func withProfiles(_ profiles: [Data], in folder: URL, perform: @Sendable () async throws -> Void) async throws {
        guard !profiles.isEmpty else { return try await perform() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var installed: [URL] = []
        var failure: (any Error)?
        do {
            for profile in profiles {
                // Xcode indexes the embedded UUID. Give concurrent builds and
                // already installed profiles independent file lifetimes.
                let file = folder.appending(component: "XcodeHomeCloud-\(UUID().uuidString).provisionprofile")
                try profile.write(to: file, options: .withoutOverwriting)
                installed.append(file)
            }
            try await perform()
        } catch { failure = error }
        var leftovers: [String] = []
        for file in installed {
            do { try FileManager.default.removeItem(at: file) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            catch { leftovers.append("\(file.lastPathComponent) (\(error.localizedDescription))") }
        }
        if !leftovers.isEmpty {
            let original = failure.map { "\($0.localizedDescription) " } ?? ""
            throw HostSettingsError(original + "Could not remove temporary development profiles: " + leftovers.joined(separator: ", "))
        }
        if let failure { throw failure }
    }

    @concurrent private static func provisioningID() async throws -> String {
        struct Hardware: Decodable {
            struct Mac: Decodable { let provisioning_UDID: String }
            let SPHardwareDataType: [Mac]
        }
        let result = try await Subprocess.run(.path("/usr/sbin/system_profiler"), arguments: ["SPHardwareDataType", "-json"],
                                              output: .bytes(limit: 4_194_304), error: .discarded)
        guard result.terminationStatus.isSuccess,
              let identifier = try JSONDecoder().decode(Hardware.self, from: Data(result.standardOutput))
                .SPHardwareDataType.first?.provisioning_UDID, !identifier.isEmpty else {
            throw HostSettingsError("Could not read this Mac’s provisioning UDID from System Information.")
        }
        return identifier
    }

    private func profiles(on runner: String) async throws -> [Data] {
        guard !profiles.isEmpty else { return [] }
        let device = try await Self.provisioningID()
        var chosen: [Data] = []
        for data in profiles {
            let profile = try await SigningUpdate.decodeProfile(Profile.self, data: data)
            if profile.includes(device, at: .now) { chosen.append(data) }
        }
        if chosen.isEmpty {
            let bundles = Set(identity.profiles.map(\.bundle)).sorted().joined(separator: ", ")
            if identity.profiles.allSatisfy({ $0.expires <= .now }) {
                throw HostSettingsError("Renew the expired Mac development profiles for \(bundles) in Release Keys.")
            }
            throw HostSettingsError("Register \(runner) with Apple and include its provisioning UDID in the development profiles for \(bundles). Update Release Keys.")
        }
        return chosen
    }
}

extension ReleaseKeychain {
    package func developmentSigning(for repository: GitHubRepository) throws -> DevelopmentSigning? {
        guard repository.allowsNativeRunner else { return nil }
        for entry in try localKeys() {
            guard case .development = entry.key.kind,
                  entry.key.permissions.contains(where: { $0.operation == .development && $0.repository == repository }) else { continue }
            // Only issue a key while the admin can still revoke access.
            _ = try registry()
            return try DevelopmentSigning.stored(in: entry)
        }
        return nil
    }
}
