import ArtifactStoreKit
import DistributionKit
import Foundation
import Network
import ParameterStoreKit
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

enum ArchiveEvent: Codable, Sendable {
    case busy, accepted, bytes(Data), finished(String)
}

struct LocalDistributionService: DistributionService {
    unowned let settings: HostSettingsModel

    func latest(_ environment: SigningEnvironment) async throws -> Int {
        try await AppStoreConnect(environment, root: settings.installation.hostRoot).latest(environment)
    }

    func status(_ plan: ArchivePlan) async throws -> TestFlightStatus? {
        try await AppStoreConnect(plan.environment, root: settings.installation.hostRoot).status(plan)
    }

    func build(_ plan: ArchivePlan, to file: URL,
               progress: @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String {
        try await settings.operations.withArchiveWorkspace { folder, _ in
            let tar = folder.appending(path: "Source.tar.gz")
            try await settings.github.downloadRelease(plan, to: tar)
            return try await schedule(plan, tar: tar, file: file, progress: progress)
        }
    }

    private func schedule(_ plan: ArchivePlan, tar: URL, file: URL,
                          progress: @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String {
        let job = ArchiveJob(plan)
        let peers = settings.managedMacs
        let requireDispatch: @MainActor @Sendable () throws -> Void = { [settings] in
            try Task.checkCancellation()
            guard settings.hostState == .running, settings.github.canDistribute(plan.environment) else {
                throw HostSettingsError("The host stopped or the repository is no longer selected.")
            }
        }
        while true {
            var busy = false
            var reasons: [String] = []
            for mac in settings.operations.archiveOrder(peers: peers.nativeMacs) {
                try requireDispatch()
                if let mac {
                    guard let endpoint = peers.endpoint(for: mac) else {
                        reasons.append("\(mac.name) is offline.")
                        continue
                    }
                    do { _ = try await peers.synchronizedSettings(of: mac, at: endpoint) }
                    catch { reasons.append("\(mac.name): \(error.localizedDescription)"); continue }
                    try requireDispatch()
                    do {
                        return try await Self.remote(job, source: tar, to: file, mac: mac, endpoint: endpoint) {
                            try requireDispatch()
                            guard peers.mac(mac.id) != nil else { throw HostSettingsError("The runner is no longer paired.") }
                            try progress(.building(mac.name))
                        }
                    } catch HostAvailability.busy { busy = true }
                    catch HostAvailability.unavailable(let reason) { reasons.append("\(mac.name): \(reason)") }
                } else {
                    let slot: HostExecutionPool.Reservation
                    do { slot = try await settings.archiveSlot() }
                    catch HostAvailability.busy { busy = true; continue }
                    catch { reasons.append("\(HostPane.macName): \(error.localizedDescription)"); continue }
                    try requireDispatch()
                    try progress(.building(HostPane.macName))
                    try await settings.runArchive(job, slot: slot, source: tar, result: file)
                    return try await ArtifactStore.digest(file)
                }
            }
            guard busy else {
                throw HostSettingsError("No private runner is available for iOS jobs. " + reasons.joined(separator: " "))
            }
            try progress(.waiting(reasons))
            try await Task.sleep(for: .seconds(3))
        }
    }

    private static func remote(_ job: ArchiveJob, source: URL, to result: URL, mac: PairedMac, endpoint: NWEndpoint,
                               beforeTransfer: @escaping @MainActor @Sendable () throws -> Void) async throws -> String {
        let accepted = Mutex(false)
        do {
            return try await HostLink.exchange(with: endpoint, key: mac.pairing.symmetricKey, identity: mac.id.uuidString, forOperation: true) { link in
                let reply = try await HostLink.within(HostLink.requestTimeout) {
                    try await link.send(.buildArchive(job))
                    return try await link.receive()
                }
                switch reply {
                case .archiveEvent(.busy): throw HostAvailability.busy
                case .archiveEvent(.accepted): accepted.withLock { $0 = true }
                case .refused(let reason): throw HostAvailability.unavailable(reason)
                default: throw HostLinkError.unexpectedReply
                }
                try await beforeTransfer()
                try await ArtifactStore.stream(source) { data in try await link.send(.archiveChunk(data)) }
                try await link.send(.archiveChunk(Data()))
                let output = try ArtifactStore.output(result)
                defer { try? output.close() }
                while true {
                    switch try await link.receive() {
                    case .archiveEvent(.bytes(let bytes)): try output.write(contentsOf: bytes)
                    case .archiveEvent(.finished(let digest)):
                        try output.synchronize()
                        guard try await ArtifactStore.digest(result) == digest else { throw HostSettingsError("Archive transfer failed verification.") }
                        return digest
                    case .refused(let reason): throw HostSettingsError(reason)
                    default: throw HostLinkError.unexpectedReply
                    }
                }
            }
        } catch {
            try Task.checkCancellation()
            if accepted.withLock({ $0 }) || error is HostAvailability { throw error }
            throw HostAvailability.unavailable(error.localizedDescription)
        }
    }

    func upload(_ plan: ArchivePlan, file: URL, digest: String, willSend: @MainActor () async throws -> Void) async throws {
        let store = try AppStoreConnect(plan.environment, root: settings.installation.hostRoot)
        let developer = try settings.distributionDeveloperDirectory()
        try await settings.operations.withArchiveWorkspace { work, lease in
            try await ArchiveTools(root: work, developer: developer, lease: lease)
                .deliver(plan, archive: file, digest: digest, store: store, willSend: willSend)
        }
    }
}

extension HostSettingsModel: DistributionHost {
    var isRunning: Bool { hostState == .running }

    func authorizesDashboard(_ id: UUID) -> Bool {
        management.manager == nil && hostState != .stopping && management.dashboards.contains { $0.id == id }
    }

    func hasPrivateRepository(_ id: Int) -> Bool { github.selectedPrivateRepository(id) != nil }
    func canDistribute(_ environment: SigningEnvironment) -> Bool { github.canDistribute(environment) }

    func releaseCommit(_ environment: SigningEnvironment) async throws -> String {
        try await github.releaseCommit(environment)
    }
}

extension HostSettingsModel {
    func distributionDeveloperDirectory() throws -> String? {
        try optionsForJobs().values(for: .environment)["DEVELOPER_DIR"] ?? installation.developerDirectory()?.path
    }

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
        guard !isPaused else { throw HostSettingsError("Runner unavailable.") }
        let developer = try distributionDeveloperDirectory()
        try await operations.withArchiveWorkspace { root, lease in
            try await slot.withDescriptor { descriptor in
                try await ArchiveTools(root: root, developer: developer, lease: lease)
                    .archive(job, source: source, zip: result, slot: descriptor)
            }
        }
    }

    func acceptArchive(_ job: ArchiveJob, next: @escaping @Sendable () async throws -> HostLinkRequest,
                       reply: @escaping @Sendable (HostLinkReply) async throws -> Void) async throws {
        do {
            let slot = try await archiveSlot()
            try await operations.withArchiveWorkspace { folder, _ in
                let source = folder.appending(path: "Source.tar.gz")
                let result = folder.appending(path: "Archive.zip")
                let output = try ArtifactStore.output(source)
                try await reply(.archiveEvent(.accepted))
                while true {
                    guard case .archiveChunk(let bytes) = try await HostLink.within(.seconds(60), next) else { throw HostLinkError.unexpectedReply }
                    if bytes.isEmpty { break }
                    try output.write(contentsOf: bytes)
                }
                try output.close()
                try await self.runArchive(job, slot: slot, source: source, result: result)
                let digest = try await ArtifactStore.digest(result)
                try await ArtifactStore.stream(result) { data in try await reply(.archiveEvent(.bytes(data))) }
                try await reply(.archiveEvent(.finished(digest)))
            }
        } catch HostAvailability.busy { try await reply(.archiveEvent(.busy)) }
        catch { try await reply(.refused(error.localizedDescription)) }
    }
}
