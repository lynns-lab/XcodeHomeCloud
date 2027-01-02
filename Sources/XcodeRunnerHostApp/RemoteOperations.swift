import CryptoKit
import Darwin
import DistributionKit
import CompilerCacheKit
import Foundation
import Network
import OSLog
import ParameterStoreKit
import RunnerBuildKit
import Subprocess
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// Runs the builds and tests that clients send, as this Mac's runners run their jobs: with its storage, its saved
/// Xcode, and its job limit.
@MainActor
final class RemoteOperations {
    private let installation: HostInstallation
    /// The command-line tool that jobs on this Mac use.
    private let tool: URL
    private let runnerName: String
    private let keepaliveTimeout: Duration
    private let clock = HostLink.clock
    private let beginActivity: RunActivity.Begin
    private nonisolated static let logger = Logger(subsystem: "lynnpd.xcodehomerunner", category: "Client operation")
    /// The storage that jobs use, once the runner prepared it.
    var storage: HostInstallation.Storage?
    weak var sharedCompilerCache: SharedCompilerCache?
    let timeline: GitHubJobTimeline
    // The runner creates its settings before acquiring the installation lock.
    weak var host: HostSettingsModel?
    private(set) lazy var history = RunHistory(root: installation.hostRoot, audit: host.map {
        SubmissionAudit(host: $0)
    })
    struct SubmissionHoldEnded: LocalizedError {
        var errorDescription: String? { "Lost contact while waiting for an execution slot." }
    }

    /// Inputs to the expensive Xcode destination check and the workflow planner.
    fileprivate struct Eligibility: Equatable {
        let command: RemoteOperation.Command
        let savedXcode: URL?
        let jobXcode: String?
        let runnerLabels: [String]
        let environmentLabels: [String]?
        let installedXcodes: [InstalledXcode]
        let storageAccess: XcodeStorageAccess
    }

    @MainActor fileprivate final class Pending {
        let key: HostRun.ID
        let waiterID: UUID

        struct LocalCandidate {
            enum State {
                case preparingStorage
                case queued(HostExecutionPool.WaitingJob, requestedAt: Date)
            }

            let directory: URL
            let workload: RunnerWorkload
            let state: State
            let eligibility: Eligibility
            let recheckAt: ContinuousClock.Instant

            var waiter: HostExecutionPool.WaitingJob? {
                if case .queued(let waiter, _) = state { waiter } else { nil }
            }
        }

        var local: LocalCandidate?
        var expires: Task<Void, Never>?
        enum Contact {
            case unmonitored
            case held(Hold)
            case ended
        }

        // A new monitor may already be active while an earlier offer is unwinding.
        enum Dispatch {
            case waiting
            case offering(authorizedBy: Hold?)
        }

        var contact = Contact.unmonitored
        var dispatch = Dispatch.waiting
        var peers: [UUID: RemoteOperationClient.SubmissionHold] = [:]
        var firstRunnerIndex: Int?
        var environmentRepositoryID: Int?
        var valueRequest: UUID?

        init(key: HostRun.ID) {
            self.key = key
            // A worker can retain the old hold across a coordinator restart. Keep the same
            // queue identity without exposing client or submission IDs in capacity reports.
            let digest = SHA256.hash(data: Data("XcodeHomeRunner waiter \(key.client) \(key.submission)".utf8))
            waiterID = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        }

        var hold: Hold? {
            if case .held(let hold) = contact { hold } else { nil }
        }

        var dispatching: Bool {
            if case .offering = dispatch { true } else { false }
        }

        func checkWaiting() throws {
            if case .ended = contact { throw SubmissionHoldEnded() }
            if hold?.isExpired == true { throw SubmissionHoldEnded() }
            if case .offering(let original?) = dispatch, hold !== original { throw SubmissionHoldEnded() }
        }

        func renew(_ hold: Hold, timeout: Duration) throws {
            guard self.hold === hold else { throw CancellationError() }
            let now = hold.clock.now
            guard now < hold.deadline else { return }
            hold.deadline = now.advanced(by: timeout)
            // Workers hear from the paired Mac through the coordinator. A coordinator cannot renew their
            // waiters indefinitely on its own after its client goes quiet.
            for peer in peers.values { peer.renew() }
        }
    }

    @MainActor fileprivate final class Hold {
        let token: UUID
        let clock: any HostDeadlineClock
        var deadline: ContinuousClock.Instant

        init(token: UUID, timeout: Duration, clock: any HostDeadlineClock) {
            self.token = token
            self.clock = clock
            deadline = clock.now.advanced(by: timeout)
        }

        var isExpired: Bool { clock.now >= deadline }

        func waitUntilExpired() async throws {
            while !isExpired { try await clock.sleep(until: deadline, tolerance: nil) }
            try Task.checkCancellation()
        }
    }
    // A superseded connection can still reference the request after its last valid hold ends.
    private var pending: [HostRun.ID: (request: Pending, activity: RunActivity)] = [:] {
        didSet {
            if oldValue.isEmpty != pending.isEmpty { host?.audit.idleActivity.busy(at: .now) }
        }
    }
    var hasPendingSubmissions: Bool { !pending.isEmpty }

    func refreshWaiterPublication() throws(HostSettingsError) -> Bool {
        var failures: [String] = []
        var changed = false
        for entry in pending.values {
            guard let local = entry.request.local, let waiter = local.waiter else { continue }
            do {
                let publication = publication(for: local.workload)
                if entry.request.dispatching { changed = try waiter.setPublication(publication) || changed }
                else { changed = try waiter.returnToQueue(publication) || changed }
            }
            catch { failures.append("\(local.workload.commandName) (\(waiter.identifier)): \(error.localizedDescription)") }
        }
        if !failures.isEmpty {
            throw Self.publicationFailure(failures)
        }
        return changed
    }

    private func publication(for workload: RunnerWorkload) -> HostExecutionPool.WaitingJob.Publication {
        installation.isPaused(for: workload) ? .retained : .published
    }

    private static func publicationFailure(_ failures: [String]) -> HostSettingsError {
        HostSettingsError("The pause settings were saved, but \(failures.count) queued jobs could not change visibility. Resolve these file errors and apply the pause setting again: " + failures.joined(separator: "; "))
    }

    private func publicationFailed(_ error: any Error, waiter: HostExecutionPool.WaitingJob, workload: RunnerWorkload) {
        host?.pausePublicationFailed(Self.publicationFailure(["\(workload.commandName) (\(waiter.identifier)): \(error.localizedDescription)"]))
    }
    private(set) var updateActivityRevision: UInt64 = 0
    private(set) var activeOperations = 0 {
        didSet { updateActivityRevision &+= 1 }
    }
    private(set) var activeCleanup = 0 {
        didSet { updateActivityRevision &+= 1 }
    }
    var activeForwardings = 0
    private var nextRunnerIndex = 0
    private var nextGitHubRunnerIndex = 0

    func githubRunnerOrder(peers: [PairedMac], coordinator: UUID) -> [UUID] {
        let runners = [coordinator] + peers.map(\.id)
        let start = nextGitHubRunnerIndex % runners.count
        nextGitHubRunnerIndex = (start + 1) % runners.count
        return Array(runners[start...] + runners[..<start])
    }

    func archiveOrder(peers: [PairedMac], coordinator: UUID) -> [PairedMac?] {
        let rotation = runnerOrder(for: nil, peers: peers)
        let ranking = RunnerRanking(rotation.map { $0?.id ?? coordinator }, estimates: history.durations.estimates(),
                                    jobsPerMac: host?.jobsPerMac ?? [:])
        return ranking.orderedIndices.map { rotation[$0] }
    }

    /// nil represents this Mac. Retries keep their turn while a submission waits for capacity.
    fileprivate func runnerOrder(for request: Pending?, peers: [PairedMac]) -> [PairedMac?] {
        guard !peers.isEmpty else { return [nil] }
        let runners: [PairedMac?] = [nil] + peers
        let start = (request?.firstRunnerIndex ?? nextRunnerIndex) % runners.count
        if request?.firstRunnerIndex == nil {
            request?.firstRunnerIndex = start
            nextRunnerIndex = (start + 1) % runners.count
        }
        return Array(runners[start...] + runners[..<start])
    }
    private let operationStorage: RemoteOperationStorage

    init(installation: HostInstallation, tool: URL, runnerName: String, keepaliveTimeout: Duration = RemoteOperation.keepaliveTimeout,
         beginActivity: @escaping RunActivity.Begin = RunActivity.begin) {
        self.installation = installation
        timeline = GitHubJobTimeline(logsDirectory: installation.logsDirectory.deletingLastPathComponent())
        self.tool = tool
        self.runnerName = runnerName
        self.keepaliveTimeout = keepaliveTimeout
        self.beginActivity = beginActivity
        self.operationStorage = RemoteOperationStorage(records: installation.hostRoot.appending(path: "RemoteOperationCleanup"))
    }

    fileprivate func enqueue(_ submission: RemoteOperation.Submission, eligibility: Eligibility, for request: Pending,
                             in pool: HostExecutionPool, workload: RunnerWorkload) async throws -> HostExecutionPool.WaitingJob? {
        try request.checkWaiting()
        let waiter: HostExecutionPool.WaitingJob
        var changed: Bool
        if let local = request.local, local.directory == pool.directory, local.workload == workload, let existing = local.waiter {
            waiter = existing
            changed = false
        } else {
            clearLocalCandidate(request, reason: "poolChanged")
            waiter = try await pool.enqueue(requestedAt: submission.requestedAt, id: submission.waiterID ?? request.waiterID,
                                            work: .paired(workload, intake: installation.intake), publication: publication(for: workload))
            do { try request.checkWaiting() }
            catch {
                withdraw(waiter)
                throw error
            }
            timeline.record(.init(event: .admissionQueued, workload: workload.rawValue, requestedAt: submission.requestedAt,
                                  prioritySource: "client", submissionID: submission.id, queueTime: submission.requestedAt))
            changed = true
        }
        request.local = .init(directory: pool.directory, workload: workload, state: .queued(waiter, requestedAt: submission.requestedAt),
                              eligibility: eligibility, recheckAt: clock.now + PairedMacs.statusInterval)
        do { changed = try waiter.returnToQueue(publication(for: workload)) || changed }
        catch {
            publicationFailed(error, waiter: waiter, workload: workload)
            return nil
        }
        if changed { host?.admissionQueueDidChange() }
        return waiter
    }

    fileprivate func waitForStorage(_ request: Pending, eligibility: Eligibility, in pool: HostExecutionPool, workload: RunnerWorkload) {
        clearLocalCandidate(request, reason: "preparingStorage")
        request.local = .init(directory: pool.directory, workload: workload, state: .preparingStorage,
                              eligibility: eligibility, recheckAt: clock.now + PairedMacs.statusInterval)
    }

    /// A device can disconnect without a settings change. Recheck on the next status interval.
    fileprivate func checkedCandidate(_ request: Pending?, matching eligibility: Eligibility) -> Pending.LocalCandidate? {
        guard let local = request?.local, local.eligibility == eligibility, clock.now < local.recheckAt else { return nil }
        return local
    }

    fileprivate func reserve(_ operation: RemoteOperation, eligibility: Eligibility, pending request: Pending?,
                             in pool: HostExecutionPool, workload: RunnerWorkload) async throws -> HostExecutionPool.Reservation? {
        guard let request, let submission = operation.submission else {
            guard !installation.isPaused(for: workload) else { return nil }
            return try await pool.reserveAvailableSlot()
        }
        // Preserve the waiter's place across a pause without taking a slot.
        guard let waiter = try await enqueue(submission, eligibility: eligibility, for: request, in: pool, workload: workload) else { return nil }
        guard !installation.isPaused(for: workload) else { return nil }
        let reserved = try await pool.reserve(waiter, preservingWaiter: true)
        try request.checkWaiting()
        if installation.isPaused(for: workload) {
            do { try waiter.returnToQueue(.retained) }
            catch { publicationFailed(error, waiter: waiter, workload: workload) }
            if let reserved { try await reserved.withDescriptor { _ in } }
            host?.admissionQueueDidChange()
            return nil
        }
        if let reserved {
            host?.admissionQueueDidChange()
            timeline.record(.init(event: .slotAcquired, workload: workload.rawValue, requestedAt: submission.requestedAt,
                                  prioritySource: "client", submissionID: submission.id, queueTime: submission.requestedAt))
            return reserved
        }
        return nil
    }

    private func pendingSubmission(_ key: HostRun.ID) -> (request: Pending, activity: RunActivity) {
        if let entry = pending[key] { return entry }
        let entry = (Pending(key: key), RunActivity(beginActivity))
        pending[key] = entry
        return entry
    }

    fileprivate func resumeDispatch(_ operation: RemoteOperation, from client: UUID) throws -> (Pending?, RunActivity) {
        let key = operation.submission.map { HostRun.ID(client: client, submission: $0.id) }
        if let token = operation.submissionHold {
            guard let key, pending[key]?.request.hold?.token == token else { throw SubmissionHoldEnded() }
        }
        guard let key else { return (nil, RunActivity(beginActivity)) }
        let entry = pendingSubmission(key)
        entry.request.expires?.cancel()
        return entry
    }

    private func withdraw(_ waiter: HostExecutionPool.WaitingJob) {
        do { try waiter.withdraw() }
        catch { Self.logger.error("Could not remove a paired Mac waiter: \(error.localizedDescription, privacy: .private)") }
    }

    fileprivate func clearLocalCandidate(_ request: Pending?, reason: String? = nil) {
        guard let request, let local = request.local else { return }
        request.local = nil
        guard case .queued(let waiter, let requestedAt) = local.state else { return }
        withdraw(waiter)
        host?.admissionQueueDidChange()
        if let reason {
            timeline.record(.init(event: .admissionEnded, workload: local.workload.rawValue, requestedAt: requestedAt,
                                  prioritySource: "client", submissionID: request.key.submission,
                                  outcome: .cancelled, reason: reason))
        }
    }

    fileprivate func endDispatch(_ request: Pending?, expectsRetry: Bool = false, reason: String? = nil) {
        guard let request, pending[request.key]?.request === request else { return }
        request.expires?.cancel()
        if expectsRetry, case .held = request.contact {
            if let local = request.local, let waiter = local.waiter {
                do {
                    if try waiter.returnToQueue(publication(for: local.workload)) {
                        Task { @MainActor [weak host] in host?.admissionQueueDidChange() }
                    }
                }
                catch {
                    publicationFailed(error, waiter: waiter, workload: local.workload)
                    Self.logger.error("Could not return a paired Mac waiter to its queue: \(error.localizedDescription, privacy: .private)")
                }
            }
            return
        }
        if expectsRetry, case .unmonitored = request.contact {
            // A client that did not establish a hold only has the busy response and the next retry.
            let deadline = clock.now + .seconds(5)
            request.expires = Task {
                do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return }
                endDispatch(request, reason: "retryExpired")
            }
        } else {
            // A separate connection may still be sending acceptance. Let that attempt finish first.
            if reason != nil, !request.dispatching { history.interrupt(request.key, queuedOnly: true, reason: reason ?? "connectionLost") }
            if let reason, request.local?.waiter == nil, !request.peers.isEmpty {
                let accepted = reason == "dispatchedElsewhere"
                timeline.record(.init(event: .admissionEnded, workload: "all", prioritySource: "client",
                                      submissionID: request.key.submission,
                                      outcome: accepted ? .finished : .cancelled,
                                      reason: accepted ? "runnerAccepted" : reason))
            }
            clearLocalCandidate(request, reason: reason)
            releasePeers(request)
            // Keep a disconnecting request visible until its last dispatch unwinds. A new
            // monitor can then take over the hold without starting an overlapping dispatch.
            switch request.contact {
            case .held: break
            case .ended where request.dispatching: break
            case .ended, .unmonitored: pending[request.key] = nil
            }
        }
    }

    fileprivate struct HostStopping: Error {}

    fileprivate func sendAcceptance(_ answer: HostLinkReply, for request: Pending?, localWorkload: RunnerWorkload? = nil,
                                    onAccept: @MainActor @Sendable () -> Void = {},
                                    reply: @Sendable (HostLinkReply) async throws -> Void) async throws {
        try request?.checkWaiting()
        // Storage preparation or a worker's offer may have suspended across beginShutdown().
        guard host?.hostState != .stopping else { throw HostStopping() }
        guard try host?.isUpdatingHost() != true else { throw HostAvailability.busy }
        if let localWorkload, installation.isPaused(for: localWorkload) { throw HostAvailability.busy }
        onAccept()
        try await reply(answer)
        if localWorkload != nil { clearLocalCandidate(request) }
        endDispatch(request, reason: "dispatchedElsewhere")
    }

    fileprivate func releaseSubmission(_ request: Pending?, on mac: UUID) {
        request?.peers.removeValue(forKey: mac)?.close()
    }

    private func releasePeers(_ request: Pending) {
        for hold in request.peers.values { hold.close() }
        request.peers.removeAll()
    }

    fileprivate func forgetRemovedPeers(_ request: Pending?, keeping macs: [PairedMac]) {
        guard let request else { return }
        let current = Set(macs.map(\.id))
        for id in request.peers.keys where !current.contains(id) { releaseSubmission(request, on: id) }
    }

    fileprivate func prepareRunner(_ mac: PairedMac, at endpoint: NWEndpoint, managedBy macs: PairedMacs,
                                   for command: RemoteOperation.Command, pending request: Pending?) async throws -> UUID? {
        // The first settings exchange can lose its connection before the worker knows about the submission.
        if let request, request.peers[mac.id] == nil {
            request.peers[mac.id] = RemoteOperationClient.SubmissionHold(relayKeepalives: request.hold != nil)
        }
        do { _ = try await macs.synchronizedSettings(of: mac, at: endpoint, for: command) }
        catch HostAvailability.busy {
            request?.peers[mac.id]?.didReachDispatch()
            throw HostAvailability.busy
        }
        guard let request else { return nil }
        try request.checkWaiting()
        guard let hold = request.peers[mac.id] else { throw SubmissionHoldEnded() }
        return try await hold.connect(request.key.submission, to: mac, at: endpoint, retryTimeout: keepaliveTimeout)
    }

    fileprivate func canRetryDispatch(_ request: Pending?, on mac: UUID) -> Bool {
        request?.peers[mac]?.canRetryDispatch(for: keepaliveTimeout) == true
    }

    func holdSubmission(_ submission: UUID, from sender: UUID, token: UUID,
                        next: @escaping @Sendable () async throws -> HostLinkRequest,
                        reply: @escaping @Sendable (HostLinkReply) async throws -> Void) async throws {
        let request = pendingSubmission(HostRun.ID(client: sender, submission: submission)).request
        let hold = Hold(token: token, timeout: keepaliveTimeout, clock: clock)
        request.expires?.cancel()
        request.contact = .held(hold)
        let timeout = keepaliveTimeout
        do {
            try await HostLink.within(HostLink.requestTimeout) { try await reply(.completed) }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    while true {
                        guard case .operation(.keepalive) = try await next() else { throw HostLinkError.unexpectedReply }
                        try await request.renew(hold, timeout: timeout)
                    }
                }
                group.addTask {
                    try await hold.waitUntilExpired()
                    await self.endHold(hold, for: request, reason: "keepaliveExpired")
                    try? await HostLink.within(.seconds(1)) {
                        try await reply(.refused(SubmissionHoldEnded().localizedDescription))
                    }
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch HostLinkError.timedOut {
            endHold(hold, for: request, reason: "keepaliveExpired")
            try? await HostLink.within(.seconds(1)) { try await reply(.refused(SubmissionHoldEnded().localizedDescription)) }
        } catch {
            endHold(hold, for: request, reason: Self.stopReason(for: error))
            throw error
        }
    }

    private func endHold(_ hold: Hold, for request: Pending, reason: String) {
        guard request.hold === hold else { return }
        request.contact = .ended
        endDispatch(request, reason: reason)
    }

    /// The paired Mac's connection ended while it sent the checkout.
    private struct ClientLeft: Error {
        let reason: any Error
    }

    private enum Step: Sendable {
        /// The paired Mac has every event, or it left.
        case acknowledged(Result<Void, any Error>)
        case ran(Result<Void, any Error>)
        case cleaned([String])
    }

    private func recordStop(_ operation: RemoteOperation, workload: RunnerWorkload, output: URL, reason: String) {
        timeline.record(.init(event: .clientOperationStopped, workload: workload.rawValue,
                              jobID: UUID(uuidString: output.lastPathComponent), submissionID: operation.submission?.id,
                              outcome: .cancelled, reason: reason))
    }

    private func cleanInBackground(
        _ folders: RemoteOperationStorage.Allocation, activity: RunActivity, workflowMayHaveStarted: Bool = false
    ) -> AsyncStream<[String]> {
        let (finished, result) = AsyncStream<[String]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // The operation can release its reservation even if the deletion is still in progress.
        activeCleanup += 1
        Task { [operationStorage] in
            defer {
                activeCleanup -= 1
                withExtendedLifetime(activity) {}
            }
            let warnings = await operationStorage.finish(folders, workflowMayHaveStarted: workflowMayHaveStarted)
            for warning in warnings { print(warning) }
            result.yield(warnings)
            result.finish()
        }
        return finished
    }

    private func stopProcesses(_ processes: OperationProcesses, output: URL) async {
        let failures = await processes.stopRemaining()
        if failures > 0 {
            Self.logger.error("Could not stop \(failures) tracked client job processes for \(output.lastPathComponent, privacy: .public).")
        }
    }

    /// Receives a checkout, runs the operation in it, and sends its output, exit status, log, and result bundle. A
    /// failure on this Mac is sent as a refusal.
    ///
    /// Throws when the connection ends before the operation does, which stops the operation.
    ///
    /// - Parameters:
    ///   - next: Waits for the paired Mac's next message.
    ///   - reply: Sends an event or a refusal to the paired Mac.
    func run(
        _ operation: RemoteOperation, for client: HostPairing.ID, workload: RunnerWorkload,
        jobStorage: HostInstallation.Storage?, slot: (descriptor: Int32, reservation: HostExecutionPool.Reservation)? = nil,
        labels: [String] = [], workflowXcode: String? = nil, cacheRepositoryID: Int? = nil,
        localValues: RepositoryValues? = nil, activity: RunActivity? = nil,
        valuesReceived: @MainActor () -> Void = {},
        next: @escaping @Sendable () async throws -> HostLinkRequest,
        reply: @escaping @Sendable (HostLinkReply) async throws -> Void
    ) async throws {
        guard try host?.isUpdatingHost() != true else { throw HostAvailability.busy }
        activeOperations += 1
        defer { activeOperations -= 1 }
        guard let cacheStorage = storage, let storage = jobStorage else {
            throw HostAvailability.unavailable("\(HostPane.macName) has not prepared its storage.")
        }
        let activity = activity ?? RunActivity(beginActivity)
        defer { withExtendedLifetime(activity) {} }
        // Clients choose what they call a repository, so each paired Mac's repositories get folders of their own.
        let key = SHA256.hash(data: Data("\(client.uuidString)/\(operation.repository)".utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        var hostEnvironment = installation.environment(for: storage, hostExecutable: Bundle.main.executableURL, cacheStorage: cacheStorage)
        let imageUUID = storage.directory == cacheStorage.directory ? nil : storage.volumeUUID
        let folders: RemoteOperationStorage.Allocation
        let checkout: URL
        let executable: URL
        let arguments: [String]
        let swiftBatchCount: Int?
        // Complete the checks that can refuse the operation before allocating its folders and accepting the checkout.
        do {
            try await Self.requireStorage(storage)
            let defaults = try host?.optionsForJobs()
            swiftBatchCount = defaults?.swiftBatchCount
            if let release = defaults?.swiftBuild {
                try operation.command.configureSwiftBuild(release, environment: &hostEnvironment, root: installation.hostRoot)
            }
            switch operation.command {
            case .workflow(let workflow):
                guard let slot, let script = Bundle.module.url(forResource: "run-workflow", withExtension: "py") else {
                    throw RemoteOperationFailure("This runner could not start the workflow.")
                }
                let name = try workflowRunnerName(pool: slot.reservation.workload, index: slot.reservation.index)
                if let developer = try workflowXcode ?? installation.developerDirectory()?.path {
                    hostEnvironment["DEVELOPER_DIR"] = developer
                }
                folders = try await operationStorage.prepare(in: storage, imageUUID: imageUUID, repository: key, workflow: true)
                checkout = folders.checkout.url.appending(path: operation.name)
                executable = URL(filePath: "/usr/bin/python3")
                arguments = [script.path, workflowEngine.path, checkout.path, folders.output.url.path, workflow.file,
                             workflow.event, workflow.repository, workflow.sha, workflow.ref, workflow.base,
                             workflow.output.rawValue, runnerName, name] + labels
                if let context = workflow.repositoryContext {
                    hostEnvironment["XCODE_RUNNER_WORKFLOW_REPOSITORY"] = String(decoding: try JSONEncoder().encode(context), as: UTF8.self)
                }
                hostEnvironment["XCODE_RUNNER_REMOTE_OPERATION_FD"] = String(folders.lease.fileDescriptor)
                hostEnvironment["XCODE_RUNNER_WORKFLOW_SLOT_FD"] = String(slot.descriptor)
            case .xcode(let build):
                folders = try await operationStorage.prepare(in: storage, imageUUID: imageUUID, repository: key, workflow: false)
                checkout = folders.checkout.url.appending(path: operation.name)
                executable = tool
                hostEnvironment["XCODE_RUNNER_CLIENT_CHECKOUT"] = checkout.path(percentEncoded: false)
                // Git working copies may borrow objects by absolute path. A storage move needs a new workspace.
                let identity = [key, operation.directory, build.projectArgument].joined(separator: "\0")
                let packageKey = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
                hostEnvironment["XCODE_RUNNER_PACKAGE_WORKSPACES"] = storage.remotePackagesDirectory
                    .appending(path: packageKey).path(percentEncoded: false)
                arguments = [build.action.rawValue, "--output-directory=\(folders.output.url.path(percentEncoded: false))"]
                    + (slot.map { ["--reserved-slot=\($0.descriptor)"] } ?? []) + build.arguments
            }
        } catch {
            throw HostAvailability.unavailable(error.localizedDescription)
        }
        let output = folders.output.url
        let descriptor = folders.lease.fileDescriptor
        hostEnvironment["XCODE_RUNNER_CLIENT_CACHE_NAMESPACE"] = cacheRepositoryID.map(String.init) ?? "remote-" + key
        hostEnvironment = HostExecutionContext.operation(lease: folders.record.appending(path: "lease")).adding(to: hostEnvironment)
        let environment = hostEnvironment
        let runner = runnerName
        let coordinator = host?.management.coordinator
        let localSigning = coordinator == nil ? await host?.registerDevelopmentTests(operation, from: client, on: nil) : nil
        defer { if let localSigning { host?.developmentTests[localSigning.id] = nil } }
        let signingOffer = coordinator == nil ? localSigning : (coordinator?.id == client ? operation.developmentSigning : nil)
        let signingHost = host
        let contact = ClientContact(timeout: keepaliveTimeout, clock: clock)
        let receive: @Sendable () async throws -> HostLinkRequest = {
            return try await contact.receive(next, reply: reply)
        }
        do {
            try await reply(.operation(.accepted(
                checkoutDirectory: checkout.path(percentEncoded: false), outputDirectory: output.path(percentEncoded: false),
                runner: runner
            )))
        } catch {
            recordStop(operation, workload: workload, output: output, reason: Self.stopReason(for: error))
            _ = cleanInBackground(folders, activity: activity)
            throw error
        }
        let archive = folders.checkout.url.appending(path: "files.tar")
        let values: RepositoryValues?
        do {
            if operation.repositoryEnvironment != nil, localValues == nil {
                guard case .operation(.repositoryValues(let supplied)) = try await receive() else {
                    throw HostLinkError.unexpectedReply
                }
                values = supplied
                try await reply(.completed)
            } else {
                values = localValues
                if localValues != nil { valuesReceived() }
            }
            try await Self.receiveCheckout(into: checkout, archive: archive, storage: storage, next: receive)
        } catch let left as ClientLeft {
            recordStop(operation, workload: workload, output: output, reason: Self.stopReason(for: left.reason))
            _ = cleanInBackground(folders, activity: activity)
            throw left.reason
        } catch {
            let leftovers = await operationStorage.finish(folders)
            try await reply(.refused(([error.localizedDescription] + leftovers).joined(separator: " ")))
            return
        }
        let processes = OperationProcesses()
        let monitor = Task { await processes.observe() }
        defer { monitor.cancel() }
        try await withThrowingTaskGroup(of: Step.self) { group in
            defer { group.cancelAll() }
            // Only the final acknowledgement or loss of contact ends this reader.
            group.addTask {
                do {
                    guard case .operation(.received) = try await receive() else { throw HostLinkError.unexpectedReply }
                    return .acknowledged(.success(()))
                } catch {
                    return .acknowledged(.failure(error))
                }
            }
            group.addTask {
                do {
                    try await slot?.reservation.waitUntilReady()
                    try await Self.requireStorage(storage)
                    try await Self.unpackCheckout(at: checkout, archive: archive, lease: descriptor)
                    if folders.isWorkflow {
                        try await self.operationStorage.recordWorkflowStart(folders)
                    }
                    try Task.checkCancellation()
                    var jobEnvironment = environment
                    // The workflow engine starts with a filtered environment. Direct builds inherit the host's settings.
                    if let swiftBatchCount, folders.isWorkflow || ProcessInfo.processInfo.environment["XCODE_XCCONFIG_FILE"] == nil {
                        let config = folders.record.appending(component: "SwiftBatching.xcconfig")
                        try GitHubBuildCache.swiftBatchSetting(swiftBatchCount).write(to: config, atomically: true, encoding: .utf8)
                        let variable = folders.isWorkflow ? "XCODE_RUNNER_SWIFT_BATCH_CONFIG" : "XCODE_XCCONFIG_FILE"
                        jobEnvironment[variable] = config.path(percentEncoded: false)
                    }
                    let service: CompilerService?
                    if let id = cacheRepositoryID,
                       let session = await self.sharedCompilerCache?.open(repository: id, isPublic: nil, job: nil) {
                        service = await CompilerJobSession(client: session).serve(repository: id, storage: cacheStorage)
                    } else {
                        service = nil
                    }
                    defer { withExtendedLifetime(service) {} }
                    jobEnvironment[CompilerService.variable] = service?.socket.path
                    let signing = try signingOffer.map { _ in try NativeSigningSocket() }
                    jobEnvironment[DevelopmentSigningStatus.variable] = try signingOffer?.identity.connection(to: signing?.path)
                    async let _: Void = signing?.serveDevelopment({ signingOffer.map { .paired($0.id) } },
                                                                 on: signingHost, coordinator: coordinator, runner: runner) ?? ()
                    try await Self.requireStorage(storage)
                    try Task.checkCancellation()
                    try await Self.execute(
                        operation, in: checkout, output: output, tool: executable, arguments: arguments, environment: jobEnvironment,
                        values: values, slot: slot?.descriptor, lease: descriptor, runner: runner, processes: processes, reply: reply
                    )
                    return .ran(.success(()))
                } catch {
                    return .ran(.failure(error))
                }
            }
            let command: Result<Void, any Error>
            switch try await group.next() {
            case .acknowledged(let acknowledgement):
                let error = Self.failureBeforeFinishing(acknowledgement)
                recordStop(operation, workload: workload, output: output, reason: Self.stopReason(for: error))
                await processes.snapshot()
                group.cancelAll()
                // The command ends before its files are removed.
                _ = try await group.next()
                monitor.cancel()
                await stopProcesses(processes, output: output)
                _ = cleanInBackground(folders, activity: activity, workflowMayHaveStarted: await processes.started)
                throw error
            case .ran(let result):
                command = result
            default:
                throw HostLinkError.unexpectedReply
            }

            let workflowMayHaveStarted = await processes.started
            if case .failure(let error) = command {
                monitor.cancel()
                await stopProcesses(processes, output: output)
                if let left = error as? ClientLeft {
                    let reason = contact.expired ? "keepaliveExpired" : Self.stopReason(for: left.reason)
                    recordStop(operation, workload: workload, output: output, reason: reason)
                    _ = cleanInBackground(folders, activity: activity, workflowMayHaveStarted: workflowMayHaveStarted)
                    throw left.reason
                }
            }
            let cleanup = cleanInBackground(folders, activity: activity, workflowMayHaveStarted: workflowMayHaveStarted)
            group.addTask { .cleaned(await cleanup.first(where: { _ in true }) ?? []) }
            do {
                let warnings: [String]
                switch try await group.next() {
                case .acknowledged(let acknowledgement):
                    throw Self.failureBeforeFinishing(acknowledgement)
                case .cleaned(let messages):
                    warnings = messages
                default:
                    throw HostLinkError.unexpectedReply
                }
                switch command {
                case .success:
                    let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
                    try await reply(.operation(.finished(cleanupWarning: warning)))
                    guard case .acknowledged(let acknowledgement) = try await group.next() else {
                        throw HostLinkError.unexpectedReply
                    }
                    try acknowledgement.get()
                case .failure(let error):
                    try await reply(.refused(([error.localizedDescription] + warnings).joined(separator: " ")))
                }
            } catch {
                recordStop(operation, workload: workload, output: output, reason: Self.stopReason(for: error))
                monitor.cancel()
                await stopProcesses(processes, output: output)
                throw error
            }
        }
    }

    private nonisolated static func failureBeforeFinishing(_ result: Result<Void, any Error>) -> any Error {
        switch result {
        case .success: HostLinkError.unexpectedReply
        case .failure(let error): error
        }
    }

    fileprivate nonisolated static func stopReason(for error: any Error) -> String {
        switch error {
        case HostLinkError.timedOut: "keepaliveExpired"
        case HostLinkError.unexpectedReply: "unexpectedMessage"
        case is CancellationError: "connectionCancelled"
        default: "connectionLost"
        }
    }

    func withArchiveWorkspace<Value>(_ operation: (URL, Int32) async throws -> Value) async throws -> Value {
        guard try host?.isUpdatingHost() != true else { throw HostAvailability.busy }
        activeOperations += 1
        defer { activeOperations -= 1 }
        guard let storage else { throw HostSettingsError("No build storage available.") }
        try await Self.requireStorage(storage)
        let allocation = try await operationStorage.prepare(in: storage, repository: "Distribution", workflow: false)
        let value: Value
        do {
            value = try await operation(allocation.checkout.url, allocation.lease.fileDescriptor)
        } catch {
            let warnings = await operationStorage.finish(allocation)
            guard !warnings.isEmpty else { throw error }
            throw ArchiveFailure(error, warnings: warnings)
        }
        let warnings = await operationStorage.finish(allocation)
        if Task.isCancelled && !warnings.isEmpty {
            throw ArchiveFailure(CancellationError(), warnings: warnings)
        }
        for message in warnings { Logger().error("Archive cleanup deferred: \(message, privacy: .private)") }
        return value
    }

    @concurrent nonisolated func prepareForMigration(_ storage: HostInstallation.Storage) async throws {
        guard try storage.hasJobImage() else { return }
        let image = XcodeJobImage(storage: storage, installation: installation)
        // The original image stays on the source disk. Clean both checkouts and
        // results before copying so completing a receipt cannot strand the originals.
        var pending = false
        do {
            if try await operationStorage.hasImageReceipts(),
               let jobs = try await image.prepare(createIfNeeded: false), let uuid = jobs.volumeUUID {
                await operationStorage.recover(in: jobs, imageUUID: uuid)
                pending = try await operationStorage.hasImageReceipts(for: uuid)
            }
        } catch {
            let original = error
            do { try await image.eject() }
            catch { throw HostSettingsError("\(original.localizedDescription) Could not eject the macOS job disk: \(error.localizedDescription)") }
            throw original
        }
        try await image.eject()
        if pending {
            throw HostSettingsError("A macOS job still needs cleanup. Close tools using its files and restart the Mac before moving storage.")
        }
    }

    func pendingCleanupForUpdate(allowDeferred: Bool) async throws -> Int {
        try await operationStorage.pendingCleanupForUpdate(allowDeferred: allowDeferred)
    }

    func recoverLeftovers(macOSStorage: HostInstallation.Storage? = nil) async {
        guard let storage else { return }
        do { try await Self.requireStorage(storage) }
        catch { return }
        await operationStorage.recover(in: storage)
        if let macOSStorage, let uuid = macOSStorage.volumeUUID {
            do { try await Self.requireStorage(macOSStorage) }
            catch { return }
            await operationStorage.recover(in: macOSStorage, imageUUID: uuid)
        }
    }

    @concurrent nonisolated static func requireStorage(_ storage: HostInstallation.Storage) async throws {
        guard try storage.jobDirectoriesAvailable() else {
            throw RemoteOperationFailure(
                "\(HostPane.macName)'s storage is not available at \(storage.directory.path(percentEncoded: false))."
            )
        }
    }

    /// Saves the archive that the paired Mac sends until `filesEnd`.
    ///
    /// Throws `ClientLeft` when the connection ends first, and otherwise why this Mac could not keep the files.
    @concurrent private nonisolated static func receiveCheckout(
        into checkout: URL, archive: URL, storage: HostInstallation.Storage, next: @Sendable () async throws -> HostLinkRequest
    ) async throws {
        var saving: Result<FileHandle, any Error>
        do {
            try await requireStorage(storage)
            try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: archive.path(percentEncoded: false), contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: archive])
            }
            saving = .success(try FileHandle(forWritingTo: archive))
        } catch {
            saving = .failure(error)
        }
        receiving: while true {
            let message: HostLinkRequest
            do { message = try await next() } catch { throw ClientLeft(reason: error) }
            switch message {
            case .operation(.files(let data)):
                // The paired Mac sends the whole archive before it reads a reply, so the rest is received after a
                // failure too.
                if case .success(let handle) = saving {
                    do { try handle.write(contentsOf: data) } catch { saving = .failure(error) }
                }
            case .operation(.filesEnd): break receiving
            default: throw ClientLeft(reason: HostLinkError.unexpectedReply)
            }
        }
        do {
            try saving.get().close()
        } catch {
            throw RemoteOperationFailure("\(HostPane.macName) could not save the checkout: \(error.localizedDescription)")
        }
    }

    @concurrent private nonisolated static func unpackCheckout(at checkout: URL, archive: URL, lease: Int32) async throws {
        var options = PlatformOptions()
        options.inheritHostDescriptors(lease)
        let unpacking = try await Subprocess.run(
            .path("/usr/bin/tar"),
            arguments: ["-xf", archive.path(percentEncoded: false), "-C", checkout.path(percentEncoded: false)],
            platformOptions: options, output: .discarded, error: .string(limit: 4096)
        )
        guard unpacking.terminationStatus.isSuccess else {
            throw RemoteOperationFailure("\(HostPane.macName) could not unpack the checkout: \(unpacking.standardError)")
        }
        do {
            try FileManager.default.removeItem(at: archive)
        } catch {
            throw RemoteOperationFailure("\(HostPane.macName) could not unpack the checkout: \(error.localizedDescription)")
        }
    }

    private func workflowRunnerName(pool: RunnerWorkload, index: Int) throws -> String {
        struct Registration: Decodable {
            let agentName: String?
        }

        // Managed GitHub names use a different format. Older local registrations can have custom names.
        let runners = try installation.runnerDirectories().directories
        let names = Set(runners.flatMap { runner in
            [runner.name, (try? runner.registration(as: Registration.self))?.agentName,
             (try? runner.jobRegistration())?.name].compactMap { $0?.lowercased() }
        })
        let base = "client-\(pool.rawValue)-slot-\(index)"
        var name = base
        var suffix = 1
        while names.contains(name) {
            name = "\(base)-\(suffix)"
            suffix += 1
        }
        return name
    }

    private var workflowEngine: URL { installation.hostRoot.appending(path: "WorkflowEngine/\(HostInstallation.workflowEngineVersion)/xrk-act") }

    fileprivate func workflowLabels() throws -> [String] {
        guard FileManager.default.isExecutableFile(atPath: workflowEngine.path) else {
            throw HostAvailability.unavailable("Install the workflow engine on this Mac with Scripts/install-workflow-engine.sh.")
        }
        return try installation.runnerLabels().filter { $0.lowercased() != PublicRunnerStatus.label }
    }

    fileprivate func route(for workflow: WorkflowInvocation, labels runnerLabels: [String],
                           jobXcode: String?) async throws -> (labels: [String], workload: RunnerWorkload) {
        var labels = runnerLabels + RunnerWorkload.allCases.map(\.rawValue) + ["macOS", "macos-latest", "self-hosted", "xcode-runnerkit"]
        #if arch(arm64)
        labels.append("arm64")
        #else
        labels.append("x64")
        #endif
        let environment: Subprocess.Environment = try (jobXcode ?? installation.developerDirectory()?.path).map {
            .inherit.updating(["DEVELOPER_DIR": $0])
        } ?? .inherit
        labels = labels.filter { !RunnerEnvironment.isVersionLabel($0.lowercased()) }
        labels += try await RunnerEnvironment.detect(installation, jobXcode: jobXcode).labels
        guard let script = Bundle.module.url(forResource: "run-workflow", withExtension: "py") else {
            throw RemoteOperationFailure("The workflow helper is missing.")
        }
        let encoded = try JSONEncoder().encode(workflow)
        let minimum = workflow.minimumWorkload
        let groups = RunnerWorkload.allCases
        for kind in groups.reversed() {
            guard let index = groups.firstIndex(of: kind), groups[index...].contains(minimum) else { continue }
            let allowed = labels.filter { label in
                if RunnerEnvironment.isSimulatorLabel(label.lowercased()) { return kind == .simulator }
                if label.lowercased() == "xcode-runnerkit" { return kind == .simulator }
                guard let role = RunnerWorkload(rawValue: label.lowercased()) else { return true }
                return groups[index...].contains(role)
            }
            let plan = try await Subprocess.run(.path("/usr/bin/python3"),
                arguments: .init([script.path, "plan", workflowEngine.path] + allowed),
                environment: environment, input: .string(String(decoding: encoded, as: UTF8.self)),
                output: .string(limit: 1 << 20), error: .string(limit: 4096))
            if plan.terminationStatus.isSuccess { return (allowed, kind) }
            let message = (plan.standardOutput + plan.standardError).trimmingCharacters(in: .whitespacesAndNewlines)
            if kind == .simulator || !message.contains("no native runner for label") { throw HostAvailability.unavailable(message) }
        }
        throw HostAvailability.unavailable("No eligible workflow runner.")
    }

    /// Optional metadata for the coordinator. A missing or malformed summary must not suppress the exit event.
    private nonisolated static func workflowSummary(in output: URL) throws -> WorkflowSummary? {
        let jobs = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        guard jobs.count == 1, let job = jobs.first else { return nil }
        try RemoteOperation.requireResultType(.typeDirectory, at: job)
        let summary = job.appending(component: "summary.json")
        try RemoteOperation.requireResultType(.typeRegular, at: summary)
        return try JSONDecoder().decode(WorkflowSummary.self, from: Data(contentsOf: summary))
    }

    @concurrent private nonisolated static func execute(
        _ operation: RemoteOperation, in checkout: URL, output: URL, tool: URL, arguments: [String], environment: [String: String],
        values: RepositoryValues?, slot: Int32?,
        lease: Int32, runner: String, processes: OperationProcesses, reply: @escaping @Sendable (HostLinkReply) async throws -> Void
    ) async throws {
        var options = PlatformOptions()
        // Asked to end, the tool stops its build, returns its Simulator, and frees its place in the job limit.
        options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(30))]
        // The runner's folders come first, so that they are options even when the operation passes arguments to
        // xcodebuild after "--".
        let directory = operation.directory.isEmpty ? checkout : checkout.appending(path: operation.directory)
        // The archive has no folders without files, and the paired Mac's current directory can be one.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let command: ExecutionResult<CompilationCacheUsage?, SequenceOutput, CombinedErrorOutput>
        let send: @Sendable (RemoteOperationEvent) async throws -> Void = { event in
            do { try await reply(.operation(event)) }
            catch { throw ClientLeft(reason: error) }
        }
        do {
            var environment = environment
            if values != nil { environment["XCODE_RUNNER_REPOSITORY_INPUT"] = "1" }
            let input = try values.map { Array(try JSONEncoder().encode($0)) } ?? []
            options.inheritHostDescriptors(lease)
            let worker = Subprocess.Configuration(
                executable: .path(.init(tool.path(percentEncoded: false))), arguments: .init(arguments),
                environment: .inherit.updating(Dictionary(uniqueKeysWithValues: environment.map {
                    (Environment.Key(stringLiteral: $0.key), Optional($0.value))
                })),
                workingDirectory: .init(directory.path(percentEncoded: false)),
                platformOptions: options
            )
            command = try await worker.run(
                inheritingSlot: slot, input: .array(input), output: .sequence, error: .combinedWithOutput
            ) { execution in
                await processes.watch(execution.processIdentifier.value)
                try Task.checkCancellation()
                // Direct builds and JSON workflows have never printed the runner announcement.
                let silent = slot == nil || operation.workflow?.output == .json
                try await send(.output(silent ? Data() : Data("Running on \(runner)\n".utf8), startedOn: runner))
                var notes = CompilationCacheNotes()
                var mask = SecretMask(values.map { Array($0.secrets.values) } ?? [])
                for try await buffer in execution.standardOutput {
                    let data = buffer.withUnsafeBytes { Data($0) }
                    if operation.workflow == nil { notes.append(data) }
                    let safe = mask.consume(data)
                    if !safe.isEmpty { try await send(.output(safe)) }
                }
                let last = mask.consume(Data(), finishing: true)
                if !last.isEmpty { try await send(.output(last)) }
                return notes.finish()
            }
            try Task.checkCancellation()
        } catch let error as SubprocessError {
            // The error names the tool or the directory that is missing.
            throw RemoteOperationFailure("\(HostPane.macName) could not start the operation: \(error)")
        }
        let status: Int32 = switch command.terminationStatus {
        case .exited(let code): code
        case .signaled(let signal): 128 + signal
        }
        let summary = operation.workflow == nil ? nil : try? workflowSummary(in: output)
        try await send(.exited(status, workflowSkipped: summary.map { $0.status == "skipped" },
                               compilationCache: summary?.cacheTotal ?? command.closureResult))
        // The tool keeps each operation's log and result bundles in a folder that it names, beside its build products.
        var results: [String] = []
        for job in try FileManager.default.contentsOfDirectory(atPath: output.path(percentEncoded: false)) {
            let directory = output.appending(component: job, directoryHint: .notDirectory)
            try RemoteOperation.requireResultType(.typeDirectory, at: directory)
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) {
                let type: FileAttributeType
                if name == "xcodebuild.log" || (operation.workflow != nil && ["workflow.log", "summary.json"].contains(name)) { type = .typeRegular }
                else if name.hasSuffix(".xcresult") || (operation.workflow != nil && name == "artifacts") {
                    // These can embed process environments, attachments and other unredacted binary data.
                    if values?.secrets.isEmpty == false { continue }
                    type = .typeDirectory
                }
                else { continue }
                try RemoteOperation.requireResultType(type, at: directory.appending(component: name, directoryHint: .notDirectory))
                results.append("./" + job + "/" + name)
            }
        }
        guard !results.isEmpty else { return }
        let archive = try await Subprocess.run(
            .path("/usr/bin/tar"), arguments: .init(["-czf", "-", "--no-mac-metadata", "--no-xattrs", "-C", output.path(percentEncoded: false)] + results),
            platformOptions: options, input: .none, output: .sequence, error: .discarded
        ) { execution in
            for try await buffer in execution.standardOutput {
                try await send(.results(buffer.withUnsafeBytes { Data($0) }))
            }
        }
        guard archive.terminationStatus.isSuccess else {
            throw RemoteOperationFailure("\(HostPane.macName) could not send the log and result bundle.")
        }
    }

}

private final class ClientContact: Sendable {
    private let timeout: Duration
    private let timedOut = Mutex(false)

    private let clock: any HostDeadlineClock

    init(timeout: Duration, clock: any HostDeadlineClock) {
        self.timeout = timeout
        self.clock = clock
    }

    var expired: Bool { timedOut.withLock { $0 } }

    func receive(
        _ next: @escaping @Sendable () async throws -> HostLinkRequest,
        reply: @escaping @Sendable (HostLinkReply) async throws -> Void
    ) async throws -> HostLinkRequest {
        while true {
            let message = try await withThrowingTaskGroup(of: HostLinkRequest.self) { group in
                group.addTask { try await next() }
                group.addTask {
                    try await self.clock.sleep(for: self.timeout)
                    self.timedOut.withLock { $0 = true }
                    // Cancelling the pending receive closes the connection. Send the reason first if it is still usable.
                    try? await HostLink.within(.seconds(1)) {
                        try await reply(.refused("Lost contact with the paired Mac."))
                    }
                    throw HostLinkError.timedOut
                }
                let result = await group.nextResult()!
                group.cancelAll()
                if expired { throw HostLinkError.timedOut }
                return try result.get()
            }
            // The paired Mac's stdout can block while its keepalive task and TCP connection remain active.
            if case .operation(.keepalive) = message { continue }
            return message
        }
    }
}

/// Keep identities of observed descendants even after they leave the process group or are reparented.
private actor OperationProcesses {
    private struct ProcessIdentity: Equatable, Sendable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64

        static func read(_ pid: pid_t) -> (identity: Self, parent: pid_t)? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == geteuid(),
                  info.pbi_status != SZOMB else { return nil }
            return (Self(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec),
                    pid_t(info.pbi_ppid))
        }

        var isLive: Bool { Self.read(pid)?.identity == self }

        func stop() {
            var task = mach_port_name_t(MACH_PORT_NULL)
            guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else { return }
            defer { mach_port_deallocate(mach_task_self_, task) }

            var token = audit_token_t()
            let capacity = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.stride
            var count = mach_msg_type_number_t(capacity)
            let status = withUnsafeMutablePointer(to: &token) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                    task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
                }
            }
            // Recheck ownership after getting the task port. The kernel checks the token again when signaling.
            guard status == KERN_SUCCESS, count == capacity, isLive else { return }
            _ = proc_signal_with_audittoken(&token, SIGKILL)
        }

        func children() -> [Self] {
            let capacity = proc_listchildpids(pid, nil, 0)
            guard capacity > 0 else { return [] }
            // Allow room for children that were spawned between sizing and reading the list.
            var ids = [pid_t](repeating: 0, count: Int(capacity) + 16)
            let count = ids.withUnsafeMutableBytes { buffer in
                proc_listchildpids(pid, buffer.baseAddress, Int32(buffer.count))
            }
            guard count > 0, isLive else { return [] }
            return ids.prefix(Int(count)).compactMap { child in
                guard let process = Self.read(child), process.parent == pid else { return nil }
                return process.identity
            }
        }
    }

    private var tracked: [pid_t: ProcessIdentity] = [:]
    private(set) var started = false

    func watch(_ pid: pid_t) {
        started = true
        if let process = ProcessIdentity.read(pid) { tracked[pid] = process.identity }
        snapshot()
    }

    func observe() async {
        while !Task.isCancelled {
            snapshot()
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func snapshot() {
        tracked = tracked.filter { $0.value.isLive }
        var parents = Array(tracked.values)
        while let parent = parents.popLast() {
            for child in parent.children() where tracked[child.pid] != child {
                tracked[child.pid] = child
                parents.append(child)
            }
        }
    }

    func stopRemaining() async -> Int {
        snapshot()
        for process in tracked.values { process.stop() }
        // This cleanup also runs from cancelled tasks. Give the kernel time to close any inherited leases.
        let processes = Array(tracked.values)
        return await Task.detached {
            let deadline = ContinuousClock.now + .seconds(2)
            while processes.contains(where: \.isLive), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            return processes.filter(\.isLive).count
        }.value
    }
}

/// Records directory identities before checkout transfer. A kernel lease outlives this process if
/// a command survives it, so both normal cleanup and startup recovery wait until the folders are free.
private actor RemoteOperationStorage {
    struct Allocation: Sendable {
        let checkout: Folder
        let output: Folder
        let record: URL
        let lease: FileHandle
        let isWorkflow: Bool
    }

    struct Folder: Codable, Sendable {
        var storage: URL
        let components: [String]
        let baseIdentity: Identity
        let identity: Identity?
        let stagingName: String?
        let migrationToken: String?

        var url: URL { storage.appending(path: components.joined(separator: "/")) }
    }

    private struct Receipt: Codable {
        var folders: [Folder] = []
        var unfinishedWorkflowBoot: String?
        var migratedLocations: [URL]?
    }

    private static let operationAttribute = "com.xcodehomerunner.remote-operation"

    struct Identity: Codable, Equatable, Sendable {
        let inode: UInt64
        let createdSeconds: Int
        let createdNanoseconds: Int

        init(_ info: stat) {
            inode = info.st_ino
            createdSeconds = info.st_birthtimespec.tv_sec
            createdNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    private let records: URL
    private let files = FileManager.default

    init(records: URL) { self.records = records }

    // Keep the existing receipts for ordinary storage. An image keeps its volume
    // identity when copied, even if its path changes during migration.
    private func records(for imageUUID: String?) -> URL {
        imageUUID.map { records.appending(path: "Images").appending(component: $0) } ?? records
    }

    private func imageReceiptDirectories() throws -> [URL] {
        let images: [URL]
        do { images = try files.contentsOfDirectory(at: records.appending(path: "Images"), includingPropertiesForKeys: [.isDirectoryKey]) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        return try images.filter { image in
            guard UUID(uuidString: image.lastPathComponent) != nil else { return false }
            do { return try image.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
            catch CocoaError.fileReadNoSuchFile { return false }
        }
    }

    func pendingCleanupForUpdate(allowDeferred: Bool) throws -> Int {
        func entries(_ directory: URL) throws -> [URL] {
            do { return try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
            catch CocoaError.fileReadNoSuchFile { return [] }
        }
        var receipts = try entries(records).filter { UUID(uuidString: $0.lastPathComponent) != nil }
        for image in try imageReceiptDirectories() {
            receipts += try entries(image).filter { UUID(uuidString: $0.lastPathComponent) != nil }
        }
        if !allowDeferred {
            for record in receipts {
                let lease: FileHandle?
                do { lease = try lock(record) }
                catch let error as POSIXError where error.code == .ENOENT { continue }
                guard let lease else { continue }
                defer { withExtendedLifetime(lease) {} }
                // An unlocked receipt cannot finish itself; some workflow holds require a reboot.
                throw HostSettingsError("Remote operation cleanup remains at \(record.path). Retry cleanup, or restart this Mac if a workflow deferred cleanup, before updating the host.")
            }
        }
        return receipts.count
    }

    func hasImageReceipts(for uuid: String? = nil) throws -> Bool {
        guard let uuid else {
            return try imageReceiptDirectories().contains { try hasImageReceipts(for: $0.lastPathComponent) }
        }
        let directory = records(for: uuid)
        do {
            let entries = try files.contentsOfDirectory(atPath: directory.path)
            return entries.contains { UUID(uuidString: $0) != nil }
        } catch CocoaError.fileReadNoSuchFile { return false }
    }

    func prepare(in storage: HostInstallation.Storage, imageUUID: String? = nil, repository: String, workflow: Bool) async throws -> Allocation {
        let record = records(for: imageUUID).appending(path: UUID().uuidString)
        try files.createDirectory(at: record, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var receipt = Receipt()
        do {
            guard let lease = try lock(record, exclusive: false) else { throw POSIXError(.EBUSY) }
            defer { withExtendedLifetime(lease) {} }
            do {
                try save(receipt, in: record)
                // Reuse a free checkout path so the compiler can still use older cache entries.
                func recordFolder(_ folder: Folder) throws {
                    if let index = receipt.folders.firstIndex(where: { $0.components == folder.components }) {
                        receipt.folders[index] = folder
                    } else {
                        receipt.folders.append(folder)
                    }
                    try save(receipt, in: record)
                }
                var index = 0
                let checkout: Folder
                while true {
                    do {
                        checkout = try create(in: storage.directory, components: ["Work", "Remote", repository, String(index)],
                                              beforePublishing: recordFolder)
                        break
                    } catch POSIXError.EEXIST {
                        index += 1
                    }
                }
                let output = try create(in: storage.directory, components: ["Build", "Remote", UUID().uuidString],
                                        beforePublishing: recordFolder)
                return Allocation(checkout: checkout, output: output, record: record, lease: lease,
                                  isWorkflow: workflow)
            } catch {
                // Keep the lock while rolling back the directories this attempt made.
                let failures = await clean(receipt.folders, record: record)
                throw RemoteOperationFailure(([error.localizedDescription] + failures).joined(separator: " "))
            }
        } catch {
            if receipt.folders.isEmpty { try? files.removeItem(at: record) }
            throw error
        }
    }

    private func save(_ receipt: Receipt, in record: URL) throws {
        try JSONEncoder().encode(receipt).write(to: record.appending(path: "folders.json"), options: .atomic)
    }

    func recordWorkflowStart(_ allocation: Allocation) throws {
        guard allocation.isWorkflow else { return }
        let receipt = Receipt(folders: [allocation.checkout, allocation.output], unfinishedWorkflowBoot: Self.bootSession ?? "")
        try save(receipt, in: allocation.record)
    }

    private func lock(_ record: URL, exclusive: Bool = true) throws -> FileHandle? {
        let path = record.appending(path: "lease").path
        let lock = exclusive ? O_EXLOCK : O_SHLOCK
        let fd = open(path, O_RDWR | O_CREAT | lock | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd >= 0 { return FileHandle(fileDescriptor: fd, closeOnDealloc: true) }
        if errno == EWOULDBLOCK { return nil }
        throw Self.posixError()
    }

    private func workflowCompleted(in record: URL) -> Bool {
        files.fileExists(atPath: record.appending(path: "workflow-complete").path)
    }

    func finish(_ allocation: Allocation, workflowMayHaveStarted: Bool = false) async -> [String] {
        do {
            let folders = [allocation.checkout, allocation.output]
            if workflowMayHaveStarted, allocation.isWorkflow, !workflowCompleted(in: allocation.record) {
                try allocation.lease.close()
                return ["\(HostPane.macName) deferred workflow cleanup until the Mac restarts because native steps may still be running."]
            }
            // An engine and runner killed during a workflow can leave native step groups behind.
            // Only a completed operation can release this boot's recovery hold.
            try save(Receipt(folders: folders), in: allocation.record)
            // A child that still has a copy of the lock can use the directories after the runner has stopped waiting.
            try allocation.lease.close()
            var lease = try lock(allocation.record)
            if lease == nil {
                // An exiting child can briefly retain the lease after its termination status is available.
                try? await Task.sleep(for: .milliseconds(100))
                lease = try lock(allocation.record)
            }
            guard let lease else {
                return ["\(HostPane.macName) deferred cleanup while the operation's files are still in use."]
            }
            defer { withExtendedLifetime(lease) {} }
            return await clean(folders, record: allocation.record)
        } catch {
            try? allocation.lease.close()
            return ["Could not finish remote operation cleanup: \(error.localizedDescription)"]
        }
    }

    private func clean(_ folders: [Folder], record: URL, migratedLocations: [URL] = []) async -> [String] {
        var failures: [String] = []
        for folder in folders {
            for storage in migratedLocations where folder.storage.path != storage.path && folder.migrationToken != nil {
                do { try await Self.remove(folder, migratedTo: storage) }
                catch {
                    failures.append("\(HostPane.macName) could not remove the migrated copy of \(folder.url.path): \(error.localizedDescription)")
                }
            }
            do {
                try await Self.remove(folder)
                if folder.components.first == "Work" { try pruneRepository(for: folder) }
            } catch {
                failures.append("\(HostPane.macName) could not remove \(folder.url.path): \(error.localizedDescription)")
            }
        }
        if failures.isEmpty {
            do { try files.removeItem(at: record) }
            catch { failures.append("Could not clear the remote operation cleanup record: \(error.localizedDescription)") }
        }
        return failures
    }

    func recover(in storage: HostInstallation.Storage, imageUUID: String? = nil) async {
        do {
            let entries = try files.contentsOfDirectory(at: records(for: imageUUID), includingPropertiesForKeys: nil)
            for record in entries where UUID(uuidString: record.lastPathComponent) != nil {
                if Task.isCancelled { return }
                do {
                    let data = try Data(contentsOf: record.appending(path: "folders.json"))
                    var receipt = try JSONDecoder().decode(Receipt.self, from: data)
                    var locations = receipt.migratedLocations ?? []
                    if imageUUID != nil {
                        // Copying the whole filesystem preserves inode and creation time.
                        for index in receipt.folders.indices {
                            receipt.folders[index].storage = storage.directory
                        }
                    } else if receipt.folders.contains(where: { $0.migrationToken != nil && $0.storage.path != storage.directory.path }),
                       !locations.contains(where: { $0.path == storage.directory.path }) {
                        locations.append(storage.directory)
                        receipt.migratedLocations = locations
                        try save(receipt, in: record)
                    }
                    if let boot = receipt.unfinishedWorkflowBoot,
                       boot.isEmpty || Self.bootSession == nil || Self.bootSession == boot,
                       !workflowCompleted(in: record) { continue }
                    guard let lease = try lock(record) else { continue }
                    defer { withExtendedLifetime(lease) {} }
                    for message in await clean(receipt.folders, record: record, migratedLocations: locations) { print(message) }
                } catch CocoaError.fileReadNoSuchFile {
                    // Allocation had not yet published a folder when the record was interrupted.
                    guard let lease = try? lock(record) else { continue }
                    defer { withExtendedLifetime(lease) {} }
                    try? files.removeItem(at: record)
                } catch {
                    print("Could not retry remote operation cleanup for \(record.lastPathComponent): \(error.localizedDescription)")
                }
            }
        } catch CocoaError.fileReadNoSuchFile {
            // No operation has needed cleanup yet.
        } catch {
            print("Could not read the remote operation cleanup records: \(error.localizedDescription)")
        }
    }

    private func create(in storage: URL, components: [String], beforePublishing: (Folder) throws -> Void) throws -> Folder {
        guard let baseName = components.first, let name = components.last else { throw POSIXError(.EINVAL) }
        let base = try Self.openBase(in: storage, named: baseName)
        defer { close(base) }
        let baseInfo = try Self.info(base)
        let parent = try Self.openPath(components.dropFirst().dropLast(), in: base, creating: true)
        defer { close(parent) }
        var existing = stat()
        if fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 { throw POSIXError(.EEXIST) }
        guard errno == ENOENT else { throw Self.posixError() }

        // Publish a checkout at its reusable name only after its exact identity is on disk.
        let token = UUID().uuidString
        let staging = ".preparing-\(token)"
        let baseIdentity = Identity(baseInfo)
        try beforePublishing(Folder(storage: storage, components: components, baseIdentity: baseIdentity, identity: nil,
                                    stagingName: staging, migrationToken: nil))
        guard mkdirat(parent, staging, 0o700) == 0 else { throw Self.posixError() }
        do {
            let staged = try Self.openDirectory(staging, in: parent)
            defer { close(staged) }
            let identity = Identity(try Self.info(staged))
            let tagged = token.withCString {
                fsetxattr(staged, Self.operationAttribute, $0, strlen($0), 0, 0) == 0
            }
            let folder = Folder(storage: storage, components: components, baseIdentity: baseIdentity, identity: identity,
                                stagingName: staging, migrationToken: tagged ? token : nil)
            try beforePublishing(folder)
            guard renameatx_np(parent, staging, parent, name, UInt32(RENAME_EXCL)) == 0 else {
                throw RemoteOperationFailure("Could not publish \(folder.url.path): \(Self.posixError().localizedDescription)")
            }
            return folder
        } catch {
            _ = unlinkat(parent, staging, AT_REMOVEDIR)
            throw error
        }
    }

    @concurrent private nonisolated static func remove(_ folder: Folder, migratedTo storage: URL? = nil) async throws {
        let components = folder.components
        let isCheckout = components.starts(with: ["Work", "Remote"]) && components.count == 4
        let isOutput = components.starts(with: ["Build", "Remote"]) && components.count == 3
        guard isCheckout || isOutput, let baseName = components.first, let name = components.last,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0") }) else {
            throw POSIXError(.EINVAL)
        }
        let base: Int32
        do { base = try openBase(in: storage ?? folder.storage, named: baseName) }
        catch POSIXError.ENOENT where storage != nil { return }
        defer { close(base) }
        let baseInfo = try info(base)
        if storage == nil, Identity(baseInfo) != folder.baseIdentity { throw POSIXError(.ESTALE) }
        let parent: Int32
        do { parent = try openPath(components.dropFirst().dropLast(), in: base) }
        catch POSIXError.ENOENT { return }
        defer { close(parent) }
        if let staging = folder.stagingName {
            guard staging.hasPrefix(".preparing-"), UUID(uuidString: String(staging.dropFirst(".preparing-".count))) != nil else {
                throw POSIXError(.EINVAL)
            }
        }
        guard let expected = folder.identity else {
            // A directory with only an allocation intent was never published or used. Remove it only if empty.
            if storage == nil, let staging = folder.stagingName,
               unlinkat(parent, staging, AT_REMOVEDIR) != 0, errno != ENOENT { throw posixError() }
            return
        }
        let token = storage == nil ? nil : folder.migrationToken
        let identity = storage == nil ? expected : nil
        for name in [name, folder.stagingName].compactMap({ $0 }) {
            try name.withCString { try remove($0, in: parent, device: baseInfo.st_dev, verifying: identity, token: token) }
        }
    }

    private func pruneRepository(for folder: Folder) throws {
        // The actor serializes this empty-directory removal with the next checkout's creation.
        let base = try Self.openBase(in: folder.storage, named: "Work")
        defer { close(base) }
        guard Identity(try Self.info(base)) == folder.baseIdentity else { return }
        let remote: Int32
        do { remote = try Self.openPath(folder.components[1..<2], in: base) }
        catch POSIXError.ENOENT { return }
        defer { close(remote) }
        _ = unlinkat(remote, folder.components[2], AT_REMOVEDIR)
    }

    private static func openBase(in storage: URL, named name: String) throws -> Int32 {
        // Work and Build may be links supplied by the storage setup. Resolve these configured
        // roots, then open every component below them without following any links.
        let path = storage.appending(path: name).path
        guard let resolved = realpath(path, nil) else { throw posixError() }
        defer { free(resolved) }
        let descriptor = open(resolved, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        return descriptor
    }

    private static var bootSession: String? {
        var bytes = [UInt8](repeating: 0, count: 37)
        var length = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0, length == bytes.count else { return nil }
        return String(decoding: bytes.dropLast(), as: UTF8.self)
    }

    private static func info(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        return info
    }

    private static func openDirectory(_ path: String, in parent: Int32) throws -> Int32 {
        let descriptor = openat(parent, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        return descriptor
    }

    private static func openPath(_ components: ArraySlice<String>, in root: Int32, creating: Bool = false) throws -> Int32 {
        var parent = fcntl(root, F_DUPFD_CLOEXEC, 0)
        guard parent >= 0 else { throw posixError() }
        do {
            for component in components {
                if creating, mkdirat(parent, component, 0o700) != 0, errno != EEXIST { throw posixError() }
                let directory = try openDirectory(component, in: parent)
                close(parent)
                parent = directory
            }
            return parent
        } catch {
            close(parent)
            throw error
        }
    }

    /// Walk by directory descriptors so a link or separate mount cannot redirect recursive removal.
    private static func remove(_ name: UnsafePointer<CChar>, in parent: Int32, device: dev_t,
                               verifying expected: Identity? = nil, token: String? = nil) throws {
        var item = stat()
        guard fstatat(parent, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw posixError()
        }
        let identity = Identity(item)
        if let expected, expected != identity || item.st_mode & S_IFMT != S_IFDIR { return }
        if token != nil, item.st_mode & S_IFMT != S_IFDIR { return }
        guard item.st_dev == device else { throw POSIXError(.EXDEV) }
        let directory = item.st_mode & S_IFMT == S_IFDIR
        if directory {
            let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw posixError() }
            guard let entries = fdopendir(child) else {
                let error = posixError()
                close(child)
                throw error
            }
            defer { closedir(entries) }
            let opened = try info(child)
            guard opened.st_dev == device, Identity(opened) == identity else { throw POSIXError(.ESTALE) }
            if let token {
                var bytes = [UInt8](repeating: 0, count: token.utf8.count)
                let length = fgetxattr(child, operationAttribute, &bytes, bytes.count, 0, 0)
                guard length == bytes.count, bytes.elementsEqual(token.utf8) else { return }
            }
            while true {
                errno = 0
                guard let entry = readdir(entries) else {
                    if errno != 0 { throw posixError() }
                    break
                }
                try withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                    guard let name = bytes.bindMemory(to: CChar.self).baseAddress,
                          strcmp(name, ".") != 0, strcmp(name, "..") != 0 else { return }
                    try remove(name, in: child, device: device)
                }
            }
            guard fstatat(parent, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return }
                throw posixError()
            }
            guard Identity(item) == identity else { throw POSIXError(.ESTALE) }
        }
        if unlinkat(parent, name, directory ? AT_REMOVEDIR : 0) != 0, errno != ENOENT { throw posixError() }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

extension RemoteOperation {
    /// Inspects the directory entry itself before opening a build log or enumerating a job folder.
    static func requireResultType(_ type: FileAttributeType, at url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        guard attributes[.type] as? FileAttributeType == type else {
            throw RemoteOperationFailure("Unexpected file type in the build results: \(url.lastPathComponent).")
        }
    }
}

/// Outcomes for which no checkout has been sent and another Mac can still take the job.
enum HostAvailability: Error {
    case needsRuntimeDownload
    case busy
    case retryDispatch(String)
    case unavailable(String)
}

extension HostSettingsModel {
    func jobStorage(for workload: RunnerWorkload, command: RemoteOperation.Command) throws -> HostInstallation.Storage? {
        if let problem = developmentSigningCleanupError { throw HostAvailability.unavailable(problem) }
        // A workflow can run macOS tests even when a Simulator job determined the slot.
        switch command {
        case .workflow: return macOSStorage ?? operations.storage
        case .xcode(let build):
            if let reason = macOSTestUnavailableReason(for: build) { throw HostAvailability.unavailable(reason) }
            return workload == .macOS || build.testsOnMacOS ? macOSStorage ?? operations.storage : operations.storage
        }
    }

    func macOSTestUnavailableReason(for build: XcodeInvocation) -> String? {
        guard let volume = xcodeStorageAccess.deniedVolume, build.testsOnMacOS else { return nil }
        return "Xcode can’t read “\(volume)” on \(HostPane.macName)."
    }

    /// Forwarded requests stay on the receiving Mac, even when it manages other runners.
    func dispatch(
        _ operation: RemoteOperation, from client: HostPairing.ID, includingManagedMacs: Bool, allowRuntimeDownload: Bool,
        next: @escaping @Sendable () async throws -> HostLinkRequest,
        reply: @escaping @Sendable (HostLinkReply) async throws -> Void
    ) async throws {
        do {
            if includingManagedMacs, management.client(client) == nil {
                throw HostSettingsError("The paired Mac pairing changed.")
            }
            let deferred = HostLinkReply.operation(operation.submissionHold != nil ? .dispatchInProgress : .busy)
            guard hostState != .stopping else { return try await reply(deferred) }
            let (request, activity) = try operations.resumeDispatch(operation, from: client)
            defer { withExtendedLifetime(activity) {} }
            if request?.dispatching == true { return try await reply(deferred) }
            let updating: Bool
            do {
                try request?.checkWaiting()
                updating = try isUpdatingHost()
            } catch {
                operations.endDispatch(request)
                throw error
            }
            guard !updating else {
                operations.endDispatch(request, expectsRetry: true)
                return try await reply(.operation(.busy))
            }
            if let request {
                request.dispatch = .offering(authorizedBy: operation.submissionHold == nil ? nil : request.hold)
            }
            defer {
                request?.dispatch = .waiting
                if let request, case .ended = request.contact { operations.endDispatch(request, reason: "connectionLost") }
            }
            let run = includingManagedMacs ? management.client(client).map {
                HostRun(operation: operation, client: $0)
            } : nil
            defer { if let run { operations.history.audit?.discardProbe(run.id) } }
            let send: RunHistory.DispatchReply
            let estimates: JobDurations.Estimates
            if let run {
                let job = operation.durationKey
                estimates = operations.history.durations.estimates(for: job)
                send = operations.history.trackingDispatch(run, tracksQueue: request != nil,
                                                            measuring: (job, management.hostID), reply: reply)
            } else {
                estimates = .init()
                send = { answer, _ in try await reply(answer) }
            }
            // Wait for the account that supplies workflow IDs and repository environments.
            // Local storage and discovery are evaluated per candidate below.
            let needsRepositories = includingManagedMacs && (operation.repositoryEnvironment != nil
                || (operation.workflow != nil && operation.githubRepository != nil))
            if operation.submissionHold != nil, needsRepositories {
                github.retryRepositoryRestoreIfNeeded()
                if github.isRestoringRepositories, operation.repositoryEnvironment != nil || operation.waitForRepositoryContext == true {
                    return try await send(deferred, nil)
                }
            }
            do {
                try await dispatch(operation, from: client, pending: request, run: run, activity: activity, includingManagedMacs: includingManagedMacs,
                                   estimates: estimates, allowRuntimeDownload: allowRuntimeDownload, next: next, reply: send)
                if request == nil, let run { operations.history.interrupt(run.id) }
            } catch is RemoteOperations.HostStopping {
                try await send(deferred, nil)
            } catch let error as HostSettingsError {
                try await send(.refused(error.localizedDescription), nil)
            } catch {
                if let run { operations.history.interrupt(run.id, holding: request?.hold != nil, reason: RemoteOperations.stopReason(for: error)) }
                throw error
            }
        } catch let error as HostSettingsError {
            try await reply(.refused(error.localizedDescription))
        } catch let error as RemoteOperations.SubmissionHoldEnded {
            try await reply(.refused(error.localizedDescription))
        }
    }

    private var preparingStorage: Bool {
        switch hostState {
        case .preparingStorage, .stillPreparingStorage, .waitingForStorage: true
        default: false
        }
    }

    private func recordForwarded(_ answer: HostLinkReply, submission: UUID) {
        runsFromCoordinator[submission]?.record(answer)
    }

    /// A successful offer returns immediately. When every candidate declines, an available
    /// runtime download takes priority over a queue, then a host that is still starting.
    private enum Admission {
        case unavailable([String])
        case initializing
        case busy
        case needsRuntimeDownload

        mutating func consider(_ candidate: Self) {
            switch (self, candidate) {
            case (.unavailable(let reasons), .unavailable(let more)): self = .unavailable(reasons + more)
            case (.unavailable, _), (.initializing, .busy), (_, .needsRuntimeDownload): self = candidate
            default: break
            }
        }
    }

    private func dispatch(
        _ operation: RemoteOperation, from client: HostPairing.ID, pending request: RemoteOperations.Pending?, run: HostRun?, activity: RunActivity,
        includingManagedMacs: Bool, estimates: JobDurations.Estimates, allowRuntimeDownload: Bool,
        next: @escaping @Sendable () async throws -> HostLinkRequest,
        reply send: @escaping RunHistory.DispatchReply
    ) async throws {
        let reply: @Sendable (HostLinkReply) async throws -> Void = { try await send($0, nil) }
        var expectsRetry = false
        defer { operations.endDispatch(request, expectsRetry: expectsRetry) }
        var admission = Admission.unavailable([])
        let submission = run?.id.submission
        let valueID = request?.valueRequest ?? UUID()
        let requested = operation.repositoryEnvironment
        let valuesEvent: @MainActor @Sendable (String, Int?, UUID?, String?, Bool) -> Void = { outcome, repository, mac, reason, planning in
            guard let submission else { return }
            let name = planning ? "secrets.planningVariables" : "secrets.values"
            var event = self.auditEvent(name, category: "secrets", requester: client, mac: mac, outcome: outcome)
            event.operationID = valueID.uuidString
            event.details = ["submissionID": submission.uuidString]
            event.repository = repository.map(String.init)
            event.reason = reason
            event.restricted = true
            self.submitAudit(event)
        }
        var prepared: RemoteOperation
        do {
            prepared = includingManagedMacs ? try preparingEnvironment(operation) : operation
            if includingManagedMacs, let request {
                prepared.submission?.waiterID = request.waiterID
                if let original = request.environmentRepositoryID, prepared.repositoryEnvironment?.id != original {
                    throw HostSettingsError("The selected repository changed while waiting for a runner.")
                }
                request.environmentRepositoryID = prepared.repositoryEnvironment?.id
            }
        } catch {
            if includingManagedMacs, requested != nil || request?.valueRequest != nil {
                if request?.valueRequest == nil { valuesEvent("requested", requested?.id, nil, nil, false) }
                valuesEvent("refused", request?.environmentRepositoryID ?? requested?.id, nil, "selectionUnavailable", false)
            }
            throw error
        }
        let operation = prepared
        let repositoryID = operation.repositoryEnvironment?.id
        if includingManagedMacs, requested != nil, request?.valueRequest == nil {
            request?.valueRequest = valueID
            valuesEvent("requested", repositoryID, nil, nil, false)
        }
        if includingManagedMacs {
            do { try await reply(.operation(.dispatching(repositoryID: repositoryID))) }
            catch {
                expectsRetry = true
                throw error
            }
            try request?.checkWaiting()
            guard hostState != .stopping else { throw RemoteOperations.HostStopping() }
        }
        // Only a coordinator can supply a cache ID on the wire. A client supplies the checkout's name.
        let cacheRepositoryID: Int?
        if !includingManagedMacs, let forwardedID = operation.cacheRepositoryID {
            cacheRepositoryID = forwardedID
        } else {
            cacheRepositoryID = await github.compilationCacheRepositoryID(for: operation.githubRepository)
        }
        @MainActor @Sendable func loadValues(on mac: UUID?) async throws -> RepositoryValues? {
            guard includingManagedMacs, operation.repositoryEnvironment != nil else { return nil }
            do {
                let values = try await self.repositoryValues(for: operation)
                guard self.management.client(client) != nil else {
                    throw HostSettingsError("The paired Mac pairing changed.")
                }
                return values
            } catch {
                guard self.hostState != .stopping else { throw RemoteOperations.HostStopping() }
                valuesEvent("refused", repositoryID, mac, "accessNotVerified", false)
                throw HostSettingsError(error.localizedDescription)
            }
        }
        let peers = includingManagedMacs ? managedMacs.nativeMacs : []
        operations.forgetRemovedPeers(request, keeping: peers)
        let rotation = operations.runnerOrder(for: request, peers: peers)
        let ranking = RunnerRanking(rotation.map { $0?.id ?? management.hostID }, estimates: estimates,
                                    jobsPerMac: includingManagedMacs ? jobsPerMac : [:])
        let order = ranking.orderedIndices.map { rotation[$0] }
        let ranked = order.map { $0?.id.uuidString ?? "coordinator" }.joined(separator: ",")
        for (rank, runner) in order.enumerated() {
            try request?.checkWaiting()
            let decision: @MainActor @Sendable (String, RunnerWorkload?, Int?) -> Void = { [self] result, workload, limit in
                guard let run else { return }
                let report = runner.flatMap { managedMacs.settings(of: $0.id)?.report }
                let slots = runner == nil ? self.runnerSlots : report?.runnerSlots
                let xcode = runner == nil ? installedXcodes.first { $0.developerDirectory == savedDeveloperDirectory }?.name :
                    report?.auditValues("xcode")["xcode"]
                var fields = ranking.auditFields(for: runner?.id ?? management.hostID, rank: rank, slots: slots, xcode: xcode)
                fields["order"] = ranked
                fields["admissionWorkload"] = workload?.rawValue
                fields["admissionLimit"] = limit.map(String.init)
                operations.history.audit?.candidate(run, mac: runner, result: result, fields: fields)
            }
            if let mac = runner {
                // The runner knows only its coordinator's pairing. Keep different clients' checkout folders distinct.
                var routed = RemoteOperation(
                    repository: "\(client.uuidString)/\(operation.repository)", name: operation.name,
                    directory: operation.directory, command: operation.command, submission: operation.submission,
                    githubRepository: operation.githubRepository, repositoryEnvironment: operation.repositoryEnvironment,
                    cacheRepositoryID: cacheRepositoryID
                )
                guard let endpoint = managedMacs.endpoint(for: mac) else {
                    decision("offline", nil, nil)
                    if operations.canRetryDispatch(request, on: mac.id) || (request?.hold != nil && managedMacs.isFinding(mac)) {
                        admission.consider(.initializing)
                    } else {
                        operations.releaseSubmission(request, on: mac.id)
                        admission.consider(.unavailable(["\(mac.name) is offline."]))
                    }
                    continue
                }
                do {
                    do {
                        routed.submissionHold = try await operations.prepareRunner(mac, at: endpoint, managedBy: managedMacs,
                                                                                    for: routed.command, pending: request)
                    } catch HostAvailability.busy {
                        throw HostAvailability.busy
                    } catch let error as HostLinkError where error.isConnectionFailure {
                        try Task.checkCancellation()
                        throw HostAvailability.retryDispatch(error.localizedDescription)
                    } catch {
                        try Task.checkCancellation()
                        throw HostAvailability.unavailable(error.localizedDescription)
                    }
                    try request?.checkWaiting()
                    guard try !isUpdatingHost() else { throw HostAvailability.busy }
                    operations.activeForwardings += 1
                    defer { operations.activeForwardings -= 1 }
                    expectsRetry = true
                    let signingOffer = await registerDevelopmentTests(operation, from: client, on: mac.id)
                    routed.developmentSigning = signingOffer
                    defer { if let signingOffer { developmentTests[signingOffer.id] = nil } }
                    try await RemoteOperations.forward(
                        routed, to: mac, at: endpoint, allowRuntimeDownload: allowRuntimeDownload,
                        hold: request?.peers[mac.id], accept: { answer in
                            do {
                                decision("selected", nil, nil)
                                let values = try await loadValues(on: mac.id)
                                guard values == nil || self.managedMacs.nativeMacs.contains(where: { $0.id == mac.id }) else {
                                    throw HostSettingsError("The selected runner is no longer paired.")
                                }
                                try await self.operations.sendAcceptance(answer, for: request) { try await send($0, mac.id) }
                                return values
                            }
                            catch {
                                // This runner has already accepted. Retain the other waiters for the next attempt.
                                self.operations.releaseSubmission(request, on: mac.id)
                                throw error
                            }
                        }, delivery: { confirmed, planning in
                            valuesEvent(confirmed ? "delivered" : "unknown", repositoryID, mac.id,
                                        confirmed ? nil : "receiptMissing", planning)
                        }, next: next, reply: reply
                    )
                    return
                } catch HostAvailability.needsRuntimeDownload {
                    decision("needsRuntimeDownload", nil, nil)
                    admission.consider(.needsRuntimeDownload)
                } catch HostAvailability.busy {
                    decision("busy", nil, nil)
                    admission.consider(.busy)
                } catch HostAvailability.retryDispatch(let reason) {
                    decision("retryableConnection", nil, nil)
                    if operations.canRetryDispatch(request, on: mac.id) { admission.consider(.initializing) }
                    else {
                        operations.releaseSubmission(request, on: mac.id)
                        admission.consider(.unavailable(["\(mac.name): \(reason)"]))
                    }
                } catch HostAvailability.unavailable(let reason) {
                    decision("unavailable", nil, nil)
                    operations.releaseSubmission(request, on: mac.id)
                    admission.consider(.unavailable(["\(mac.name): \(reason)"]))
                }
                expectsRetry = false
                continue
            }

            func admissionPool(_ workload: RunnerWorkload) throws -> (HostExecutionPool, Int?) {
                let candidate = workload.pool(in: pool)
                if let configuration = try candidate.configuration() { return (candidate, configuration.maximumConcurrentJobs) }
                return (pool, try pool.configuration()?.maximumConcurrentJobs)
            }
            var localWithdrawalReason = "runnerUnavailable"
            let selected: (reservation: HostExecutionPool.Reservation, workload: RunnerWorkload, labels: [String],
                           xcode: String?, limit: Int, eligibility: RemoteOperations.Eligibility)?
            do {
                let waitingForStorage = request?.hold != nil && preparingStorage
                if !waitingForStorage {
                    guard let storage = operations.storage else { throw RemoteOperationFailure("Storage unavailable.") }
                    try await RemoteOperations.requireStorage(storage)
                }
                let jobXcode = try optionsForJobs().values(for: .environment)["DEVELOPER_DIR"]
                // The hosted build CLI always reads the saved directory. A workflow uses it only as a fallback.
                let savedXcode = try operation.workflow == nil || jobXcode == nil ? installation.developerDirectory() : nil
                let eligibility = try RemoteOperations.Eligibility(
                    command: operation.command, savedXcode: savedXcode, jobXcode: jobXcode,
                    runnerLabels: operation.workflow == nil ? [] : operations.workflowLabels(),
                    environmentLabels: runnerEnvironment?.labels, installedXcodes: installedXcodes,
                    storageAccess: xcodeStorageAccess
                )
                // Recheck before starting work, but avoid running the workflow planner on every deferred offer.
                if let local = operations.checkedCandidate(request, matching: eligibility) {
                    let (current, limit) = try admissionPool(local.workload)
                    if current.directory == local.directory, limit != 0 {
                        switch local.state {
                        case .preparingStorage where waitingForStorage:
                            decision("preparingStorage", local.workload, limit)
                            admission.consider(.initializing)
                            continue
                        case .queued where !waitingForStorage && installation.isPaused(for: local.workload) && limit != nil:
                            decision("runnerPaused", local.workload, limit)
                            admission.consider(.busy)
                            continue
                        default: break
                        }
                    }
                }
                let labels: [String]
                let workload: RunnerWorkload
                let workflowXcode: String?
                switch operation.command {
                case .workflow(let workflow):
                    workflowXcode = eligibility.jobXcode ?? eligibility.savedXcode?.path
                    if includingManagedMacs, !workflow.planningVariables.isEmpty {
                        valuesEvent("delivered", repositoryID, nil, nil, true)
                    }
                    (labels, workload) = try await operations.route(for: workflow, labels: eligibility.runnerLabels, jobXcode: workflowXcode)
                case .xcode(let build):
                    labels = []
                    workload = build.workload
                    workflowXcode = nil
                }
                let (selectedPool, limit) = try admissionPool(workload)
                if limit == 0 {
                    localWithdrawalReason = "disabled"
                    throw HostAvailability.unavailable("\(HostPane.macName) has no slots enabled for \(workload.rawValue).")
                }
                if case .xcode(let build) = operation.command {
                    if let reason = macOSTestUnavailableReason(for: build) { throw HostAvailability.unavailable(reason) }
                    // Reject incompatible destinations during setup. Only offer a download once storage is ready.
                    try await build.checkDestination(savedXcode: eligibility.savedXcode, jobXcode: eligibility.jobXcode,
                                                     allowRuntimeDownload: waitingForStorage || allowRuntimeDownload)
                }
                if waitingForStorage, let request {
                    operations.waitForStorage(request, eligibility: eligibility, in: selectedPool, workload: workload)
                    decision("preparingStorage", workload, limit)
                    admission.consider(.initializing)
                    continue
                }
                guard let limit else { throw HostExecutionPool.ConfigurationError.notConfigured(directory: selectedPool.directory) }
                guard let reservation = try await operations.reserve(operation, eligibility: eligibility, pending: request,
                                                                      in: selectedPool, workload: workload) else {
                    decision(installation.isPaused(for: workload) ? "runnerPaused" : "busy", workload, limit)
                    admission.consider(.busy)
                    continue
                }
                selected = (reservation, workload, labels, workflowXcode, limit, eligibility)
            } catch HostAvailability.needsRuntimeDownload {
                // The next probe can allow the download. Keep any waiter it already owns.
                decision("needsRuntimeDownload", nil, nil)
                admission.consider(.needsRuntimeDownload)
                continue
            } catch HostAvailability.unavailable(let reason) {
                admission.consider(.unavailable([reason]))
                selected = nil
            } catch {
                try Task.checkCancellation()
                admission.consider(.unavailable([error.localizedDescription]))
                selected = nil
            }
            if selected == nil {
                decision(localWithdrawalReason, nil, nil)
                operations.clearLocalCandidate(request, reason: localWithdrawalReason)
            }
            if let selected {
                let reservation = selected.reservation
                expectsRetry = true
                // The runner knows which coordinator sent this job, but not the original client.
                let run = includingManagedMacs ? nil : management.coordinator.map { HostRun(operation: operation, client: $0) }
                let forwarded = run?.id.submission
                if let forwarded { runsFromCoordinator[forwarded] = run }
                defer { if let forwarded { runsFromCoordinator[forwarded] = nil } }
                do {
                    try await reservation.withDescriptor { descriptor in
                        let values = try await loadValues(on: nil)
                        try await request?.checkWaiting()
                        guard await !self.installation.isPaused(for: selected.workload) else { throw HostAvailability.busy }
                        try await self.operations.run(operation, for: client, workload: selected.workload,
                                                       jobStorage: self.jobStorage(for: selected.workload, command: operation.command),
                                                       slot: (descriptor, reservation),
                                                       labels: selected.labels, workflowXcode: selected.xcode,
                                                       cacheRepositoryID: cacheRepositoryID, localValues: values, activity: activity,
                                                       valuesReceived: { valuesEvent("delivered", repositoryID, nil, nil, false) },
                                                       next: next, reply: { answer in
                            if let forwarded {
                                switch answer {
                                case .operation(.results), .operation(.output(_, nil)): break
                                default: await self.recordForwarded(answer, submission: forwarded)
                                }
                            }
                            if case .operation(.accepted) = answer {
                                try await self.operations.sendAcceptance(answer, for: request, localWorkload: selected.workload,
                                    onAccept: { decision("selected", selected.workload, selected.limit) }, reply: reply)
                            } else {
                                try await reply(answer)
                            }
                        })
                    }
                    return
                } catch HostAvailability.busy {
                    // A pause arrived after reservation but before acceptance.
                    if let request, let submission = operation.submission {
                        _ = try await operations.enqueue(submission, eligibility: selected.eligibility, for: request,
                                                         in: reservation.workload.pool(in: pool), workload: selected.workload)
                    }
                    decision("runnerPaused", selected.workload, selected.limit)
                    admission.consider(.busy)
                } catch HostAvailability.unavailable(let reason) {
                    operations.clearLocalCandidate(request, reason: "unavailable")
                    decision("unavailable", selected.workload, selected.limit)
                    expectsRetry = false
                    admission.consider(.unavailable([reason]))
                }
            }
        }
        try request?.checkWaiting()
        // A shutdown can cancel the last worker probe while selection is suspended.
        guard hostState != .stopping else { throw RemoteOperations.HostStopping() }
        let event: RemoteOperationEvent
        switch admission {
        case .unavailable(let reasons):
            return try await reply(.operation(.unavailable(reasons.joined(separator: " "))))
        case .initializing: event = .dispatchInProgress
        case .busy: event = .busy
        case .needsRuntimeDownload: event = .needsRuntimeDownload
        }
        expectsRetry = true
        try await reply(.operation(event))
    }
}

extension RemoteOperations {
    /// Bridge the selected runner's connection for the lifetime of the job. After acceptance a failed
    /// transfer or build is final, since the runner may have already started it.
    nonisolated static func forward(
        _ operation: RemoteOperation, to mac: PairedMac, at endpoint: NWEndpoint, allowRuntimeDownload: Bool,
        hold: RemoteOperationClient.SubmissionHold?,
        accept: @escaping @MainActor @Sendable (HostLinkReply) async throws -> RepositoryValues?,
        delivery: @escaping @MainActor @Sendable (_ confirmed: Bool, _ planning: Bool) -> Void,
        next: @escaping @Sendable () async throws -> HostLinkRequest,
        reply: @escaping @Sendable (HostLinkReply) async throws -> Void
    ) async throws {
        let request: RemoteOperationRequest = operation.workflow != nil ? .workflow(operation, dispatch: false)
            : .startIfAvailable(operation, allowRuntimeDownload: allowRuntimeDownload)
        try await RemoteOperationClient.exchange(request, with: mac, at: endpoint, hold: hold, admissionReply: { confirmed in
            if operation.workflow?.planningVariables.isEmpty == false { delivery(confirmed, true) }
        }) { accepted, worker in
            if operation.repositoryEnvironment != nil {
                let values = try await RemoteOperationClient.withKeepalive(to: worker) {
                    try await accept(accepted)
                }
                guard let values else { throw HostLinkError.unexpectedReply }
                do {
                    try await HostLink.within(HostLink.requestTimeout) {
                        try await worker.send(.operation(.repositoryValues(values)))
                        guard case .completed = try await worker.receive() else { throw HostLinkError.unexpectedReply }
                    }
                    await delivery(true, false)
                } catch {
                    await delivery(false, false)
                    throw error
                }
            } else {
                _ = try await accept(accepted)
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    files: while true {
                        switch try await next() {
                        case .operation(.files(let data)): try await worker.send(.operation(.files(data)))
                        case .operation(.keepalive): try await worker.send(.operation(.keepalive))
                        case .operation(.filesEnd):
                            try await worker.send(.operation(.filesEnd))
                            break files
                        default: throw HostLinkError.unexpectedReply
                        }
                    }
                    while true {
                        switch try await next() {
                        case .operation(.keepalive): try await worker.send(.operation(.keepalive))
                        case .operation(.received):
                            try await worker.send(.operation(.received))
                            return
                        default: throw HostLinkError.unexpectedReply
                        }
                    }
                }
                group.addTask {
                    while true {
                        let event = try await worker.receive()
                        switch event {
                        case .operation(.output), .operation(.exited), .operation(.results):
                            try await reply(event)
                        case .operation(.finished):
                            try await reply(event)
                            return
                        case .refused(let message):
                            try await reply(event)
                            throw RemoteOperationFailure(message)
                        default: throw HostLinkError.unexpectedReply
                        }
                    }
                }
                defer { group.cancelAll() }
                while try await group.next() != nil {}
            }
        }
    }
}

extension RemoteOperation.Command {
    var overridesSwiftBuild: Bool {
        guard case .xcode(let invocation) = self else { return false }
        return invocation.value("--environment=SWBBUILDSERVICE_PATH=") != nil
    }

    func configureSwiftBuild(_ release: SwiftBuildRelease, environment: inout [String: String], root: URL) throws {
        guard !overridesSwiftBuild else { return }
        try release.configure(&environment, in: root)
    }
}

extension XcodeInvocation {
    private var options: ArraySlice<String> { arguments.prefix { $0 != "--" } }

    private var additionalArguments: [String] { Array(arguments.dropFirst(options.count + 1)) }

    fileprivate var projectArgument: String {
        options.first { $0.hasPrefix("--workspace=") || $0.hasPrefix("--project=") || $0.hasPrefix("--package=") } ?? ""
    }

    var auditDestination: String? {
        let primary = destination.map { [$0] } ?? [value("--simulator-runtime="), value("--simulator-device-type=")].compactMap { $0 }
        let choices = (primary + RunnerWorkload.forwardedDestinations(in: additionalArguments)).filter { choice in
            let specifier = choice.hasPrefix("generic/") ? choice.dropFirst(8) : choice[...]
            return !specifier.contains("/")
        }
        return choices.isEmpty ? nil : choices.joined(separator: " | ")
    }

    private var destination: String? {
        if options.contains(where: { $0.hasPrefix("--simulator-runtime=") }) { return nil }
        return options.last { $0.hasPrefix("--destination=") }.map { String($0.dropFirst("--destination=".count)) }
            ?? "platform=macOS"
    }

    var workload: RunnerWorkload {
        guard let destination else { return .simulator }
        return RunnerWorkload(destination: destination, additionalArguments: additionalArguments)
    }

    private var buildDestinations: [String] {
        (destination.map { [$0] } ?? []) + RunnerWorkload.forwardedDestinations(in: additionalArguments)
    }

    fileprivate var testsOnMacOS: Bool {
        // A mixed run uses a Simulator slot but still launches xctest on the Mac.
        (action == .test || action == .testWithoutBuilding) && buildDestinations.contains(where: RunnerWorkload.isMacDestination)
    }

    var buildsMacAppTests: Bool {
        (action == .test || action == .buildForTesting) && !projectArgument.hasPrefix("--package=")
            && buildDestinations.contains(where: RunnerWorkload.mayTargetMac)
    }

    /// The paired Mac joins each option to its value, except for empty values, which ArgumentParser reads separately.
    fileprivate func value(_ key: String) -> String? {
        let options = self.options
        for index in options.indices.reversed() {
            let argument = options[index]
            if argument.hasPrefix(key) { return String(argument.dropFirst(key.count)) }
            if argument == key.dropLast(), options.dropFirst(index + 1).first == "" { return "" }
        }
        return nil
    }

    func checkDestination(savedXcode: URL?, jobXcode: String? = nil, allowRuntimeDownload: Bool) async throws {
        let explicitDirectory = value("--developer-directory=")
        let runtime = value("--simulator-runtime=")
        let developer = explicitDirectory ?? value("--environment=DEVELOPER_DIR=")
            ?? jobXcode ?? ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? savedXcode?.path(percentEncoded: false)
        // The CLI resolves an explicit path against its checkout, as does a managed Simulator's
        // DEVELOPER_DIR. For other destinations xcrun interprets an empty environment value itself.
        if let developer, !developer.hasPrefix("/"),
           explicitDirectory != nil || runtime != nil || !developer.isEmpty { return }
        let environment: Subprocess.Environment = developer.map { .inherit.updating(["DEVELOPER_DIR": $0]) } ?? .inherit
        func xcrun(_ arguments: [String]) async throws -> Data {
            let result = try await Subprocess.run(
                .path("/usr/bin/xcrun"), arguments: .init(arguments), environment: environment,
                output: .bytes(limit: .max), error: .string(limit: .max)
            )
            guard result.terminationStatus.isSuccess else { throw RemoteOperationFailure(result.standardError) }
            return Data(result.standardOutput)
        }
        _ = try await xcrun(["--find", "xcodebuild"])
        if let runtime, let type = value("--simulator-device-type=") {
            struct DeviceType: Decodable { let identifier: String }
            struct Runtime: Decodable {
                let identifier: String
                let isAvailable: Bool
                let buildversion: String?
                let supportedDeviceTypes: [DeviceType]

                func supports(_ type: String) -> Bool { supportedDeviceTypes.contains { $0.identifier == type } }
            }
            struct Listing: Decodable {
                let runtimes: [Runtime]
                let devicetypes: [DeviceType]
            }
            let listing = try JSONDecoder().decode(Listing.self, from: try await xcrun(["simctl", "list", "--json"]))
            let installed = listing.runtimes.filter { $0.identifier == runtime }
            if !installed.isEmpty {
                let available = installed.filter(\.isAvailable)
                let supported = available.filter { $0.supports(type) }
                let incompatible = RemoteOperationFailure("The installed \(runtime) runtime cannot run \(type).")
                guard !supported.isEmpty else { throw incompatible }
                if supported.count != available.count {
                    // simctl create resolves a shared identifier. Without a mapping for this OS, only device
                    // creation can settle mixed support; listing order does not identify the chosen build.
                    struct SDKMatch: Decodable { let chosenRuntimeBuild: String? }
                    let data = try await xcrun(["simctl", "runtime", "match", "list", "-j"])
                    let choices = try JSONDecoder().decode([String: SDKMatch].self, from: data).values.compactMap(\.chosenRuntimeBuild)
                    if let selected = available.first(where: { build in build.buildversion.map(choices.contains) == true }),
                       !selected.supports(type) { throw incompatible }
                }
            } else {
                guard SimulatorConfiguration.downloadArguments(forRuntime: runtime) != nil else {
                    throw RemoteOperationFailure("This Mac has no installed \(runtime) runtime and cannot download it by identifier.")
                }
                guard listing.devicetypes.contains(where: { $0.identifier == type }) else {
                    throw RemoteOperationFailure("This Xcode has no \(type) device type.")
                }
                guard allowRuntimeDownload else { throw HostAvailability.needsRuntimeDownload }
            }
        }
        struct Device: Decodable {
            let identifier: String
            let platform: String
            let name: String
            let available: Bool
            let operatingSystemVersion: String?
            let architecture: String?

            func supports(_ arch: String, canRunIntel: Bool, simulators: [String: Set<String>]) -> Bool {
                if platform.hasSuffix("simulator") {
                    // xcdevice lists one architecture. The runtime may support more. Leave unknowns to Xcode.
                    if arch == "x86_64" && !canRunIntel { return false }
                    return simulators[identifier]?.contains(arch) ?? true
                }
                if architecture == arch { return true }
                if arch == "arm64", architecture?.split(separator: ".").first == "arm64e" { return true }
                return platform == "com.apple.platform.macosx" && arch == "x86_64" && canRunIntel
            }
        }
        var simulatorArchitectures: [String: Set<String>]?
        var canRunIntel: Bool?
        var devices: [Device]?
        let primary = value("--destination=").map { [$0] } ?? []
        for specifier in primary + RunnerWorkload.forwardedDestinations(in: additionalArguments) {
            var fields: [String: String] = [:]
            for pair in specifier.split(separator: ",") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { fields[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(in: .whitespaces) }
            }
            let platforms = ["macOS": "macosx", "iOS": "iphoneos", "iOS Simulator": "iphonesimulator",
                             "tvOS": "appletvos", "tvOS Simulator": "appletvsimulator", "watchOS": "watchos",
                             "watchOS Simulator": "watchsimulator", "visionOS": "xros", "visionOS Simulator": "xrsimulator"]
            if let generic = fields["generic/platform"], let sdk = platforms[generic] {
                _ = try await xcrun(["--sdk", sdk, "--show-sdk-path"])
                continue
            }
            if fields["platform"] == "macOS", fields["id"] == nil, fields["OS"] == nil,
               fields["name"] == nil || fields["name"] == "My Mac" {
                #if arch(arm64)
                if fields["arch"] == nil || fields["arch"] == "arm64" { continue }
                #endif
            }
            if fields["arch"] == "x86_64", canRunIntel == nil {
                let probe = try await Subprocess.run(.path("/usr/bin/arch"), arguments: ["-x86_64", "/usr/bin/true"],
                                                     output: .discarded, error: .discarded)
                canRunIntel = probe.terminationStatus.isSuccess
            }
            if devices == nil {
                devices = try JSONDecoder().decode([Device].self, from: try await xcrun(["xcdevice", "list", "--timeout", "1"]))
            }
            let platform = fields["platform"].flatMap { platforms[$0] }
            if fields["arch"] != nil, platform?.hasSuffix("simulator") != false, simulatorArchitectures == nil,
               devices?.contains(where: { $0.platform.hasSuffix("simulator") }) == true {
                struct Inventory: Decodable {
                    struct Runtime: Decodable {
                        let identifier: String
                        let supportedArchitectures: [String]?
                        let isAvailable: Bool
                    }
                    struct Simulator: Decodable { let udid: String }
                    let runtimes: [Runtime]
                    let devices: [String: [Simulator]]
                }
                let inventory = try JSONDecoder().decode(Inventory.self, from: try await xcrun(["simctl", "list", "--json"]))
                var architectures: [String: Set<String>] = [:]
                for runtime in inventory.runtimes where runtime.isAvailable {
                    guard let supported = runtime.supportedArchitectures else { continue }
                    for device in inventory.devices[runtime.identifier] ?? [] {
                        architectures[device.udid, default: []].formUnion(supported)
                    }
                }
                simulatorArchitectures = architectures
            }
            guard let devices, devices.contains(where: { device in
                device.available && platform.map { device.platform == "com.apple.platform." + $0 } != false
                    && fields["id"].map { device.identifier.caseInsensitiveCompare($0) == .orderedSame } != false
                    && fields["name"].map { device.name == $0 || ($0 == "My Mac" && device.platform == "com.apple.platform.macosx") } != false
                    && fields["arch"].map { device.supports($0, canRunIntel: canRunIntel == true, simulators: simulatorArchitectures ?? [:]) } != false
                    && fields["OS"].map { $0 == "latest" || device.operatingSystemVersion?.split(separator: " ").first.map(String.init) == $0 } != false
            }) else { throw RemoteOperationFailure("No available destination matching \(specifier).") }
        }
    }
}

extension RemoteOperation {
    var durationKey: JobDurations.Job {
        switch command {
        case .xcode(let build):
            return .direct(repository: githubRepository?.lowercased() ?? repository, directory: directory,
                           action: build.action.rawValue, options: build.durationOptions)
        case .workflow(let workflow):
            // As with builds, the branch is not part of the job. Each pull request would otherwise start unmeasured.
            return .direct(repository: workflow.repository.lowercased(), directory: "", action: "workflow",
                           options: [workflow.file, workflow.event])
        }
    }
}

extension XcodeInvocation {
    /// Keep only the selectors for the work. In particular, never persist the command or its environment.
    fileprivate var durationOptions: [String] {
        let selectors = ["--workspace=", "--project=", "--package=", "--scheme=", "--xcconfig=",
                         "--simulator-runtime=", "--simulator-device-type=", "--destination="]
        var result = selectors.compactMap { key in value(key).map { key + $0 } }
        if options.contains("--fresh-simulator") { result.append("--fresh-simulator") }
        for option in options where option.hasPrefix("--only-testing=") || option.hasPrefix("--skip-testing=") {
            result.append(String(option.dropFirst()))
        }
        let forwarded = additionalArguments
        result += RunnerWorkload.forwardedDestinations(in: forwarded).map { "-destination=" + $0 }
        let names: Set<String> = ["-configuration", "-testPlan", "-only-testing", "-skip-testing",
                                  "-only-test-configuration", "-skip-test-configuration", "-sdk", "-arch", "-test-iterations"]
        var arguments = forwarded[...]
        while let argument = arguments.popFirst() {
            if names.contains(argument), let value = arguments.popFirst() {
                result.append(argument + "=" + value)
            } else if argument.hasPrefix("-only-testing:") || argument.hasPrefix("-skip-testing:") {
                result.append(argument.replacing(":", with: "=", maxReplacements: 1))
            } else if let separator = argument.firstIndex(of: "="), names.contains(String(argument[..<separator])) {
                result.append(argument)
            }
        }
        return result.sorted()
    }
}
