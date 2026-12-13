import CryptoKit
import Foundation
import Network
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// The only input that may cross the manager-to-runner link in addition to source bytes.
struct ArchiveJob: Codable, Sendable {
    let project: String
    let scheme: String
    let number: Int
    let team: String

    init(_ plan: ArchivePlan) {
        project = plan.environment.project
        scheme = plan.environment.scheme
        number = plan.number
        team = plan.environment.teamID
    }
}

enum ArchiveEvent: Codable, Sendable {
    case busy, accepted, bytes(Data), finished(String)
}

@MainActor
protocol DistributionService {
    func latest(_ environment: SigningEnvironment) async throws -> Int
    func build(_ plan: ArchivePlan, to file: URL) async throws -> (digest: String, runner: String)
    func upload(_ plan: ArchivePlan, file: URL, digest: String) async throws
    func status(_ plan: ArchivePlan) async throws -> TestFlightStatus?
}

struct UploadPreparationFailure: LocalizedError {
    let errorDescription: String?
}

struct LocalDistributionService: DistributionService {
    unowned let settings: HostSettingsModel

    @concurrent static func digest(_ url: URL) async throws -> String {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hash = SHA256()
        while let data = try input.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func latest(_ environment: SigningEnvironment) async throws -> Int {
        try await AppStoreConnect(environment).latest(environment)
    }

    func status(_ plan: ArchivePlan) async throws -> TestFlightStatus? {
        try await AppStoreConnect(plan.environment).status(plan)
    }

    func build(_ plan: ArchivePlan, to file: URL) async throws -> (digest: String, runner: String) {
        let directory = file.deletingLastPathComponent()
        let tar = directory.appending(path: plan.id.uuidString + ".tar.gz")
        try await settings.github.downloadRelease(plan, to: tar)
        defer { try? FileManager.default.removeItem(at: tar) }
        let job = ArchiveJob(plan)
        let peers = settings.managedMacs
        while true {
            var busy = false
            var reasons: [String] = []
            for mac in settings.operations.archiveOrder(peers: peers.nativeMacs) {
                try Task.checkCancellation()
                guard settings.hostState == .running, settings.github.canDistribute(plan.environment) else {
                    throw HostSettingsError("The host stopped or the repository is no longer selected.")
                }
                if let mac {
                    guard let endpoint = peers.endpoint(for: mac) else { continue }
                    do {
                        let digest = try await Self.remote(job, source: tar, to: file, mac: mac, endpoint: endpoint)
                        return (digest, mac.name)
                    } catch HostAvailability.busy { busy = true }
                    catch HostAvailability.unavailable(let reason) { reasons.append("\(mac.name): \(reason)") }
                } else {
                    let slot: HostExecutionPool.Reservation
                    do { slot = try await settings.archiveSlot() }
                    catch HostAvailability.busy { busy = true; continue }
                    catch { reasons.append(error.localizedDescription); continue }
                    try await settings.runArchive(job, slot: slot, source: tar, result: file)
                    return (try await Self.digest(file), HostPane.macName)
                }
            }
            guard busy else {
                throw HostSettingsError("No private runner is available for iOS jobs. " + reasons.joined(separator: " "))
            }
            try await Task.sleep(for: .seconds(3))
        }
    }

    private static func remote(_ job: ArchiveJob, source: URL, to result: URL, mac: PairedMac, endpoint: NWEndpoint) async throws -> String {
        try await HostLink.exchange(with: endpoint, key: mac.pairing.symmetricKey, identity: mac.id.uuidString, forOperation: true) { link in
            let reply: HostLinkReply
            do {
                reply = try await HostLink.within(HostLink.requestTimeout) {
                    try await link.send(.buildArchive(job))
                    return try await link.receive()
                }
            } catch { throw HostAvailability.unavailable(error.localizedDescription) }
            switch reply {
            case .archiveEvent(.busy): throw HostAvailability.busy
            case .archiveEvent(.accepted): break
            case .refused(let reason): throw HostAvailability.unavailable(reason)
            default: throw HostLinkError.unexpectedReply
            }
            try await Self.stream(source) { data in try await link.send(.archiveChunk(data)) }
            try await link.send(.archiveChunk(Data()))
            let output = try Self.output(result)
            defer { try? output.close() }
            while true {
                switch try await link.receive() {
                case .archiveEvent(.bytes(let bytes)): try output.write(contentsOf: bytes)
                case .archiveEvent(.finished(let digest)):
                    try output.synchronize()
                    guard try await Self.digest(result) == digest else { throw HostSettingsError("Archive transfer failed verification.") }
                    return digest
                case .refused(let reason): throw HostSettingsError(reason)
                default: throw HostLinkError.unexpectedReply
                }
            }
        }
    }

    nonisolated static func output(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    @concurrent static func stream(_ url: URL, send: @Sendable (Data) async throws -> Void) async throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            try await send(bytes)
        }
    }

    func upload(_ plan: ArchivePlan, file: URL, digest: String) async throws {
        let work = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let store: AppStoreConnect
        let package: URL
        let tools = ArchiveTools(root: work, developer: try settings.installation.developerDirectory())
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let copy = work.appending(path: "Archive.zip")
            try FileManager.default.copyItem(at: file, to: copy)
            guard try await Self.digest(copy) == digest else { throw HostSettingsError("Archive changed before signing.") }
            store = try AppStoreConnect(plan.environment)
            package = try await tools.prepareUpload(plan, zip: copy)
            guard try await store.status(plan) == nil else { throw HostSettingsError("The build is already on App Store Connect.") }
        } catch { throw UploadPreparationFailure(errorDescription: error.localizedDescription) }
        try await tools.upload(package, credentials: store.credentials)
    }
}

extension HostSettingsModel {
    func archiveSlot() async throws -> HostExecutionPool.Reservation {
        guard !isPaused, hostState == .running, let storage = operations.storage else {
            throw HostSettingsError("The runner is paused or unavailable.")
        }
        try await RemoteOperations.requireStorage(storage)
        let admission = RunnerWorkload.simulator.pool(in: pool)
        guard let configuration = try admission.configuration(), configuration.maximumConcurrentJobs > 0 else {
            throw HostSettingsError("The runner has no iOS job slots.")
        }
        guard let slot = try await admission.reserveAvailableSlot() else { throw HostAvailability.busy }
        return slot
    }

    func runArchive(_ job: ArchiveJob, slot: HostExecutionPool.Reservation, source: URL, result: URL) async throws {
        guard let storage = operations.storage, !isPaused else { throw HostSettingsError("Runner unavailable.") }
        let root = storage.workDirectory.appending(path: UUID().uuidString)
        let developer = try installation.developerDirectory()
        try await slot.withDescriptor { descriptor in
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            try await ArchiveTools(root: root, developer: developer).archive(job, source: source, zip: result, slot: descriptor)
        }
    }

    func acceptArchive(_ job: ArchiveJob, next: @escaping @Sendable () async throws -> HostLinkRequest,
                       reply: @escaping @Sendable (HostLinkReply) async throws -> Void) async throws {
        do {
            let slot = try await archiveSlot()
            guard let storage = operations.storage else { throw HostSettingsError("No build storage available.") }
            let folder = storage.workDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let source = folder.appending(path: "Source.tar.gz")
            let result = folder.appending(path: "Archive.zip")
            let output = try LocalDistributionService.output(source)
            try await reply(.archiveEvent(.accepted))
            while true {
                guard case .archiveChunk(let bytes) = try await HostLink.within(.seconds(60), next) else { throw HostLinkError.unexpectedReply }
                if bytes.isEmpty { break }
                try output.write(contentsOf: bytes)
            }
            try output.close()
            try await runArchive(job, slot: slot, source: source, result: result)
            let digest = try await LocalDistributionService.digest(result)
            try await LocalDistributionService.stream(result) { data in try await reply(.archiveEvent(.bytes(data))) }
            try await reply(.archiveEvent(.finished(digest)))
        } catch HostAvailability.busy { try await reply(.archiveEvent(.busy)) }
        catch { try await reply(.refused(error.localizedDescription)) }
    }
}
