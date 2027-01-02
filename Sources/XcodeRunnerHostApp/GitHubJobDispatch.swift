import DistributionKit
import Foundation
import Observation
import XcodeRunnerHostProtocol
import XcodeRunnerKit
import XcodeRunnerVM

struct RunnerTarget: Codable, Equatable, Sendable {
    let name: String
    let workFolder: String
}

struct NativeOffer: Codable, Sendable {
    let service: UUID
    let workload: RunnerWorkload
    let number: Int
    let repositories: Set<Int>
}

struct NativeReport: Codable, Sendable, Equatable {
    let service: UUID
    let labels: [RunnerWorkload: [Int: Set<String>]]
}

struct NativePlan: Codable, Sendable {
    var listening: [RunnerWorkload: Set<Int>] = [:]
    var errors: [RunnerWorkload: [Int: String]] = [:]
    var withdrawn: Set<UUID> = []
    var registeredSlots: [RunnerWorkload: Set<Int>]? = [:]
}

/// Slot reports and the connection that waits for an assignment travel independently.
/// A failed delivery may release the slot without the waiting Mac ever seeing a disconnect.
@MainActor final class RunnerOffer {
    private var pending: (deadline: ContinuousClock.Instant, reply: Task<HostLinkReply, any Error>)?

    func send(_ request: HostLinkRequest, over link: HostLink.Exchange) async throws -> HostLinkReply {
        try await HostLink.within(HostLink.requestTimeout) { try await link.send(request) }
        let reply = Task { try await link.receiveJobReply() }
        pending = (HostLink.clock.now + HostLink.requestTimeout, reply)
        defer { pending = nil }
        return try await withTaskCancellationHandler {
            try await reply.value
        } onCancel: {
            reply.cancel()
        }
    }

    func reconcile(slot: Int, registered: Set<Int>?, requestedAt: ContinuousClock.Instant) {
        // Ignore older plans and allow the initial request to reach the coordinator.
        guard let pending, requestedAt >= pending.deadline, let registered, !registered.contains(slot) else { return }
        pending.reply.cancel()
    }
}

extension HostLink.Exchange {
    func receiveJobReply() async throws -> HostLinkReply {
        let message = try await receive()
        if case .runnerWithdrawn = message { throw CancellationError() }
        return message
    }
}

struct GitHubRunnerJob: Codable, Sendable {
    let id: UUID
    let repositoryID: Int
    let repository: String
    let runnerID: Int
    let jit: String
    let policy: VMNetworkPolicy?
    var privateVM: Bool?
    var swiftBatchCount: Int?
    var swiftBuild: SwiftBuildRelease?
    var developmentSigning: DevelopmentSigningIdentity?

    /// A dedicated VM host only has this reverse connection. A native Mac may also
    /// receive a job before the latest settings have reached it.
    func acknowledge(over link: HostLink.Exchange, root: URL, beforeReceipt: @Sendable () throws -> Void = {}) async throws {
        if let swiftBuild, !swiftBuild.isInstalled(in: root) {
            try await link.send(.requestSwiftBuild(id))
            let response = try await link.receiveJobReply()
            if case .refused(let message) = response { throw HostSettingsError(message) }
            guard case .swiftBuild(let archive) = response else { throw HostLinkError.unexpectedReply }
            do { try await swiftBuild.install(archive, in: root) }
            catch is CancellationError { throw CancellationError() }
            catch { throw HostSettingsError("Could not install Swift Build \(swiftBuild.version): \(error.localizedDescription)") }
        }
        try beforeReceipt()
        try await link.send(.runnerReceived(id))
        guard case .completed = try await link.receiveJobReply() else { throw HostLinkError.unexpectedReply }
    }
}

struct PublicRunnerPlan: Codable, Sendable {
    var repositories: [GitHubRepository]
    var listening: Set<Int>
    var readySlots: Set<Int>
    var registeredSlots: Set<Int>?
    var errors: [Int: String]
    let completed: Set<UUID>
    let withdrawn: Set<UUID>
    var isRestoringRepositories: Bool? = nil
}

/// One listener per repository. A reservation counts against demand during JIT creation, too.
@MainActor @Observable
final class GitHubJobDispatch {
    let workload: RunnerWorkload?
    @ObservationIgnored weak var host: HostSettingsModel?
    @ObservationIgnored weak var audit: AuditLog?
    @ObservationIgnored private var handoffResume: Task<Void, Never>?
    var runnerOrder: (() -> [UUID])?

    private let now: () -> Date

    init(workload: RunnerWorkload? = nil, now: @escaping () -> Date = { .now }) {
        self.workload = workload
        self.now = now
    }

    struct Slot: Codable, Hashable, Sendable {
        let mac: UUID
        let number: Int

        var name: String { PublicRunnerStatus.listenerName(pairing: mac, slot: number) }
    }

    struct VMAdmission: Sendable {
        let ownerID: Int?
        let policy: VMNetworkPolicy?
    }

    @MainActor @Observable final class Intake {
        let set: GitHubRunnerScaleSet
        let trace: GitHubJobTimeline.Context
        let privateVM: Bool
        let authorize: @MainActor () async throws -> VMAdmission?
        var failure: (any Error)?
        fileprivate let routingLabels: Set<String>
        fileprivate var statistics: GitHubRunnerScaleSet.Statistics? {
            didSet {
                if statistics?.totalAcquiredJobs == 0 { acquired.removeAll() }
            }
        }
        fileprivate var assigned: Int? { statistics?.totalAssignedJobs }
        fileprivate var lastPoll: UUID?
        fileprivate var pending: [Demand] = []
        var processingMessage = false
        var acquired: [Int64: Int64?] = [:]
        fileprivate var offers: [Int64: Int64] = [:]

        fileprivate func hasOffers(excluding runID: Int64?) -> Bool {
            guard let runID else {
                return !acquired.isEmpty || (statistics?.totalAvailableJobs ?? 0) > 0 || (statistics?.totalAcquiredJobs ?? 0) > 0
            }
            let available = offers.values.count { $0 == runID }
            let claimed = acquired.values.count { $0 == runID }
            return acquired.count > claimed || (statistics?.totalAvailableJobs ?? 0) > available ||
                (statistics?.totalAcquiredJobs ?? 0) > claimed
        }

        func acquiredRequests(_ requests: [Int64]) {
            for request in requests { acquired.updateValue(offers[request], forKey: request) }
        }
        @ObservationIgnored fileprivate var waitingFor: [String: String]?
        var repository: Int { trace.repositoryID }

        init(set: GitHubRunnerScaleSet, trace: GitHubJobTimeline.Context, privateVM: Bool = false,
             authorize: @escaping @MainActor () async throws -> VMAdmission?) {
            self.set = set
            self.privateVM = privateVM
            routingLabels = Set(set.labels.map { $0.lowercased() })
            self.trace = trace
            self.authorize = authorize
        }
    }

    fileprivate struct Demand {
        let id = UUID()
        let observed = ProcessInfo.processInfo.systemUptime
        let event: GitHubRunnerScaleSet.Offer?
        let time: Date
        let pollID: UUID?
        var previousDispatch: UUID?

        func matches(_ other: GitHubRunnerScaleSet.Offer) -> Bool {
            guard let event else { return false }
            return JobIdentity(event).matches(other)
        }
    }

    private struct JobIdentity: Codable {
        let jobID: UUID?
        let requestID: Int64?
        let workflowRunID: Int64?

        init(_ event: GitHubRunnerScaleSet.Offer) {
            workflowRunID = event.details?.workflowRunId
            jobID = event.details?.jobId
            requestID = event.runnerRequestId
        }

        func matches(_ other: GitHubRunnerScaleSet.Offer) -> Bool {
            if let jobID, let job = other.details?.jobId { return jobID == job }
            guard let requestID, requestID != 0 else { return false }
            return requestID == other.runnerRequestId
        }
    }

    private struct PickupRetry: Codable {
        let scaleSetID: Int?
        private(set) var macs: [UUID] = []
        var previousDispatch: UUID?

        mutating func recordFailure(on mac: UUID) {
            macs.removeAll { $0 == mac }
            macs.append(mac)
        }

        // Try every eligible Mac before returning to the least recently stalled one.
        func priority(of mac: UUID) -> Int { macs.firstIndex(of: mac) ?? -1 }
    }

    // The coordinator can restart while a remote runner still owns the job. Never save the JIT or policy.
    private struct Registration: Codable {
        let id: UUID
        let repository: Int
        let runner: Int
        let deliveredAt: Date?
        let pickedUp: JobIdentity?
        let retry: PickupRetry?
        let failedDelivery: UUID?
        let completed: Bool?
        let service: UUID?
        let privateVMOwner: Int?
        let developmentGrant: DevelopmentSigningGrant?
    }

    @MainActor private final class Reservation {
        let id: UUID
        let repository: Int
        let intake: Intake?
        let demand: Demand
        let service: UUID?
        var runner: Int?
        var privateVMOwner: Int?
        var developmentGrant: DevelopmentSigningGrant?
        var history: PickupRetry
        var pickedUp: JobIdentity?
        var workflowRunID: Int64? { pickedUp?.workflowRunID ?? demand.event?.details?.workflowRunId }
        var completed = false
        var observedFields: [String: [String: String]] = [:]
        var deliveredAt: Date?
        var delivered: Bool { deliveredAt != nil }
        var removal: Task<Void, any Error>?
        var withdrawal: String?
        var previousDispatch: UUID? { history.previousDispatch ?? demand.previousDispatch }

        init(_ intake: Intake, _ demand: Demand, service: UUID?) {
            self.service = service
            id = UUID()
            repository = intake.repository
            history = PickupRetry(scaleSetID: intake.set.id)
            self.intake = intake
            self.demand = demand
        }

        init(_ saved: Registration, now: Date) {
            service = saved.service
            id = saved.id
            repository = saved.repository
            runner = saved.runner
            privateVMOwner = saved.privateVMOwner
            developmentGrant = saved.developmentGrant
            pickedUp = saved.pickedUp
            history = saved.retry ?? PickupRetry(scaleSetID: nil)
            completed = saved.completed ?? false
            intake = nil
            demand = Demand(event: nil, time: now, pollID: nil, previousDispatch: saved.failedDelivery)
            deliveredAt = saved.deliveredAt ?? now
        }

        // GitHub can renew an unclaimed assignment between two runner reports. Measure
        // one five-minute pickup window from delivery, independent of the queue age.
        func pickupTimedOut(at now: Date) -> Bool {
            guard let deliveredAt, pickedUp == nil, !completed else { return false }
            return now.timeIntervalSince(deliveredAt) >= 5 * 60
        }

        func isLive(at time: Date) -> Bool {
            delivered && !completed && removal == nil && withdrawal == nil && !pickupTimedOut(at: time)
        }

        func record(_ event: GitHubJobTimeline.Event, slot: Slot, outcome: GitHubJobTimeline.Outcome? = nil,
                    restoredTrace: GitHubJobTimeline.Context? = nil) {
            (intake?.trace ?? restoredTrace)?.record(event) {
                demand.event?.details?.record(in: &$0)
                $0.source = demand.event == nil ? .assignmentCount : .assignment
                $0.requestedAt = demand.time
                $0.pollID = demand.pollID
                $0.runnerRequestID = demand.event?.runnerRequestId
                $0.dispatchID = id
                $0.runnerID = runner
                $0.macID = slot.mac
                if service == nil { $0.vmSlot = slot.number }
                $0.outcome = outcome
            }
        }
    }

    private struct Waiting {
        let slot: Slot
        let repositories: Set<Int>?
        let service: UUID?
        let supportsSwiftBuild: Bool
        let supportsPrivateVM: Bool
        let ready: AsyncStream<Void>.Continuation
    }

    private var waiting: [Waiting] = []
    var activeAssignmentCount: Int { active.count }

    func listening(in repository: Int) -> Bool {
        guard let intake = intakes[repository] else { return false }
        return intake.failure == nil
    }

    func hasJobDemand(excluding runID: Int64? = nil) -> Bool {
        if active.values.contains(where: { runID == nil || $0.workflowRunID != runID }) { return true }
        return intakes.values.contains { intake in
            intake.processingMessage || intake.hasOffers(excluding: runID) ||
                intake.pending.contains { runID == nil || $0.event?.details?.workflowRunId != runID }
        }
    }

    /// Count-only assignment messages can be followed by a withdrawal without a request ID.
    func refreshIdleDemand() async throws {
        for intake in intakes.values where !intake.acquired.isEmpty && !intake.processingMessage &&
            intake.statistics?.totalAcquiredJobs == nil && intake.assigned == 0 {
            let poll = intake.lastPoll
            guard let current = try await intake.set.currentStatistics() else { throw GitHubError.invalidResponse }
            guard intakes[intake.repository] === intake, !intake.processingMessage, intake.lastPoll == poll else { continue }
            if current.totalAssignedJobs == 0 && current.totalAvailableJobs == 0 && (current.totalAcquiredJobs ?? 0) == 0 {
                intake.statistics = current
                intake.offers.removeAll()
                intake.acquired.removeAll()
            }
        }
    }

    func slots(for runID: Int64, on mac: UUID) -> Set<Int> {
        Set(active.compactMap { $0.key.mac == mac && $0.value.workflowRunID == runID ? $0.key.number : nil })
    }

    func canOfferIdleWork(in repository: Int, labels: [String] = []) -> Bool {
        guard let intake = intakes[repository], intake.failure == nil, !intake.set.hasStaleRoutingLabels,
              labels.allSatisfy({ intake.routingLabels.contains($0.lowercased()) }) else { return false }
        return available(for: repository) > 0
    }
    /// Retirement already in progress no longer needs another offer from the worker slot.
    var assignedMacs: Set<UUID> { Set(active.compactMap { $0.value.removal == nil ? $0.key.mac : nil }) }
    func assignedSlots(on mac: UUID) -> Set<Int> {
        Set(active.compactMap { $0.key.mac == mac && $0.value.removal == nil ? $0.key.number : nil })
    }
    var restoredMacs: Set<UUID> { Set(active.compactMap { $0.value.intake == nil && $0.value.removal == nil ? $0.key.mac : nil }) }
    func restoredSlots(on mac: UUID) -> Set<Int> {
        Set(active.compactMap { $0.key.mac == mac && $0.value.intake == nil && $0.value.removal == nil ? $0.key.number : nil })
    }
    func hasRestoredAssignments(on mac: UUID) -> Bool { !restoredSlots(on: mac).isEmpty }

    private var active: [Slot: Reservation] = [:]
    private var intakes: [Int: Intake] = [:]
    // GitHub can renew an assignment with a different job ID. Keep one entry per
    // timed-out reservation in the scale set, even when several share a Mac.
    private var retries: [Int: [PickupRetry]] = [:]
    var errors: [Int: String] = [:]
    private var guestErrors: [Slot: (repository: Int, message: String)] = [:]
    weak var durations: JobDurations?

    private struct Registry: Codable {
        let running: [Slot: Registration]
        let retries: [Int: [PickupRetry]]?
        let removals: [Int: Set<Int>]
        let scaleSets: [Int: String]
        let labels: [UUID: [Int: Set<String>]]?
    }

    private(set) var labels: [UUID: [Int: Set<String>]] = [:]

    func updateLabels(_ reported: [Int: Set<String>], for mac: UUID) throws {
        let next = reported.isEmpty ? nil : reported.mapValues { Set($0.map { $0.lowercased() }) }
        guard labels[mac] != next else { return }
        let previous = labels[mac]
        labels[mac] = next
        do { try saveRegistrations() }
        catch { labels[mac] = previous; throw error }
    }

    func commonLabels(for repository: Int, on members: Set<UUID>) -> [String]? {
        let sets = members.compactMap { labels[$0]?[repository] }
        guard let workload, let first = sets.first else { return nil }
        var common = sets.dropFirst().reduce(first) { $0.intersection($1) }
        common.remove(PublicRunnerStatus.label)
        common.insert(workload.rawValue)
        return common.sorted()
    }

    func canRefreshLabels(_ intake: Intake) -> Bool {
        guard intake.set.needsLabelRefresh,
              !active.values.contains(where: { $0.repository == intake.repository }) else { return false }
        if intake.set.hasStaleRoutingLabels { return true }
        return intake.pending.isEmpty && intake.assigned == 0 && intake.statistics?.totalAvailableJobs == 0
    }

    func reconnect(_ mac: UUID, service: UUID) async {
        for (slot, run) in active where slot.mac == mac && run.delivered && run.service != service {
            await cleanUp(slot, run: run)
        }
    }

    private func cleanUp(_ slot: Slot, run: Reservation) async {
        do { try await remove(slot, run: run) }
        catch { FileHandle.standardError.write(Data("Runner cleanup: \(error.localizedDescription)\n".utf8)) }
    }

    private var registrations: URL?
    private var removals: [Int: Set<Int>] = [:]
    private var scaleSets: [Int: String] = [:]

    // GitHub can finish the job before the runner exits and its registration is removed.
    var idleScaleSets: [Int: String] {
        let busy = Set(active.values.map(\.repository))
        return scaleSets.filter { !busy.contains($0.key) }
    }

    func restoreIfNeeded(in root: URL) throws {
        if registrations == nil { try restore(in: root) }
    }

    func restore(in root: URL) throws {
        let file = root.appending(path: workload.map { "\($0.rawValue)-runners.json" } ?? "PublicVMRunners.json")
        let saved: Registry
        do {
            saved = try JSONDecoder().decode(Registry.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            registrations = file
            return
        }
        active = saved.running.mapValues { Reservation($0, now: now()) }
        retries = saved.retries ?? [:]
        removals = saved.removals
        scaleSets = saved.scaleSets
        labels = saved.labels ?? [:]
        registrations = file
        // Anchor the fallback deadline even if the coordinator restarts before opening the queue.
        if saved.running.values.contains(where: { $0.deliveredAt == nil }) {
            do { try saveRegistrations() }
            catch { registrations = nil; throw error }
        }
    }

    func updateScaleSetRegistration(for id: Int, name: String?) throws {
        guard scaleSets[id] != name else { return }
        var updated = scaleSets
        updated[id] = name
        let previous = retries[id]
        if name == nil { retries[id] = nil }
        do { try saveRegistrations(scaleSets: updated) }
        catch { retries[id] = previous; throw error }
        scaleSets = updated
    }

    private func saveRegistrations(scaleSets: [Int: String]? = nil) throws {
        guard let registrations else { return }
        let running = active.compactMapValues { run in
            run.runner.map { Registration(id: run.id, repository: run.repository, runner: $0, deliveredAt: run.deliveredAt,
                                          pickedUp: run.pickedUp, retry: run.history, failedDelivery: run.demand.previousDispatch,
                                          completed: run.completed, service: run.service, privateVMOwner: run.privateVMOwner,
                                          developmentGrant: run.developmentGrant) }
        }
        // Until GitHub creates the runner, a reservation has no entry in running.
        var pending = retries
        for run in active.values where run.runner == nil && !run.history.macs.isEmpty {
            pending[run.repository, default: []].append(run.history)
        }
        let registry = Registry(running: running, retries: pending, removals: removals, scaleSets: scaleSets ?? self.scaleSets,
                                labels: workload == nil ? nil : labels)
        try JSONEncoder().encode(registry).write(to: registrations, options: .atomic)
    }

    func plan(_ repositories: [GitHubRepository], for mac: UUID) -> PublicRunnerPlan {
        let runs = active.filter { $0.key.mac == mac }.values
        let offers = waiting.filter { $0.slot.mac == mac }
        let ready = offers.filter { canRunBuildService($0) }.map { $0.slot.number }
        let time = now()
        let withdrawn = withdrawals(at: time).intersection(runs.map(\.id))
        for (slot, run) in active where slot.mac == mac {
            guard withdrawn.contains(run.id) else {
                if run.withdrawal == "surplus", run.pickedUp == nil, !run.completed {
                    observe("withdrawalRescinded", run.delivered ? "delivered" : "pending",
                            run: run, slot: slot, reason: "demandChanged")
                }
                run.withdrawal = nil
                continue
            }
            let reason = run.pickupTimedOut(at: time) ? "pickupTimeout" : "surplus"
            if run.withdrawal != reason {
                run.withdrawal = reason
                observe("withdrawn", "cancelled", run: run, slot: slot, reason: reason)
            }
        }
        var issues = errors
        if ready.isEmpty, !offers.isEmpty {
            for repository in repositories where issues[repository.id] == nil {
                issues[repository.id] = host?.jobOptionsReadError ?? "Recreate this VM template to use the coordinator's Swift Build release."
            }
        }
        for (slot, failure) in guestErrors where slot.mac == mac && issues[failure.repository] == nil {
            issues[failure.repository] = failure.message
        }
        // A slot leaves the waiting list during provisioning, before the runner gets its first reply.
        let registered = Set(offers.map { $0.slot.number }).union(assignedSlots(on: mac))
        return .init(repositories: repositories, listening: Set(intakes.keys), readySlots: Set(ready),
                     registeredSlots: registered, errors: issues,
                     completed: Set(runs.filter(\.completed).map(\.id)), withdrawn: withdrawn)
    }

    func retryRemovals(for repository: Int, remove: (Int) async throws -> Void) async throws {
        guard let pending = removals[repository] else { return }
        for runner in pending {
            try await remove(runner)
            removals[repository]?.remove(runner)
        }
        if removals[repository]?.isEmpty == true { removals[repository] = nil }
        try saveRegistrations()
    }

    func open(_ intake: Intake) {
        // GitHub can replace the queue under the same name when routing labels change.
        retries[intake.repository]?.removeAll { $0.scaleSetID != intake.set.id }
        // Older registrations have no queue ID. Bind them to the first queue we
        // observe while they are still active, before a later label change replaces it.
        let legacy = active.values.filter { $0.repository == intake.repository && $0.history.scaleSetID == nil }
        if !legacy.isEmpty {
            for run in legacy { run.history = PickupRetry(scaleSetID: intake.set.id) }
            do { try saveRegistrations() }
            catch {
                for run in legacy { run.history = PickupRetry(scaleSetID: nil) }
                intake.failure = error
                return
            }
        }
        intakes[intake.repository] = intake
        errors[intake.repository] = nil
        intake.statistics = intake.set.session.statistics
        reconcileDemand(in: intake)
    }

    func close(_ intake: Intake) {
        intakes[intake.repository] = nil
    }

    // GitHub can report completion before the listener has returned its cache counts.
    func awaitingExit(repository: Int, runner: Int) -> Bool {
        active.values.contains { $0.repository == repository && $0.runner == runner && $0.delivered && $0.removal == nil }
    }

    func owns(repository: Int, runner: Int, mac: UUID) -> Bool {
        assignment(repository: repository, runner: runner, mac: mac) != nil
    }

    func servesPrivateCache(_ scope: CompilerScope, on mac: UUID, job: CompilerJobID? = nil) -> Bool {
        active.contains { slot, run in
            guard slot.mac == mac, run.repository == scope.repository, run.privateVMOwner == scope.owner,
                  run.isLive(at: now()) else { return false }
            guard let job else { return true }
            return run.runner == job.runner && slot.name == job.name
        }
    }

    func assignment(repository: Int, runner: Int, mac: UUID,
                    observedWorker: UUID? = nil) -> (id: UUID, slot: Int, developmentGrant: DevelopmentSigningGrant?)? {
        guard let (slot, job) = active.first(where: { slot, job in
            slot.mac == mac && job.repository == repository && job.runner == runner &&
                job.delivered && !job.completed && job.removal == nil
        }) else { return nil }
        // Release signing verifies the running job independently through GitHub.
        // For development signing the paired service can confirm Runner.Worker
        // even if GitHub never sent JobStarted with a runner ID.
        let activeWorker = observedWorker == job.id || job.isLive(at: now())
        return (job.id, slot.number, activeWorker ? job.developmentGrant : nil)
    }

    private func runningCount(for id: Int) -> Int {
        active.values.count { $0.repository == id && !$0.completed }
    }

    private func canRunBuildService(_ offer: Waiting) -> Bool {
        offer.supportsSwiftBuild || host?.jobOptions.map { $0.swiftBuild == nil } == true
    }

    private func canUse(_ offer: Waiting, for id: Int) -> Bool {
        guard canRunBuildService(offer) else { return false }
        if let repositories = offer.repositories, !repositories.contains(id) { return false }
        guard let intake = intakes[id] else { return true }
        guard let workload else { return !intake.privateVM || offer.supportsPrivateVM }
        guard let reported = labels[offer.slot.mac]?[id] else { return false }
        return intake.routingLabels.allSatisfy { $0 == workload.rawValue || reported.contains($0) }
    }

    private func available(for id: Int) -> Int {
        waiting.count { canUse($0, for: id) }
    }

    func needsPrivateVMListener(for repository: Int) -> Bool {
        // Keep the session through runner cleanup, even when the last VM slot is disabled.
        active.values.contains { $0.repository == repository } || removals[repository] != nil ||
            waiting.contains { $0.supportsPrivateVM && $0.repositories?.contains(repository) != false }
    }

    func capacity(for id: Int) -> Int {
        runningCount(for: id) + (intakes[id]?.set.hasStaleRoutingLabels == true ? 0 : available(for: id))
    }

    private func withdrawals(at time: Date) -> Set<UUID> {
        var withdrawn = Set<UUID>()
        var live: [Int: [Reservation]] = [:]
        for run in active.values where !run.completed {
            if run.pickupTimedOut(at: time) { withdrawn.insert(run.id) }
            else { live[run.repository, default: []].append(run) }
        }
        // Timed-out runners already count towards the surplus. Withdraw the
        // newest unclaimed reservations first if demand dropped further.
        for (repository, runs) in live {
            guard let assigned = intakes[repository]?.assigned, runs.count > assigned else { continue }
            let unused = runs.filter { $0.pickedUp == nil }.sorted {
                ($0.demand.time, $0.id.uuidString) > ($1.demand.time, $1.id.uuidString)
            }
            withdrawn.formUnion(unused.prefix(runs.count - assigned).map(\.id))
        }
        return withdrawn
    }

    // Include reservations before pickup so simultaneous arrivals can spread out across Macs.
    static func reservationsByMac(in queues: [GitHubJobDispatch]) -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for queue in queues {
            let withdrawn = queue.withdrawals(at: queue.now())
            for (slot, run) in queue.active where !run.completed && run.removal == nil && !withdrawn.contains(run.id) {
                counts[slot.mac, default: 0] += 1
            }
        }
        return counts
    }

    func receive(_ events: [GitHubRunnerScaleSet.Offer], statistics: GitHubRunnerScaleSet.Statistics,
                 pollID: UUID?, in intake: Intake, acquired: [Int64] = []) throws {
        let runs = active.values.filter { $0.repository == intake.repository }
        let now = self.now()
        // Message bodies can be truncated or repeated. Use their identities only for priority and tracking.
        for event in events where event.messageType == "JobAssigned" {
            guard !intake.pending.contains(where: { $0.matches(event) }),
                  !runs.contains(where: { $0.demand.matches(event) }) else { continue }
            let time = GitHubRunnerScaleSet.serverTime(event.details?.queueTime) ?? now
            let demand = Demand(event: event, time: time, pollID: pollID)
            intake.pending.append(demand)
            observe("assigned", "pending", intake: intake, demand: demand)
        }
        var registrationsChanged = false
        for event in events where event.messageType == "JobStarted" || event.messageType == "JobCompleted" {
            intake.pending.removeAll { $0.matches(event) }
            let run = runs.first {
                if let runner = event.runnerId, runner != 0 { return $0.runner == runner }
                return $0.pickedUp?.matches(event) == true
            }
            let slot = active.first { $0.value === run }?.key
            let started = event.messageType == "JobStarted"
            var fields = [String: String]()
            fields["githubRunID"] = event.details?.workflowRunId.map(String.init)
            fields["scaleSetJobID"] = event.details?.jobId?.uuidString
            fields["runnerID"] = event.runnerId.flatMap { $0 == 0 ? nil : String($0) }
            fields["runnerRequestID"] = event.runnerRequestId.flatMap { $0 == 0 ? nil : String($0) }
            fields["attempt"] = event.details?.workflowRunAttempt.map(String.init)
            let name = started ? "jobStarted" : "jobCompleted"
            // A request-only report can belong to an older reservation.
            let observed = fields["runnerID"] == nil ? nil : run
            let previous = observed?.observedFields[name]
            if previous == nil || fields.contains(where: { previous?[$0.key] != $0.value }) {
                observed?.observedFields[name, default: [:]].merge(fields) { _, new in new }
                fields["pollID"] = pollID?.uuidString
                fields["match"] = observed == nil ? "unresolved" : "runner"
                observe(name, started ? "running" : "completed",
                        run: observed, slot: observed == nil ? nil : slot, intake: intake, details: fields)
            }
            guard let run else { continue }
            if event.messageType == "JobStarted" {
                run.pickedUp = JobIdentity(event)
                run.withdrawal = nil
            } else {
                run.completed = true
            }
            registrationsChanged = true
        }
        if registrationsChanged { try saveRegistrations() }
        intake.offers.removeAll(keepingCapacity: true)
        for event in events {
            guard let request = event.runnerRequestId else { continue }
            if event.messageType == "JobAvailable" {
                intake.offers[request] = event.details?.workflowRunId
            } else if ["JobAssigned", "JobStarted", "JobCompleted"].contains(event.messageType) {
                intake.acquired.removeValue(forKey: request)
            }
        }
        intake.statistics = statistics
        // The message statistics predate the acquisition of offers in this message.
        intake.acquiredRequests(acquired)
        intake.lastPoll = pollID
        reconcileDemand(in: intake, pollID: pollID)
    }

    private func reconcileDemand(in intake: Intake, pollID: UUID? = nil) {
        let now = self.now()
        let missing = max(0, (intake.assigned ?? 0) - runningCount(for: intake.repository))
        if let activity = audit?.idleActivity {
            if missing > intake.pending.count || intake.hasOffers(excluding: activity.backgroundRun) {
                activity.busy(at: now)
            }
        }
        intake.pending.sort { $0.time < $1.time }
        intake.pending = Array(intake.pending.prefix(missing))
        while intake.pending.count < missing {
            intake.pending.append(Demand(event: nil, time: now, pollID: pollID))
        }
        recordWait(intake)
        // Compare all responses already queued on the coordinator before committing the free slot.
        if !waiting.isEmpty && !intake.pending.isEmpty {
            Task { schedule() }
        }
    }

    func schedule() {
        do {
            if let host, try host.isUpdatingHost() {
                if handoffResume == nil {
                    let installation = host.installation
                    handoffResume = Task { [weak self] in
                        do {
                            try await installation.waitForUpdateHandoffRelease()
                            self?.handoffResume = nil
                            self?.schedule()
                        } catch {
                            self?.handoffResume = nil
                            if let self { for intake in self.intakes.values { intake.failure = error } }
                        }
                    }
                }
                return
            }
        }
        catch {
            for intake in intakes.values { intake.failure = error }
            return
        }
        defer { for intake in intakes.values { recordWait(intake) } }
        lazy var running = host?.jobsPerMac ?? Self.reservationsByMac(in: [self])
        lazy var measurements = durations?.estimates(route: workload == nil ? .publicVM : .runner)
        while !waiting.isEmpty {
            let candidates = intakes.values.filter { intake in
                !intake.set.hasStaleRoutingLabels && intake.failure == nil && !intake.pending.isEmpty && available(for: intake.repository) > 0
            }
            guard let intake = candidates.min(by: { $0.pending[0].time < $1.pending[0].time }) else { return }
            var eligible = waiting.indices.filter { canUse(waiting[$0], for: intake.repository) }
            if let pending = retries[intake.repository], let retry = pending.first {
                var failed = Set(pending.flatMap(\.macs))
                for (slot, run) in active where run.repository == intake.repository && run.pickedUp == nil && !run.completed {
                    failed.formUnion(run.history.macs)
                    if run.pickupTimedOut(at: now()) { failed.insert(slot.mac) }
                }
                let alternatives = eligible.filter { !failed.contains(waiting[$0].slot.mac) }
                if !alternatives.isEmpty {
                    eligible = alternatives
                } else if let best = eligible.map({ retry.priority(of: waiting[$0].slot.mac) }).min() {
                    eligible.removeAll { retry.priority(of: waiting[$0].slot.mac) != best }
                }
            }
            if let order = runnerOrder?() {
                eligible.sort {
                    (order.firstIndex(of: waiting[$0].slot.mac) ?? order.count) <
                    (order.firstIndex(of: waiting[$1].slot.mac) ?? order.count)
                }
            }
            let options = waiting
            let ranking = RunnerRanking(eligible.map { options[$0].slot.mac },
                                        estimates: eligible.count > 1 ? measurements ?? .init() : .init(), jobsPerMac: running)
            let ranked = ranking.orderedIndices.map { eligible[$0] }
            guard let index = ranked.first else { return }
            let offer = waiting.remove(at: index)
            let run = Reservation(intake, intake.pending.removeFirst(), service: offer.service)
            if let retry = retries[intake.repository]?.first {
                run.history = retry
                retries[intake.repository]?.removeFirst()
                if retries[intake.repository]?.isEmpty == true { retries[intake.repository] = nil }
            }
            if audit != nil {
                let fastest = ranking.cost(offer.slot.mac)
                for candidate in options.indices {
                    let slot = options[candidate].slot
                    let rank = ranked.firstIndex(of: candidate)
                    var fields = ranking.auditFields(for: slot.mac, rank: rank ?? -1, slots: nil, xcode: nil)
                    fields["available"] = String(eligible.count { options[$0].slot.mac == slot.mac })
                    fields["capacity"] = "offered"
                    fields["labels"] = labels[slot.mac]?[intake.repository]?.sorted().joined(separator: ",")
                    fields["tieBreak"] = runnerOrder == nil ? "offerOrder" : "rotation"
                    let reason: String
                    if !canUse(options[candidate], for: intake.repository) {
                        if !canRunBuildService(options[candidate]) { reason = "swiftBuild" }
                        else { reason = options[candidate].repositories?.contains(intake.repository) == false ? "repository" : "labels" }
                    } else if rank == nil { reason = "previousPickupFailure" }
                    else if eligible.count == 1 { reason = "onlyEligible" }
                    else if ranking.cost(slot.mac) > fastest { reason = "slower" }
                    else if eligible.count(where: { ranking.cost(options[$0].slot.mac) == fastest }) > 1 {
                        reason = runnerOrder == nil ? "offerOrder" : "rotation"
                    } else { reason = "fastest" }
                    observe("candidate", candidate == index ? "selected" : "excluded", run: run, slot: slot,
                            reason: reason, details: fields)
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - run.demand.observed
                observe("reserved", "pending", run: run, slot: offer.slot,
                        details: ["queueMS": String(Int(elapsed * 1000)), "eligible": String(eligible.count),
                                  "assigned": String(intake.assigned ?? 0), "priority": "oldestDemand"])
            }
            running[offer.slot.mac, default: 0] += 1
            active[offer.slot] = run
            run.record(.slotAcquired, slot: offer.slot)
            offer.ready.yield()
        }
    }

    /// The offer lives exactly as long as the idle connection. Only the acknowledgement commits it.
    private func validateDelivery(_ id: UUID, at slot: Slot) throws {
        guard let run = active[slot], run.id == id, let intake = run.intake,
              intakes[run.repository] === intake, !withdrawals(at: now()).contains(id) else {
            throw CancellationError()
        }
    }

    func offer(_ slot: Slot, pinned: Int?, native: NativeOffer? = nil, supportsSwiftBuild: Bool = true, supportsPrivateVM: Bool = true,
               prepare: (@MainActor @Sendable (Int) async throws -> RunnerTarget)? = nil,
               withdraw: (@MainActor @Sendable () async throws -> Void)? = nil,
               deliver: @MainActor (GitHubRunnerJob) async throws -> Void) async throws -> GitHubRunnerJob {
        // A new offer on the same slot proves its previous runner exited even if the report was lost.
        if let previous = active[slot], previous.delivered || previous.removal != nil {
            try await remove(slot, run: previous)
        }
        try Task.checkCancellation()
        guard active[slot] == nil, !waiting.contains(where: { $0.slot == slot }) else { throw HostLinkError.rejected }
        guestErrors[slot] = nil
        let (stream, ready) = AsyncStream<Void>.makeStream()
        waiting.append(.init(slot: slot, repositories: native?.repositories ?? pinned.map { [$0] },
                             service: native?.service, supportsSwiftBuild: supportsSwiftBuild, supportsPrivateVM: supportsPrivateVM, ready: ready))
        schedule()
        for await _ in stream { break }
        waiting.removeAll { $0.slot == slot }
        guard let run = active[slot], let intake = run.intake else { throw CancellationError() }
        do {
            try Task.checkCancellation()
            let target: RunnerTarget
            if let prepare {
                target = try await prepare(intake.repository)
                try Task.checkCancellation()
            } else {
                target = RunnerTarget(name: slot.name, workFolder: "_work")
            }
            let job: GitHubRunnerJob
            let admission: VMAdmission?
            let signing: DevelopmentSigningGrant?
            do {
                if native != nil { _ = try await intake.authorize() }
                try Task.checkCancellation()
                let defaults = try host?.optionsForJobs()
                guard supportsSwiftBuild || defaults?.swiftBuild == nil else { throw CancellationError() }
                // A disconnect during the POST must not discard the ID needed for DELETE.
                let configuration = try await Task {
                    try await intake.set.configuration(name: target.name, workFolder: target.workFolder)
                }.value
                run.runner = configuration.runner.id
                try Task.checkCancellation()
                admission = native == nil ? try await intake.authorize() : nil
                signing = workload == .macOS
                    ? await host?.developmentGrant(for: intake.repository, named: intake.set.repository) : nil
                job = GitHubRunnerJob(id: run.id, repositoryID: intake.repository, repository: intake.set.repository,
                                      runnerID: configuration.runner.id, jit: configuration.encodedJITConfig, policy: admission?.policy,
                                      privateVM: intake.privateVM ? true : nil,
                                      swiftBatchCount: defaults?.swiftBatchCount, swiftBuild: defaults?.swiftBuild,
                                      developmentSigning: signing?.identity)
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { intake.failure = error }
                throw error
            }
            try Task.checkCancellation()
            try validateDelivery(run.id, at: slot)
            do { try saveRegistrations() }
            catch {
                intake.failure = error
                throw error
            }
            // A pre-delivery registration can be restored for cleanup without a receipt.
            // Persist private cache access only after the worker acknowledges this job.
            try await deliver(job)
            run.deliveredAt = now()
            run.developmentGrant = signing
            run.privateVMOwner = intake.privateVM ? admission?.ownerID : nil
            // The runner already owns the job. Report a failed write through the listener
            // without removing the registration saved before delivery.
            do { try saveRegistrations() }
            catch { intake.failure = error }
            observe("dispatched", "delivered", run: run, slot: slot)
            run.record(.runnerDispatched, slot: slot)
            return job
        } catch {
            let failure = error
            let cancelled = Task.isCancelled || failure is CancellationError || failure is PublicRunnerControls.Paused
            observe("delivery", cancelled ? "cancelled" : "failed", run: run, slot: slot,
                    reason: cancelled ? "withdrawn" : run.runner == nil ? "provisioningFailed" : "deliveryFailed")
            run.record(.admissionEnded, slot: slot, outcome: cancelled ? .cancelled : .failed)
            // A delayed or failed DELETE must not make a withdrawn job look like
            // a failure of the runner installation.
            var deliveryError = failure
            if cancelled, !Task.isCancelled {
                do { try await withdraw?() }
                catch { deliveryError = error }
            }
            do { try await remove(slot, run: run, failed: !cancelled && intake.failure == nil) }
            catch { throw HostSettingsError("\(deliveryError.localizedDescription) Cleanup failed: \(error.localizedDescription)") }
            throw deliveryError
        }
    }

    func finish(_ slot: Slot, id: UUID, error: String?, usage: CompilationCacheUsage? = nil) async throws {
        guard let run = active[slot], run.id == id, run.delivered else { return }
        observe("listenerExit", error == nil ? "finished" : "failed", run: run, slot: slot,
                reason: error == nil ? nil : "listenerFailed")
        run.record(.admissionEnded, slot: slot, outcome: error == nil ? .finished : .failed,
                   restoredTrace: intakes[run.repository]?.trace)
        if workload == nil, let error { guestErrors[slot] = (run.repository, error) }
        var saveError: (any Error)?
        if let usage, let runner = run.runner, let registrations {
            // The coordinator assigned this one-job registration. Never let a guest select another job.
            do {
                try ActionCacheHistory(root: registrations.deletingLastPathComponent())
                    .save(usage, repository: run.repository, runner: runner)
            } catch { saveError = error }
        }
        do { try await remove(slot, run: run, failed: error != nil) }
        catch {
            guard let saveError else { throw error }
            throw HostSettingsError("Could not save cache usage: \(saveError.localizedDescription) Cleanup failed: \(error.localizedDescription)")
        }
        if let saveError { throw HostSettingsError("Could not save cache usage: \(saveError.localizedDescription)") }
    }

    private func remove(_ slot: Slot, run: Reservation, failed: Bool = false) async throws {
        if let removal = run.removal { return try await removal.value }
        let repository = run.repository
        let timedOut = run.pickupTimedOut(at: now())
        if timedOut, run.withdrawal != "pickupTimeout" {
            observe("withdrawn", "cancelled", run: run, slot: slot, reason: "pickupTimeout")
        }
        func release() {
            active[slot] = nil
            guard !run.completed, run.pickedUp == nil, !run.history.macs.isEmpty || timedOut else { return }
            var retry = run.history
            retry.previousDispatch = run.id
            guard let original = retry.scaleSetID else { return }
            if let current = intakes[repository]?.set.id, current != original { return }
            if timedOut || failed { retry.recordFailure(on: slot.mac) }
            retries[repository, default: []].append(retry)
        }
        let removal = Task {
            if let runner = run.runner {
                do {
                    guard let intake = intakes[repository] ?? run.intake else {
                        throw HostSettingsError("Waiting for the coordinator to reconnect to repository \(repository) for cleanup.")
                    }
                    try await intake.set.removeRunner(runner)
                } catch {
                    // An unavailable repository must not keep a finished slot from serving another one.
                    release()
                    intakes[repository]?.failure = error
                    removals[repository, default: []].insert(runner)
                    let failure = error
                    do { try saveRegistrations() }
                    catch { throw HostSettingsError("\(failure.localizedDescription) Could not save cleanup: \(error.localizedDescription)") }
                    throw failure
                }
            }
            // A Mac can report its exit before GitHub reports completion. Don't provision from the old count.
            if run.delivered, !run.completed, let intake = intakes[repository], (intake.assigned ?? 0) > 0 {
                let poll = intake.lastPoll
                do {
                    let statistics = try await intake.set.currentStatistics()
                    if intake.lastPoll == poll { intake.statistics = statistics }
                } catch { intake.failure = error }
            }
            release()
            if let intake = intakes[repository] {
                if !run.delivered {
                    var demand = run.demand
                    // A failed pickup retry already returns to the retry queue with
                    // its own ancestry. That queue can serve several demands.
                    demand.previousDispatch = run.history.macs.isEmpty ? run.id : nil
                    intake.pending.insert(demand, at: 0)
                }
                reconcileDemand(in: intake)
            }
            if run.runner != nil || !run.history.macs.isEmpty { try saveRegistrations() }
        }
        run.removal = removal
        defer { run.removal = nil }
        do {
            try await removal.value
            observe("released", "succeeded", run: run, slot: slot)
        } catch {
            observe("released", "failed", run: run, slot: slot, reason: "cleanupFailed")
            errors[repository] = error.localizedDescription
            throw error
        }
    }

    // Pairing removal can commit before the service has persisted the runner cleanup.
    func discardUnpairedMacs(keeping members: Set<UUID>) {
        for mac in Set(labels.keys).union(active.keys.map(\.mac)).subtracting(members) { unpair(mac) }
    }

    func unpair(_ mac: UUID) {
        do { try updateLabels([:], for: mac) }
        catch { FileHandle.standardError.write(Data("Runner labels: \(error.localizedDescription)\n".utf8)) }
        guestErrors = guestErrors.filter { $0.key.mac != mac }
        for offer in waiting where offer.slot.mac == mac { offer.ready.finish() }
        waiting.removeAll { $0.slot.mac == mac }
        for (slot, run) in active where slot.mac == mac && run.delivered {
            Task { await cleanUp(slot, run: run) }
        }
    }
}

extension GitHubJobDispatch {
    /// Read concurrently so a disconnected Mac stops contributing capacity even when GitHub is idle.
    func transfer(
        _ slot: Slot, pinned: Int?, native: NativeOffer? = nil, supportsSwiftBuild: Bool = true, supportsPrivateVM: Bool = true,
        reply: @escaping @Sendable (HostLinkReply) async throws -> Void,
        next: @escaping @Sendable () async throws -> HostLinkRequest, paired: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        let (targets, prepared) = AsyncStream<RunnerTarget>.makeStream()
        let (receipts, received) = AsyncStream<HostLinkRequest>.makeStream()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                if native != nil {
                    guard case .nativePrepared(let target) = try await next() else { throw HostLinkError.rejected }
                    prepared.yield(target)
                }
                let request = try await next()
                received.yield(request)
                if case .requestSwiftBuild = request { received.yield(try await next()) }
            }
            group.addTask {
                let prepare: @MainActor @Sendable (Int) async throws -> RunnerTarget = { repository in
                    guard paired() else { throw HostLinkError.rejected }
                    try await reply(.prepareNative(repository))
                    return try await HostLink.within(PairedMacs.changeTimeout) {
                        var iterator = targets.makeAsyncIterator()
                        guard let target = await iterator.next() else { throw HostLinkError.unexpectedReply }
                        return target
                    }
                }
                let withdraw: @MainActor @Sendable () async throws -> Void = {
                    guard paired() else { return }
                    try await HostLink.within(HostLink.requestTimeout) { try await reply(.runnerWithdrawn) }
                }
                _ = try await self.offer(slot, pinned: pinned, native: native, supportsSwiftBuild: supportsSwiftBuild, supportsPrivateVM: supportsPrivateVM,
                                         prepare: native == nil ? nil : prepare, withdraw: withdraw) { job in
                    // A stalled send must release the registration just like a missing receipt.
                    try await HostLink.within(PairedMacs.changeTimeout) { @MainActor in
                        guard paired() else { throw HostLinkError.rejected }
                        var response = try await HostLink.within(HostLink.requestTimeout) {
                            try await reply(.runnerJob(job))
                            var iterator = receipts.makeAsyncIterator()
                            return await iterator.next()
                        }
                        if case .requestSwiftBuild(job.id) = response {
                            guard paired(), let release = job.swiftBuild, let host = self.host else { throw HostLinkError.rejected }
                            let archive: Data
                            do { archive = try release.archive(in: host.installation.hostRoot) }
                            catch {
                                try await reply(.refused("Could not read Swift Build \(release.version) on the coordinator: \(error.localizedDescription)"))
                                throw error
                            }
                            try await reply(.swiftBuild(archive))
                            var iterator = receipts.makeAsyncIterator()
                            response = await iterator.next()
                        }
                        guard case .runnerReceived(job.id) = response else { throw HostLinkError.unexpectedReply }
                        guard paired() else { throw HostLinkError.rejected }
                        try self.validateDelivery(job.id, at: slot)
                        try await reply(.completed)
                    }
                }
            }
            while let _ = try await group.next() {}
        }
    }
}

extension GitHubJobDispatch {
    private func recordWait(_ intake: Intake) {
        guard audit != nil, let demand = intake.pending.first else { intake.waitingFor = nil; return }
        let reason: String
        if intake.failure != nil { reason = "listenerFailure" }
        else if intake.set.hasStaleRoutingLabels { reason = "staleLabels" }
        else if waiting.isEmpty { reason = "noOffers" }
        else if available(for: intake.repository) == 0 { reason = "noMatchingSlots" }
        else { intake.waitingFor = nil; return }
        let snapshot = ["reason": reason, "assigned": String(intake.assigned ?? 0),
                        "demandID": demand.id.uuidString, "pending": String(intake.pending.count),
                        "offers": String(waiting.count), "eligible": String(available(for: intake.repository))]
        guard snapshot != intake.waitingFor else { return }
        intake.waitingFor = snapshot
        observe("waiting", "pending", intake: intake, demand: demand, reason: reason, details: snapshot)
    }

    private func observe(_ name: String, _ outcome: String, run: Reservation? = nil, slot: Slot? = nil,
                         intake: Intake? = nil, demand: Demand? = nil, reason: String? = nil,
                         details: [String: String] = [:]) {
        guard let audit, let repository = run?.repository ?? intake?.repository else { return }
        let listener = intake ?? run?.intake ?? intakes[repository]
        let demand = demand ?? run?.demand
        var fields = details
        fields["workload"] = workload?.rawValue ?? "publicVM"
        fields["scaleSetID"] = (listener?.set.id ?? run?.history.scaleSetID).map(String.init)
        fields["sessionID"] = listener?.set.session.sessionId.uuidString
        fields["connectionID"] = listener?.trace.connectionID.uuidString
        fields["advertisedLabels"] = listener?.set.labels.sorted().joined(separator: ",")
        if let demand, run == nil || run?.intake != nil {
            fields["demandID"] = demand.id.uuidString
            fields["source"] = demand.event == nil ? "assignmentCount" : "assignment"
            fields["requestedLabels"] = demand.event?.details?.requestLabels?.sorted().joined(separator: ",")
            fields["demandRunID"] = demand.event?.details?.workflowRunId.map(String.init)
            fields["demandJobID"] = demand.event?.details?.jobId?.uuidString
            fields["demandRequestID"] = demand.event?.runnerRequestId.flatMap { $0 == 0 ? nil : String($0) }
            fields["priorityTime"] = demand.time.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
            fields["assignmentTime"] = GitHubRunnerScaleSet.serverTime(demand.event?.details?.scaleSetAssignTime)?.ISO8601Format()
            fields["pollID"] = fields["pollID"] ?? demand.pollID?.uuidString
        }
        if let run {
            fields["dispatchID"] = run.id.uuidString
            fields["attemptID"] = run.id.uuidString
            fields["previousDispatchID"] = run.previousDispatch?.uuidString
            if run.demand.previousDispatch != run.previousDispatch {
                fields["failedDeliveryID"] = run.demand.previousDispatch?.uuidString
            }
            fields["runnerID"] = fields["runnerID"] ?? run.runner.map(String.init)
            fields["match"] = fields["match"] ?? (run.pickedUp == nil ? "unresolved" : "runner")
        }
        fields["slot"] = slot.map { String($0.number) }
        fields["macID"] = slot?.mac.uuidString
        let remote = slot.flatMap { $0.mac == host?.management.hostID ? nil : $0.mac }
        audit.record(AuditEvent(operationID: (run?.id ?? demand?.id ?? UUID()).uuidString,
                                actor: "coordinator", source: "github", mac: remote?.uuidString ?? "coordinator",
                                macName: remote.flatMap { host?.managedMacs.mac($0)?.name } ?? (remote == nil ? host?.management.name : nil),
                                repository: String(repository), category: "dispatch", event: "dispatch." + name,
                                outcome: outcome, reason: reason, details: fields))
    }
}
