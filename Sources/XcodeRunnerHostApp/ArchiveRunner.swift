import ArtifactStoreKit
import CryptoKit
import DistributionKit
import Foundation
import Network
import ParameterStoreKit
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

enum ArchiveEvent: Codable, Sendable {
    case busy, accepted, bytes(Data)
    case finished(String?, failure: ArchiveFailure? = nil)
}

struct LocalDistributionService: DistributionService {
    unowned let settings: HostSettingsModel

    private func authorized<T>(_ env: SigningEnvironment, upload: Bool, client: UUID?,
                               succeeded: (T) -> Bool = { _ in true },
                               perform: @MainActor (AppStoreConnect) async throws -> T) async throws -> T {
        let host = settings
        @MainActor @Sendable func current(_ branch: String? = nil) async throws -> KeyAccess {
            try Task.checkCancellation()
            guard let actor = host.github.account?.id, let repo = host.github.selectedPrivateRepository(env.id),
                  host.isRunning, host.canDistribute(env), !upload || client != nil,
                  client.map({ host.mayRequest(env, from: $0) }) ?? true,
                  host.distribution.ledger.environments.contains(where: { $0.id == env.id && $0.revision == env.revision }) else {
                throw HostSettingsError("Review the repository, connected GitHub account and Allowed Macs in TestFlight.")
            }
            return try await host.releaseKeys.access(env, upload: upload, repository: repo, actor: actor, workflowBranch: branch)
        }
        let accessRepository = try await current().grant.repository
        let branch = try await host.github.workflowBranch(repository: accessRepository)
        let access = try await current(branch)
        @MainActor @Sendable func validate() async throws {
            guard try await current(branch) == access else { throw HostSettingsError("Key permissions changed.") }
        }
        let job = try await host.keyJobs.begin(access, on: host, client: client, validate: validate)
        defer { host.keyJobs.finish(job, on: host) }
        let store = try await host.releaseKeys.store(for: env, access: access) {
            try await host.keyJobs.check(job)
            try await validate()
        }
        let result = try await perform(store)
        job.success = succeeded(result)
        return result
    }

    func latest(_ environment: SigningEnvironment, client: UUID) async throws -> Int {
        try await authorized(environment, upload: false, client: client) { try await $0.latest(environment) }
    }

    func statuses(_ plans: [ArchivePlan], client: UUID?) async throws -> [UUID: Result<TestFlightStatus?, any Error>] {
        guard let first = plans.first else { return [:] }
        return try await authorized(first.environment, upload: false, client: client, succeeded: { results in
            results.values.allSatisfy { if case .success = $0 { return true } else { return false } }
        }) { store in
            var results: [UUID: Result<TestFlightStatus?, any Error>] = [:]
            for plan in plans {
                do {
                    results[plan.id] = .success(try await store.status(plan))
                } catch { results[plan.id] = .failure(error) }
            }
            return results
        }
    }

    func build(_ plan: ArchivePlan, to file: URL,
               progress: @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String {
        try await settings.operations.withArchiveWorkspace { folder, _ in
            let tar = folder.appending(path: "Source.tar.gz")
            try await settings.github.downloadRelease(plan, to: tar)
            return try await schedule(plan, tar: tar, file: file, progress: progress)
        }
    }

    func schedule(_ plan: ArchivePlan, tar: URL, file: URL,
                          progress: @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String {
        let job = ArchiveJob(plan)
        let peers = settings.managedMacs
        let requireDispatch: @MainActor @Sendable () throws -> Void = { [settings] in
            try Task.checkCancellation()
            guard settings.hostState == .running, settings.github.canDistribute(plan.environment) else {
                throw HostSettingsError("The coordinator stopped or the repository is no longer selected.")
            }
        }
        var queuedMacs: [UUID: ContinuousClock.Instant] = [:]
        func canReconnect(_ id: UUID) -> Bool {
            guard let deadline = queuedMacs[id], HostLink.clock.now < deadline else {
                queuedMacs[id] = nil
                return false
            }
            return true
        }
        while true {
            var busy = false
            var reasons: [String] = []
            for mac in settings.operations.archiveOrder(peers: peers.nativeMacs, coordinator: settings.management.hostID) {
                try requireDispatch()
                if let mac {
                    guard let endpoint = peers.endpoint(for: mac) else {
                        if canReconnect(mac.id) {
                            switch peers.status(of: mac.id) {
                            case .rejected, .incompatible: queuedMacs[mac.id] = nil
                            default: busy = true
                            }
                        }
                        reasons.append("\(mac.name) is offline.")
                        continue
                    }
                    do {
                        do { _ = try await peers.synchronizedSettings(of: mac, at: endpoint) }
                        catch HostAvailability.busy { throw HostAvailability.busy }
                        catch let error as HostLinkError where error.isConnectionFailure {
                            try Task.checkCancellation()
                            throw HostAvailability.retryDispatch(error.localizedDescription)
                        }
                        catch {
                            try Task.checkCancellation()
                            throw HostAvailability.unavailable(error.localizedDescription)
                        }
                        try requireDispatch()
                        return try await Self.remote(job, source: tar, to: file, mac: mac, endpoint: endpoint) { event in
                            if case .building = event {
                                try requireDispatch()
                                guard peers.mac(mac.id) != nil else { throw HostSettingsError("The runner is no longer paired.") }
                            }
                            try progress(event)
                        }
                    } catch HostAvailability.busy {
                        queuedMacs[mac.id] = HostLink.clock.now + RemoteOperation.keepaliveTimeout
                        busy = true
                    }
                    catch HostAvailability.retryDispatch(let reason) {
                        if canReconnect(mac.id) { busy = true }
                        reasons.append("\(mac.name): \(reason)")
                    }
                    catch HostAvailability.unavailable(let reason) {
                        queuedMacs[mac.id] = nil
                        reasons.append("\(mac.name): \(reason)")
                    }
                } else {
                    let slot: HostSettingsModel.ArchiveSlot
                    do { slot = try await settings.archiveSlot() }
                    catch HostAvailability.busy { busy = true; continue }
                    catch { reasons.append("\(HostPane.macName): \(error.localizedDescription)"); continue }
                    try requireDispatch()
                    try progress(.building(HostPane.macName))
                    try await settings.runArchive(job, slot: slot, source: tar, result: file)
                    try progress(.collecting)
                    return try await ArtifactStore.digest(file)
                }
            }
            guard busy else {
                throw HostSettingsError("No private runner is available for iOS jobs. " + reasons.joined(separator: " "))
            }
            try progress(.waiting(reasons))
            try await HostLink.clock.sleep(for: .seconds(3))
        }
    }

    static func remote(_ job: ArchiveJob, source: URL, to result: URL, mac: PairedMac, endpoint: NWEndpoint,
                       cancellationTimeout: Duration = HostLink.requestTimeout + .seconds(60),
                       progress: @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String {
        enum Phase: Equatable {
            case requesting, running, cancelling(Task<Void, any Error>)

            var cancellationTimer: Task<Void, any Error>? {
                if case .cancelling(let timer) = self { return timer }
                return nil
            }
        }
        let phase = Mutex(Phase.requesting)
        defer { phase.withLock { $0.cancellationTimer }?.cancel() }
        let cancel = AsyncStream<Void>.makeStream()
        // Keep the reply channel open until the runner releases its slot and reports any cleanup failure.
        let exchange = Task {
            try await HostLink.exchange(with: endpoint, key: mac.pairing.symmetricKey, identity: mac.id.uuidString, forOperation: true) { link in
                let reply = try await HostLink.within(HostLink.requestTimeout) {
                    try await link.send(.buildArchive(job))
                    return try await link.receive()
                }
                switch reply {
                case .archiveEvent(.busy): throw HostAvailability.busy
                case .archiveEvent(.accepted): break
                case .refused(let reason): throw HostAvailability.unavailable(reason)
                default: throw HostLinkError.unexpectedReply
                }
                phase.withLock { $0 = .running }
                try await progress(.building(mac.name, mac: mac.id))
                do {
                    try await ArtifactStore.stream(source) { data in
                        if phase.withLock({ $0.cancellationTimer != nil }) { throw CancellationError() }
                        try await link.send(.archiveChunk(data))
                    }
                    try await link.send(.archiveChunk(Data()))
                } catch is CancellationError where phase.withLock({ $0.cancellationTimer != nil }) {
                    // Send cancellation below, in order after the last chunk, and read the cleanup result.
                }
                return try await withThrowingTaskGroup(of: String.self) { group in
                    defer { group.cancelAll() }
                    group.addTask { try await receive(link, to: result, progress: progress) }
                    group.addTask {
                        for await _ in cancel.stream {
                            try await link.send(.distribution(.cancel(job.runID)))
                        }
                        throw CancellationError()
                    }
                    return try await group.next()!
                }
            }
        }
        do {
            return try await withTaskCancellationHandler {
                try await exchange.value
            } onCancel: {
                let notify = phase.withLock { phase in
                    guard phase == .running else { return false }
                    // The current chunk may block before the cancellation request can be sent.
                    let deadline = ContinuousClock.now + cancellationTimeout
                    phase = .cancelling(Task {
                        try await Task.sleep(until: deadline)
                        exchange.cancel()
                    })
                    return true
                }
                if notify { cancel.continuation.yield(()) }
                else { exchange.cancel() }
            }
        } catch {
            if Task.isCancelled {
                if phase.withLock({ $0.cancellationTimer != nil }), !(error is ArchiveFailure) {
                    let cause = exchange.isCancelled ? HostLinkError.timedOut : error
                    throw ArchiveFailure(cause, warnings: ["Could not confirm that \(mac.name) stopped the archive. \(cause.localizedDescription)"])
                }
                throw error
            }
            if phase.withLock({ $0 != .requesting }) || error is HostAvailability { throw error }
            if let failure = error as? HostLinkError, failure.isConnectionFailure {
                throw HostAvailability.retryDispatch(failure.localizedDescription)
            }
            throw HostAvailability.unavailable(error.localizedDescription)
        }
    }

    private nonisolated static func receive(
        _ link: HostLink.Exchange, to result: URL, progress: @MainActor @Sendable (ArchiveProgress) throws -> Void
    ) async throws -> String {
        let output = try ArtifactStore.output(result)
        defer { try? output.close() }
        var response = try await link.receive()
        // The worker releases its execution slot before sending the archive.
        if case .archiveEvent(.bytes) = response { try await progress(.collecting) }
        while case .archiveEvent(.bytes(let bytes)) = response {
            try output.write(contentsOf: bytes)
            response = try await link.receive()
        }
        switch response {
        case .archiveEvent(.finished(let digest, let failure)):
            if let failure { throw failure }
            try output.synchronize()
            guard let digest, try await ArtifactStore.digest(result) == digest else { throw HostSettingsError("Archive transfer failed verification.") }
            return digest
        case .refused(let reason): throw HostSettingsError(reason)
        default: throw HostLinkError.unexpectedReply
        }
    }

    func upload(_ plan: ArchivePlan, file: URL, digest: String, client: UUID, willSend: BeginTransfer) async throws {
        let developer = try settings.distributionDeveloperDirectory()
        try await authorized(plan.environment, upload: true, client: client) { store in
            try await settings.operations.withArchiveWorkspace { work, lease in
                try await ArchiveTools(root: work, developer: developer, lease: lease)
                    .deliver(plan, archive: file, digest: digest, store: store, willSend: willSend)
            }
        }
    }
}

extension HostSettingsModel: DistributionHost {
    func recordDistribution(_ change: DistributionEvent) {
        let client = change.client == management.hostID ? nil : change.client
        let category = change.restricted ? "keys" : "distribution"
        var event = auditEvent(category + "." + change.action, category: category, requester: client,
                               mac: change.runner, outcome: change.outcome)
        if let operation = change.operationID { event.operationID = operation.uuidString }
        if change.client == nil && ["appleStatus", "recovery", "saveProgress"].contains(change.action) {
            event.actor = "system"
            event.actorName = nil
            event.source = "system"
        }
        event.restricted = change.restricted
        event.details = change.details
        event.repository = change.repository.map(String.init)
        event.reason = change.reason
        audit.record(event)
    }

    var isRunning: Bool { hostState == .running }

    func requireDistributionAdmission() throws {
        guard try !isUpdatingHost() else { throw HostSettingsError("The coordinator is being updated. Retry when it returns.") }
    }

    func requireAdmin(_ client: UUID) throws {
        guard authorizesClient(client), client == management.hostID ||
                management.client(client).map(management.isAdmin) == true else {
            throw HostSettingsError("Ask an Admin to change the distribution settings.")
        }
    }

    func approvedMacs(_ proposed: [UUID: Data]) throws -> [UUID: Data] {
        for (id, digest) in proposed {
            guard let key = management.client(id)?.key, key.count == 32,
                  Data(SHA256.hash(data: key)) == digest else {
                throw HostSettingsError("The pairing changed. Select the allowed Macs again.")
            }
        }
        return proposed
    }

    func mayRequest(_ env: SigningEnvironment, from client: UUID) -> Bool {
        guard authorizesClient(client) else { return false }
        if client == management.hostID { return true }
        guard let key = management.client(client)?.key, key.count == 32 else { return false }
        return env.allowedMacs?[client] == Data(SHA256.hash(data: key))
    }

    func authorizesClient(_ id: UUID) -> Bool {
        management.coordinator == nil && hostState != .stopping && management.client(id) != nil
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

    struct ArchiveSlot {
        let reservation: HostExecutionPool.Reservation
        let developer: String?
        let buildService: URL?
    }

    func requireArchiveAdmission() throws {
        guard try !isUpdatingHost() else { throw HostAvailability.busy }
        if isPaused, try installation.updatePauseID() != nil { throw HostAvailability.busy }
        guard !installation.isPaused(for: .simulator), hostState == .running else { throw HostSettingsError("The runner is paused or unavailable.") }
    }

    func archiveSlot() async throws -> ArchiveSlot {
        try requireArchiveAdmission()
        guard let storage = operations.storage else { throw HostSettingsError("The runner is paused or unavailable.") }
        try await RemoteOperations.requireStorage(storage)
        let admission = RunnerWorkload.simulator.pool(in: pool)
        guard let configuration = try admission.configuration(), configuration.maximumConcurrentJobs > 0 else {
            throw HostSettingsError("The runner has no iOS job slots.")
        }
        guard let slot = try await admission.reserveAvailableSlot(for: .worker) else { throw HostAvailability.busy }
        try requireArchiveAdmission()
        let developer = try distributionDeveloperDirectory()
        let service = try jobOptions?.swiftBuild?.executable(in: installation.hostRoot)
        return ArchiveSlot(reservation: slot, developer: developer, buildService: service)
    }

    func runArchive(_ job: ArchiveJob, slot: ArchiveSlot, source: URL, result: URL,
                    xcodebuild: String = "/usr/bin/xcodebuild") async throws {
        try await operations.withArchiveWorkspace { root, lease in
            do {
                try await slot.reservation.withDescriptor { descriptor in
                    try await slot.reservation.waitUntilReady()
                    try await ArchiveTools(root: root, developer: slot.developer, lease: lease)
                        .archive(job, source: source, zip: result, slot: descriptor, xcodebuild: xcodebuild, buildService: slot.buildService)
                }
            } catch let failure as HostExecutionCleanupFailure {
                throw ArchiveFailure(failure.operationError ?? failure, warnings: failure.cleanupErrors.map(\.localizedDescription))
            }
        }
    }

    func acceptArchive(_ job: ArchiveJob, xcodebuild: String = "/usr/bin/xcodebuild", next: @escaping @Sendable () async throws -> HostLinkRequest,
                       reply: @escaping @Sendable (HostLinkReply) async throws -> Void) async throws {
        let endActivity = beginActivity()
        defer { endActivity() }
        try await withThrowingTaskGroup(of: String?.self) { group in
            // Cancelling a pending receive closes the connection. Send the final reply first.
            defer { group.cancelAll() }
            let response: HostLinkReply
            var accepted = false
            // The coordinator needs the final digest even after the workspace has been cleaned up.
            defer { if accepted { archivesFromCoordinator -= 1 } }
            do {
                let slot = try await archiveSlot()
                let digest = try await operations.withArchiveWorkspace { folder, _ in
                    let source = folder.appending(path: "Source.tar.gz")
                    let result = folder.appending(path: "Archive.zip")
                    let output = try ArtifactStore.output(source)
                    try requireArchiveAdmission()
                    try await reply(.archiveEvent(.accepted))
                    accepted = true
                    archivesFromCoordinator += 1
                    while true {
                        let request = try await HostLink.within(.seconds(60), next)
                        if case .distribution(.cancel(let id)) = request, id == job.runID { throw CancellationError() }
                        guard case .archiveChunk(let bytes) = request else { throw HostLinkError.unexpectedReply }
                        if bytes.isEmpty { break }
                        try output.write(contentsOf: bytes)
                    }
                    try output.close()
                    group.addTask {
                        try await self.runArchive(job, slot: slot, source: source, result: result, xcodebuild: xcodebuild)
                        let digest = try await ArtifactStore.digest(result)
                        try await ArtifactStore.stream(result) { data in try await reply(.archiveEvent(.bytes(data))) }
                        return digest
                    }
                    group.addTask {
                        // The coordinator sends nothing else after the checkout except cancellation.
                        while case .distribution(.cancel(let id)) = try? await next(), id != job.runID { continue }
                        return nil
                    }
                    if let digest = try await group.next()! { return digest }
                    group.cancelAll()
                    _ = try await group.next()
                    throw CancellationError()
                }
                response = .archiveEvent(.finished(digest))
            } catch HostAvailability.busy {
                response = .archiveEvent(.busy)
            } catch {
                let failure = ArchiveFailure(error)
                if accepted {
                    response = .archiveEvent(.finished(nil, failure: failure))
                } else {
                    response = .refused([failure.message, failure.cleanupWarning].compactMap { $0 }.joined(separator: " "))
                }
            }
            try await reply(response)
        }
    }
}
