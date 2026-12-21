import Foundation
import Observation
import XcodeRunnerHostProtocol
import XcodeRunnerVM

struct PublicVMJob: Codable, Sendable {
    let id: UUID
    let repositoryID: Int
    let repository: String
    let runnerID: Int
    let jit: String
    let policy: VMNetworkPolicy?
}

struct PublicRunnerPlan: Codable, Sendable {
    let repositories: [GitHubRepository]
    let listening: Set<Int>
    let readySlots: Set<Int>
    let errors: [Int: String]
    let completed: Set<UUID>
    let withdrawn: Set<UUID>
}

/// One listener per repository. A reservation counts against demand during JIT creation, too.
@MainActor @Observable
final class GitHubJobDispatch {
    struct Slot: Codable, Hashable, Sendable {
        let mac: UUID
        let number: Int

        var name: String { PublicRunnerStatus.listenerName(pairing: mac, slot: number) }
    }

    @MainActor @Observable final class Intake {
        let set: GitHubRunnerScaleSet
        let trace: GitHubJobTimeline.Context
        let authorize: @MainActor () async throws -> VMNetworkPolicy?
        var failure: (any Error)?
        fileprivate var assigned: Int?
        fileprivate var lastPoll: UUID?
        fileprivate var pending: [Demand] = []
        var repository: Int { trace.repositoryID }

        init(set: GitHubRunnerScaleSet, trace: GitHubJobTimeline.Context,
             authorize: @escaping @MainActor () async throws -> VMNetworkPolicy?) {
            self.set = set
            self.trace = trace
            self.authorize = authorize
        }
    }

    fileprivate struct Demand {
        let event: GitHubRunnerScaleSet.Offer?
        let time: Date
        let pollID: UUID?

        func matches(_ other: GitHubRunnerScaleSet.Offer) -> Bool {
            if let id = event?.details?.jobId, let job = other.details?.jobId { return id == job }
            guard let request = event?.runnerRequestId, request != 0 else { return false }
            return request == other.runnerRequestId
        }
    }

    // The manager can restart while a remote runner still owns the job. Never save the JIT or policy.
    private struct Registration: Codable {
        let id: UUID
        let repository: Int
        let runner: Int
        let completed: Bool?
    }

    @MainActor private final class Reservation {
        let id: UUID
        let repository: Int
        let intake: Intake?
        let demand: Demand
        var runner: Int?
        var pickedUp: Demand?
        var completed = false
        var delivered = false
        var removal: Task<Void, any Error>?

        init(_ intake: Intake, _ demand: Demand) {
            id = UUID()
            repository = intake.repository
            self.intake = intake
            self.demand = demand
        }

        init(_ saved: Registration) {
            id = saved.id
            repository = saved.repository
            runner = saved.runner
            completed = saved.completed ?? false
            intake = nil
            demand = Demand(event: nil, time: .now, pollID: nil)
            delivered = true
        }

        func record(_ event: GitHubJobTimeline.Event, slot: Slot, outcome: GitHubJobTimeline.Outcome? = nil) {
            intake?.trace.record(event) {
                demand.event?.details?.record(in: &$0)
                $0.source = demand.event == nil ? .assignmentCount : .assignment
                $0.requestedAt = demand.time
                $0.pollID = demand.pollID
                $0.runnerRequestID = demand.event?.runnerRequestId
                $0.dispatchID = id
                $0.runnerID = runner
                $0.macID = slot.mac
                $0.vmSlot = slot.number
                $0.outcome = outcome
            }
        }
    }

    private struct Waiting {
        let slot: Slot
        let pinned: Int?
        let ready: AsyncStream<Void>.Continuation
        func accepts(_ id: Int) -> Bool { pinned == nil || pinned == id }
    }

    private var waiting: [Waiting] = []
    private var active: [Slot: Reservation] = [:]
    private var intakes: [Int: Intake] = [:]
    var errors: [Int: String] = [:]
    private var guestErrors: [Slot: (repository: Int, message: String)] = [:]
    weak var durations: JobDurations?

    private struct Registry: Codable {
        let running: [Slot: Registration]
        let removals: [Int: Set<Int>]
        let scaleSets: Set<Int>?
    }

    private var registrations: URL?
    private var removals: [Int: Set<Int>] = [:]
    private var scaleSets: Set<Int> = []

    // GitHub can finish the job before the guest exits and its runner is removed.
    var idleScaleSets: Set<Int> {
        scaleSets.subtracting(active.values.map(\.repository))
    }

    func restore(in root: URL) throws {
        let file = root.appending(path: "PublicVMRunners.json")
        do {
            let saved = try JSONDecoder().decode(Registry.self, from: Data(contentsOf: file))
            active = saved.running.mapValues(Reservation.init)
            removals = saved.removals
            scaleSets = saved.scaleSets ?? Set(saved.running.values.map(\.repository)).union(saved.removals.keys)
        } catch CocoaError.fileReadNoSuchFile {}
        registrations = file
    }

    func updateScaleSetRegistration(for id: Int, registered: Bool) throws {
        guard scaleSets.contains(id) != registered else { return }
        let updated = registered ? scaleSets.union([id]) : scaleSets.subtracting([id])
        try saveRegistrations(scaleSets: updated)
        scaleSets = updated
    }

    private func saveRegistrations(scaleSets: Set<Int>? = nil) throws {
        guard let registrations else { return }
        let running = active.compactMapValues { run in
            run.runner.map { Registration(id: run.id, repository: run.repository, runner: $0, completed: run.completed) }
        }
        let registry = Registry(running: running, removals: removals, scaleSets: scaleSets ?? self.scaleSets)
        try JSONEncoder().encode(registry).write(to: registrations, options: .atomic)
    }

    func plan(_ repositories: [GitHubRepository], for mac: UUID) -> PublicRunnerPlan {
        let runs = active.filter { $0.key.mac == mac }.values
        let ready = waiting.filter { $0.slot.mac == mac }.map { $0.slot.number }
        let withdrawn = runs.filter { run in
            guard let intake = intakes[run.repository] else { return false }
            return isSurplus(run, in: intake)
        }
        var issues = errors
        for (slot, failure) in guestErrors where slot.mac == mac && issues[failure.repository] == nil {
            issues[failure.repository] = failure.message
        }
        return .init(repositories: repositories, listening: Set(intakes.keys), readySlots: Set(ready), errors: issues,
                     completed: Set(runs.filter(\.completed).map(\.id)), withdrawn: Set(withdrawn.map(\.id)))
    }

    func retryRemovals(for repository: Int, on set: GitHubRunnerScaleSet) async throws {
        guard let pending = removals[repository] else { return }
        for runner in pending {
            try await set.removeRunner(runner)
            removals[repository]?.remove(runner)
        }
        if removals[repository]?.isEmpty == true { removals[repository] = nil }
        try saveRegistrations()
    }

    func open(_ intake: Intake) {
        intakes[intake.repository] = intake
        errors[intake.repository] = nil
        intake.assigned = intake.set.session.statistics?.totalAssignedJobs
        reconcileDemand(in: intake)
    }

    func close(_ intake: Intake) {
        intakes[intake.repository] = nil
    }

    private func runningCount(for id: Int) -> Int {
        active.values.count { $0.repository == id && !$0.completed }
    }

    func available(for id: Int) -> Int {
        waiting.count { $0.accepts(id) }
    }

    func capacity(for id: Int) -> Int {
        runningCount(for: id) + available(for: id)
    }

    // A withdrawal can leave other jobs running in the same set. Retain the oldest unused runners.
    private func isSurplus(_ run: Reservation, in intake: Intake) -> Bool {
        guard let assigned = intake.assigned, run.pickedUp == nil, !run.completed else { return false }
        let live = active.values.filter { $0.repository == intake.repository && !$0.completed }
        let unused = live.filter { $0.pickedUp == nil }.sorted {
            ($0.demand.time, $0.id.uuidString) > ($1.demand.time, $1.id.uuidString)
        }
        return unused.prefix(max(0, live.count - assigned)).contains { $0 === run }
    }

    func receive(_ events: [GitHubRunnerScaleSet.Offer], statistics: GitHubRunnerScaleSet.Statistics,
                 pollID: UUID?, in intake: Intake) throws {
        let runs = active.values.filter { $0.repository == intake.repository }
        let now = Date()
        // Message bodies can be truncated or repeated. Use their identities only for priority and tracking.
        for event in events where event.messageType == "JobAssigned" {
            guard !intake.pending.contains(where: { $0.matches(event) }),
                  !runs.contains(where: { $0.demand.matches(event) }) else { continue }
            let time = GitHubRunnerScaleSet.serverTime(event.details?.queueTime) ?? now
            intake.pending.append(Demand(event: event, time: time, pollID: pollID))
        }
        var hasCompletion = false
        for event in events where event.messageType == "JobStarted" || event.messageType == "JobCompleted" {
            intake.pending.removeAll { $0.matches(event) }
            let run = runs.first {
                if let runner = event.runnerId, runner != 0 { return $0.runner == runner }
                return $0.pickedUp?.matches(event) == true
            }
            if event.messageType == "JobStarted" {
                run?.pickedUp = Demand(event: event, time: now, pollID: pollID)
            } else if let run {
                run.completed = true
                hasCompletion = true
            }
        }
        if hasCompletion { try saveRegistrations() }
        intake.assigned = statistics.totalAssignedJobs
        intake.lastPoll = pollID
        reconcileDemand(in: intake, pollID: pollID)
    }

    private func reconcileDemand(in intake: Intake, pollID: UUID? = nil) {
        let now = Date()
        let missing = max(0, (intake.assigned ?? 0) - runningCount(for: intake.repository))
        intake.pending.sort { $0.time < $1.time }
        intake.pending = Array(intake.pending.prefix(missing))
        while intake.pending.count < missing {
            intake.pending.append(Demand(event: nil, time: now, pollID: pollID))
        }
        // Compare all responses already queued on the manager before committing the free slot.
        if !waiting.isEmpty && !intake.pending.isEmpty {
            Task { schedule() }
        }
    }

    private func schedule() {
        while !waiting.isEmpty {
            let candidates = intakes.values.filter { intake in
                intake.failure == nil && !intake.pending.isEmpty && available(for: intake.repository) > 0
            }
            guard let intake = candidates.min(by: { $0.pending[0].time < $1.pending[0].time }) else { return }
            let eligible = waiting.indices.filter { waiting[$0].accepts(intake.repository) }
            let times = eligible.count > 1 ? durations?.estimates(route: .publicVM).ratios ?? [:] : [:]
            let fastest = eligible.compactMap { times[waiting[$0].slot.mac] }.min() ?? 0
            guard let index = eligible.min(by: {
                (times[waiting[$0].slot.mac] ?? fastest) < (times[waiting[$1].slot.mac] ?? fastest)
            }) else { return }
            let offer = waiting.remove(at: index)
            let run = Reservation(intake, intake.pending.removeFirst())
            active[offer.slot] = run
            run.record(.slotAcquired, slot: offer.slot)
            offer.ready.yield()
        }
    }

    /// The offer lives exactly as long as the idle connection. Only the acknowledgement commits it.
    func offer(_ slot: Slot, pinned: Int?, deliver: @MainActor (PublicVMJob) async throws -> Void) async throws -> PublicVMJob {
        // A fresh preflight on the same slot proves its last guest is gone even if its report was lost.
        if let previous = active[slot], previous.delivered || previous.removal != nil {
            try await remove(slot, run: previous)
        }
        try Task.checkCancellation()
        guard active[slot] == nil, !waiting.contains(where: { $0.slot == slot }) else { throw HostLinkError.rejected }
        guestErrors[slot] = nil
        let (stream, ready) = AsyncStream<Void>.makeStream()
        waiting.append(.init(slot: slot, pinned: pinned, ready: ready))
        schedule()
        for await _ in stream { break }
        waiting.removeAll { $0.slot == slot }
        guard let run = active[slot], let intake = run.intake else { throw CancellationError() }
        do {
            try Task.checkCancellation()
            let job: PublicVMJob
            do {
                // A disconnect during the POST must not discard the ID needed for DELETE.
                let configuration = try await Task {
                    try await intake.set.configuration(name: slot.name, workFolder: "_work")
                }.value
                run.runner = configuration.runner.id
                try Task.checkCancellation()
                let policy = try await intake.authorize()
                job = PublicVMJob(id: run.id, repositoryID: intake.repository, repository: intake.set.repository,
                                  runnerID: configuration.runner.id, jit: configuration.encodedJITConfig, policy: policy)
            } catch {
                if !Task.isCancelled { intake.failure = error }
                throw error
            }
            try Task.checkCancellation()
            guard intakes[intake.repository] === intake, !isSurplus(run, in: intake) else {
                throw CancellationError()
            }
            do { try saveRegistrations() }
            catch {
                intake.failure = error
                throw error
            }
            try await deliver(job)
            run.delivered = true
            run.record(.runnerDispatched, slot: slot)
            return job
        } catch {
            let failure = error
            run.record(.admissionEnded, slot: slot, outcome: Task.isCancelled ? .cancelled : .failed)
            do { try await remove(slot, run: run) }
            catch { throw HostSettingsError("\(failure.localizedDescription) Cleanup failed: \(error.localizedDescription)") }
            throw failure
        }
    }

    func finish(_ slot: Slot, id: UUID, error: String?) async throws {
        guard let run = active[slot], run.id == id, run.delivered else { return }
        run.record(.admissionEnded, slot: slot, outcome: error == nil ? .finished : .failed)
        if let error { guestErrors[slot] = (run.repository, error) }
        try await remove(slot, run: run)
    }

    private func remove(_ slot: Slot, run: Reservation) async throws {
        if let removal = run.removal { return try await removal.value }
        let repository = run.repository
        let removal = Task {
            if let runner = run.runner {
                do {
                    guard let intake = intakes[repository] ?? run.intake else {
                        throw HostSettingsError("Waiting for the manager to reconnect to repository \(repository) for cleanup.")
                    }
                    try await intake.set.removeRunner(runner)
                } catch {
                    // An unavailable repository must not keep a finished slot from serving another one.
                    active[slot] = nil
                    intakes[repository]?.failure = error
                    removals[repository, default: []].insert(runner)
                    let failure = error
                    do { try saveRegistrations() }
                    catch { throw HostSettingsError("\(failure.localizedDescription) Could not save cleanup: \(error.localizedDescription)") }
                    throw failure
                }
            }
            // A VM can report its exit before GitHub reports completion. Don't provision from the old count.
            if run.delivered, !run.completed, let intake = intakes[repository], (intake.assigned ?? 0) > 0 {
                let poll = intake.lastPoll
                do {
                    let statistics = try await intake.set.currentStatistics()
                    if intake.lastPoll == poll { intake.assigned = statistics?.totalAssignedJobs }
                } catch { intake.failure = error }
            }
            active[slot] = nil
            if let intake = intakes[repository] {
                if !run.delivered { intake.pending.insert(run.demand, at: 0) }
                reconcileDemand(in: intake)
            }
            if run.runner != nil { try saveRegistrations() }
        }
        run.removal = removal
        defer { run.removal = nil }
        do { try await removal.value }
        catch {
            errors[repository] = error.localizedDescription
            throw error
        }
    }

    func unpair(_ mac: UUID) {
        guestErrors = guestErrors.filter { $0.key.mac != mac }
        for offer in waiting where offer.slot.mac == mac { offer.ready.finish() }
        waiting.removeAll { $0.slot.mac == mac }
        for (slot, run) in active where slot.mac == mac && run.delivered {
            Task {
                do { try await remove(slot, run: run) }
                catch { FileHandle.standardError.write(Data("Runner cleanup: \(error.localizedDescription)\n".utf8)) }
            }
        }
    }
}

extension GitHubJobDispatch {
    /// Read concurrently so a disconnected guest stops contributing capacity even when GitHub is idle.
    func transfer(
        _ slot: Slot, pinned: Int?, reply: @escaping @Sendable (HostLinkReply) async throws -> Void,
        next: @escaping @Sendable () async throws -> HostLinkRequest, paired: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        let (receipts, received) = AsyncStream<UUID>.makeStream()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                guard case .publicVMReceived(let id) = try await next() else { throw HostLinkError.unexpectedReply }
                received.yield(id)
            }
            group.addTask {
                _ = try await self.offer(slot, pinned: pinned) { job in
                    guard paired() else { throw HostLinkError.rejected }
                    try await reply(.publicVMJob(job))
                    try await HostLink.within(HostLink.requestTimeout) {
                        var iterator = receipts.makeAsyncIterator()
                        guard await iterator.next() == job.id else { throw HostLinkError.unexpectedReply }
                    }
                    guard paired() else { throw HostLinkError.rejected }
                    try await reply(.completed)
                }
            }
            while let _ = try await group.next() {}
        }
    }
}
