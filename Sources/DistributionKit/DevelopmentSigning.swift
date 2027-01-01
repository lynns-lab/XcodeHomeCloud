import Darwin
import Foundation
import Security
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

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
        return .development(archive: archive, profiles: profiles)
    }

    @concurrent package static func registration(_ certificate: Data, password: String, profiles: [Data],
                                                temporaryDirectory: URL = .temporaryDirectory) async throws -> ReleaseKeyRequest.Material {
        let archive = try await withRegistration(in: temporaryDirectory) { folder in
            try await ReleaseIdentity.transfer(certificate, password: password, in: folder)
        }
        return .development(archive: archive, profiles: profiles)
    }

    @concurrent static func withRegistration(in temporaryDirectory: URL, perform: @Sendable (URL) async throws -> ReleaseIdentity) async throws -> ReleaseIdentity {
        let folder = registrationFolder(in: temporaryDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Different teams may finish issuance together. Wait for the process
        // holding the file lock without blocking Swift's cooperative executor.
        let acquired: Int32? = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try cleanRegistrations(in: folder, wait: true) })
            }
        }
        guard let lock = acquired else { throw CocoaError(.fileNoSuchFile) }
        defer { close(lock) }
        try Task.checkCancellation()
        return try await perform(folder)
    }

    static func registrationFolder(in directory: URL) -> URL {
        directory.appending(component: "lynnpd.xcodehomerunner.development-imports", directoryHint: .isDirectory)
    }

    /// Both a paired app and a local service can register identities. Neither
    /// can recover an import while the other process is using the keychain.
    package static func recoverRegistrations(temporaryDirectory: URL = .temporaryDirectory) throws {
        if let lock = try cleanRegistrations(in: registrationFolder(in: temporaryDirectory)) { close(lock) }
    }

    private static func cleanRegistrations(in folder: URL, wait: Bool = false) throws -> Int32? {
        let fd = open(folder.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        while flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            if !wait && code == EWOULDBLOCK { return nil }
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            var failures: [String] = []
            for file in files {
                do { try ReleaseIdentity.recoverTemporaryKeychain(file) }
                catch { failures.append("\(file.lastPathComponent) (\(error.localizedDescription))") }
            }
            if !failures.isEmpty {
                throw HostSettingsError("Could not clean up development identity imports: " + failures.joined(separator: ", "))
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }
}

/// Only the coordinator and the selected native runner handle these bytes.
package struct DevelopmentSigning: Codable, Equatable, Sendable {
    let identity: DevelopmentIdentity
    let archive: ReleaseIdentity
    let profiles: [Data]
    package var selection: DevelopmentProfileSelection?

    struct Profile: Decodable {
        struct Entitlements: Decodable {
            let application: String
            enum CodingKeys: String, CodingKey { case application = "com.apple.application-identifier" }
        }
        // Xcode compares PROVISIONING_PROFILE_SPECIFIER against the original
        // spelling, including the case of the UUID in the signed profile.
        let uuid: String
        let teams: [String]
        let expires: Date
        let entitlements: Entitlements
        let certificates: [Data]
        let devices: [String]?
        var xcodeManaged: Bool?

        enum CodingKeys: String, CodingKey {
            case uuid = "UUID", teams = "TeamIdentifier", expires = "ExpirationDate", entitlements = "Entitlements"
            case certificates = "DeveloperCertificates", devices = "ProvisionedDevices"
            case xcodeManaged = "IsXcodeManaged"
        }

        func includes(_ device: String, at date: Date) -> Bool {
            expires > date && devices?.contains { $0.caseInsensitiveCompare(device) == .orderedSame } == true
        }

        func summary(for certificate: Data, team: String) throws -> DevelopmentIdentity.Profile {
            let bundle = entitlements.application.split(separator: ".", maxSplits: 1)
            guard let uuid = UUID(uuidString: uuid), bundle.count == 2, devices?.isEmpty == false else {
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

    // Manual imports can contain independent sets of files for different Macs.
    // Registration produces one summary per file in input order.
    func excludingInactiveProfiles(_ inactive: Set<UUID>) -> Self? {
        let kept = zip(identity.profiles, profiles).filter { !inactive.contains($0.0.id) && $0.0.expires > .now }
        guard !kept.isEmpty else { return nil }
        let ids = Set(kept.map(\.0.id))
        let remaining = selection.map { selection in
            DevelopmentProfileSelection(team: selection.team, specifiers: selection.specifiers.filter {
                UUID(uuidString: $0.value).map(ids.contains) == true
            })
        }
        return Self(identity: .init(certificate: identity.certificate, profiles: kept.map(\.0)), archive: archive,
                    profiles: kept.map(\.1), selection: remaining)
    }

    @concurrent static func prepare(archive: ReleaseIdentity?, profiles: [Data],
                                    previous: ReleaseKeychain.Entry?) async throws -> Self {
        let current = archive == nil || profiles.isEmpty ? try previous.map(stored) : nil
        guard let archive = archive ?? current?.archive else { throw HostSettingsError("Select an Apple Development identity with its private key.") }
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
        return Self(identity: .init(certificate: identity, profiles: summaries), archive: archive, profiles: files,
                    selection: profiles.isEmpty ? current?.selection : nil)
    }

    @concurrent package func withIdentity(on runner: String, files: Files,
                                          perform: @Sendable () async throws -> Void) async throws {
        guard let expires = identity.certificate.expiration, expires > .now else {
            throw HostSettingsError("The Apple Development certificate expired. Replace it in Release Keys.")
        }
        let selected = try await profiles(on: runner)
        try await files.withProfiles(selected) {
            try await archive.withSigningKeychain(in: files.directory, forXcode: true) { _ in
                try await perform()
            }
        }
    }

    package struct CleanupFailure: LocalizedError, Sendable {
        let items: [URL]
        let message: String
        package var errorDescription: String? { message }
    }

    package actor Files {
        nonisolated let directory: URL
        nonisolated let profiles: URL

        // Xcode indexes the embedded UUID and can choose a different job's copy.
        // Give identical profiles one path for the lifetime of all their users.
        private var installed: [Data: (marker: URL, users: Set<UUID>)] = [:]

        package init(_ installation: HostInstallation) {
            directory = installation.hostRoot.appending(path: "DevelopmentSigning")
            profiles = installation.homeDirectory.appending(path: "Library/Developer/Xcode/UserData/Provisioning Profiles")
        }

        func withProfiles(_ selected: [Data], perform: @Sendable () async throws -> Void) async throws {
            let files = FileManager.default
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !selected.isEmpty { try files.createDirectory(at: profiles, withIntermediateDirectories: true) }
            let request = UUID()
            var failure: (any Error)?
            do {
                for profile in selected {
                    if installed[profile] != nil {
                        installed[profile]?.users.insert(request)
                        continue
                    }
                    // Record ownership before writing outside the host directory.
                    let name = "XcodeHomeCloud-\(UUID().uuidString).provisionprofile"
                    let marker = directory.appending(component: name)
                    try Data().write(to: marker, options: .withoutOverwriting)
                    installed[profile] = (marker, [request])
                    try profile.write(to: profiles.appending(component: name), options: .withoutOverwriting)
                }
                try await perform()
            } catch { failure = error }
            let markers = selected.compactMap { profile -> URL? in
                guard installed[profile]?.users.remove(request) != nil,
                      installed[profile]?.users.isEmpty == true else { return nil }
                return installed.removeValue(forKey: profile)?.marker
            }
            try remove(markers, after: failure)
        }

        /// The service holds its exclusive installation lock and has not yet started accepting jobs.
        package func recover() throws {
            let leftovers: [URL]
            do { leftovers = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }
            try remove(leftovers, after: nil)
        }

        // The runner may be signing other jobs. Only retry this request's files.
        package func retry(_ failure: CleanupFailure) throws {
            try remove(failure.items, after: nil)
        }

        private func remove(_ items: [URL], after failure: (any Error)?) throws {
            var problems: [String] = []
            var leftovers = (failure as? CleanupFailure)?.items ?? []
            for item in items {
                do {
                    let stem = item.deletingPathExtension().lastPathComponent
                    switch item.pathExtension {
                    case "provisionprofile" where stem.hasPrefix("XcodeHomeCloud-") &&
                        UUID(uuidString: String(stem.dropFirst("XcodeHomeCloud-".count))) != nil:
                        // A marker can survive a crash on either side of the profile write or removal.
                        let file = profiles.appending(component: item.lastPathComponent)
                        if unlink(file.path) != 0, errno != ENOENT { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                        try FileManager.default.removeItem(at: item)
                    case "keychain-db": try ReleaseIdentity.recoverTemporaryKeychain(item)
                    default: continue
                    }
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    continue
                } catch {
                    leftovers.append(item)
                    problems.append("\(item.lastPathComponent) (\(error.localizedDescription))")
                }
            }
            if !problems.isEmpty {
                let original = failure.map { "\($0.localizedDescription) " } ?? ""
                let message = original + "Could not clean up development signing files: " + problems.joined(separator: ", ")
                throw CleanupFailure(items: leftovers, message: message)
            }
            if let failure { throw failure }
        }
    }

    package static func provisioningDevice() async throws -> Data {
        try await DevelopmentProvisioning.Mac.fingerprint(provisioningID())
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

/// Pin imported identities to their certificate. A managed identity may rotate
/// while a job is queued, but only within the same admin-approved enrollment.
package struct DevelopmentSigningGrant: Codable, Equatable, Sendable {
    let permission: UUID
    let certificate: String?
    package let identity: DevelopmentSigningIdentity
    package var enrollment: UUID?

    func matches(_ current: Self) -> Bool {
        guard let enrollment else { return self == current }
        return permission == current.permission && enrollment == current.enrollment
    }
}

extension ReleaseKeychain {
    private func developmentKey(for id: Int) throws -> (entry: Entry, repository: GitHubRepository, grant: DevelopmentSigningGrant)? {
        for entry in try localKeys() {
            guard case .development(let identity) = entry.key.kind,
                  let grant = entry.key.permissions.first(where: { $0.operation == .development && $0.repository.id == id }),
                  grant.repository.allowsNativeRunner else { continue }
            let certificate = identity?.certificate
            guard certificate != nil || entry.key.provisioning != nil else { continue }
            let selection = DevelopmentSigningIdentity(name: certificate?.name ?? "Apple Development", selector: certificate?.selector,
                                                       team: certificate?.teamID ?? entry.key.provisioning?.team,
                                                       managedBundles: entry.key.provisioning?.bundles)
            return (entry, grant.repository, .init(permission: grant.id, certificate: certificate?.id, identity: selection,
                                                   enrollment: entry.key.provisioning?.enrollment))
        }
        return nil
    }

    package func developmentGrant(for id: Int, named name: String) throws -> DevelopmentSigningGrant? {
        guard let key = try developmentKey(for: id),
              key.repository.fullName.caseInsensitiveCompare(name) == .orderedSame else { return nil }
        return key.grant
    }

    package func developmentRepository(_ id: Int, grant: DevelopmentSigningGrant) throws -> GitHubRepository? {
        guard let key = try developmentKey(for: id), grant.matches(key.grant) else { return nil }
        return key.repository
    }

    package func developmentSigning(for repository: GitHubRepository, grant: DevelopmentSigningGrant,
                                    device: Data? = nil,
                                    afterRenewal: @MainActor @Sendable () async throws -> Void = {}) async throws -> DevelopmentSigning? {
        guard let key = try developmentKey(for: repository.id),
              grant.matches(key.grant), key.repository == repository else { return nil }
        if let policy = key.entry.key.provisioning, !policy.macs.contains(where: { $0.hardware == device }) {
            throw HostSettingsError("This runner is not one of the registered Macs selected for automatic signing in Release Keys.")
        }
        if key.entry.pendingProvisioning != nil || key.entry.key.needsDevelopmentRenewal(at: .now) {
            try await renewDevelopment(key.entry)
            try await afterRenewal()
        }
        // Only issue a key while the admin can still revoke access.
        _ = try registry()
        guard let live = try developmentKey(for: repository.id),
              grant.matches(live.grant), live.repository == repository else { return nil }
        if live.entry.key.provisioning == nil, case .profiles(let ids) = live.entry.key.inactiveDevelopment,
           let active = try DevelopmentSigning.stored(in: live.entry).excludingInactiveProfiles(ids) {
            return active
        }
        if live.entry.key.inactiveDevelopment != nil ||
            (live.entry.key.provisioning != nil && !live.entry.key.hasUsableDevelopmentSigning(at: .now)) {
            let message = live.entry.key.provisioningIssue ?? "Apple no longer lists the saved certificate or profile as active."
            throw HostSettingsError("Automatic development signing failed. \(message) Check Release Keys on the coordinator.")
        }
        return try DevelopmentSigning.stored(in: live.entry)
    }
}
