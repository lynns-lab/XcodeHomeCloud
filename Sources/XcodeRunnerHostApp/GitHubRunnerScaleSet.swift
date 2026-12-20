import Foundation
import Observation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

package enum GitHubRunnerAccess: String, Codable, Sendable {
    // A peer predating the private-only check must not acknowledge a native job.
    case connect = "connectPrivate"
    case queuedJobs
    case checkConnection
    case acceptJob = "acceptPrivateJob"
    case connectPublicVM, acceptPublicVMJob
}

/// One repository runner's GitHub scale set. An offer remains on GitHub until the runner acquires it.
package struct GitHubRunnerScaleSet: Sendable {
    package struct Grant: Codable, Sendable {
        let repository: String
        let registrationToken: String
        let ownerID: Int?
        package init(repository: String, registrationToken: String, ownerID: Int? = nil) {
            self.ownerID = ownerID
            self.repository = repository
            self.registrationToken = registrationToken
        }
    }

    struct Session: Decodable, Sendable {
        let sessionId: UUID
        let messageQueueUrl: URL
        let messageQueueAccessToken: String
        let statistics: Statistics?
    }

    struct Statistics: Decodable, Sendable {
        let totalAssignedJobs: Int
        let totalAvailableJobs: Int?
    }

    struct Offer: Decodable, Sendable {
        struct Details: Decodable, Sendable {
            let workflowRunId: Int64?
            let jobId: UUID?
            let jobDisplayName: String?
            let requestLabels: [String]?
            let queueTime: String?
            let scaleSetAssignTime: String?
            let runnerAssignTime: String?
            let finishTime: String?

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                workflowRunId = try? values.decode(Int64.self, forKey: .workflowRunId)
                jobDisplayName = try? values.decode(String.self, forKey: .jobDisplayName)
                jobId = try? values.decode(UUID.self, forKey: .jobId)
                requestLabels = try? values.decode([String].self, forKey: .requestLabels)
                queueTime = try? values.decode(String.self, forKey: .queueTime)
                scaleSetAssignTime = try? values.decode(String.self, forKey: .scaleSetAssignTime)
                runnerAssignTime = try? values.decode(String.self, forKey: .runnerAssignTime)
                finishTime = try? values.decode(String.self, forKey: .finishTime)
            }

            private enum CodingKeys: String, CodingKey {
                case workflowRunId, jobId, jobDisplayName, requestLabels, queueTime, scaleSetAssignTime, runnerAssignTime, finishTime
            }

            func record(in entry: inout GitHubJobTimeline.Entry) {
                entry.workflowRunID = workflowRunId
                entry.jobID = jobId
                entry.requestedLabels = requestLabels
                entry.queueTime = GitHubRunnerScaleSet.serverTime(queueTime)
                entry.scaleSetAssignTime = GitHubRunnerScaleSet.serverTime(scaleSetAssignTime)
                entry.runnerAssignTime = GitHubRunnerScaleSet.serverTime(runnerAssignTime)
                entry.finishTime = GitHubRunnerScaleSet.serverTime(finishTime)
            }
        }

        let messageType: String
        let runnerRequestId: Int64?
        let runnerId: Int?
        let details: Details?

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            messageType = try values.decode(String.self, forKey: .messageType)
            runnerRequestId = try values.decodeIfPresent(Int64.self, forKey: .runnerRequestId)
            runnerId = try values.decodeIfPresent(Int.self, forKey: .runnerId)
            // Additional diagnostic fields must not change how the listener handles a job.
            details = try? Details(from: decoder)
        }

        private enum CodingKeys: String, CodingKey { case messageType, runnerRequestId, runnerId }
    }

    private struct AvailableJob: Decodable, Sendable {
        let runnerRequestId: Int64
        let details: Offer.Details?

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            runnerRequestId = try values.decode(Int64.self, forKey: .runnerRequestId)
            details = try? Offer.Details(from: decoder)
        }

        private enum CodingKeys: String, CodingKey { case runnerRequestId }
    }

    struct Message: Decodable, Sendable {
        let messageId: Int
        let body: String?
        let statistics: Statistics?
    }

    private struct PolledMessage: Sendable {
        let message: Message
        let pollID: UUID
    }

    private struct Label: Codable { let name: String; var type = "System" }
    private struct ScaleSet: Decodable {
        let id: Int
        let labels: [Label]

        var routingLabels: Set<String> { Set(labels.map { $0.name.lowercased() }) }
    }

    private struct ScaleSetActivity: Decodable {
        struct Counts: Decodable {
            let totalAvailableJobs, totalAcquiredJobs, totalAssignedJobs, totalRunningJobs, totalRegisteredRunners: Int
            var hasClaimsOrRunners: Bool {
                totalAcquiredJobs != 0 || totalAssignedJobs != 0 || totalRunningJobs != 0 || totalRegisteredRunners != 0
            }
        }
        let statistics: Counts
    }
    private struct Listing<Value: Decodable & Sendable>: Decodable, Sendable { let value: [Value] }
    private struct Credentials: Decodable { let url: URL; let token: String }
    private struct Definition: Encodable {
        let name: String
        let labels: [Label]
        let runnerGroupId = 1
    }
    private struct Runner: Decodable {
        let id: Int
        let runnerScaleSetId: Int?
    }
    struct JIT: Decodable {
        let encodedJITConfig: String
        let runner: Reference
        struct Reference: Decodable { let id: Int }
    }
    private let id: Int
    let labels: [String]
    let needsLabelRefresh: Bool
    private let hasStaleRoutingLabels: Bool
    private let sessionFile: URL
    private let sessionStorage: HostInstallation.Storage?
    private struct SavedSession: Codable { let set: Int; let session: UUID }
    let session: Session
    private let endpoint: URL
    private let runnersURL: URL
    private let admin: Access<Credentials>
    private let queue: Access<Session>
    private let transport: GitHubClient.Transport

    /// The service and its message queue issue independent credentials. Concurrent 401s share one renewal.
    private actor Access<Value: Sendable> {
        private var value: Value
        private var generation = 0
        private var renewal: Task<Value, any Error>?
        private let renew: @Sendable (Value) async throws -> Value

        init(_ value: Value, renew: @escaping @Sendable (Value) async throws -> Value) {
            self.value = value
            self.renew = renew
        }

        func perform<Result: Sendable>(_ operation: @Sendable (Value) async throws -> Result) async throws -> Result {
            let used = generation
            do { return try await operation(value) }
            catch GitHubError.response(status: 401, message: _) {
                let refreshed = try await refresh(rejecting: used)
                try Task.checkCancellation()
                return try await operation(refreshed)
            }
        }

        private func refresh(rejecting rejected: Int) async throws -> Value {
            guard generation == rejected else { return value }
            if let renewal { return try await renewal.value }
            let previous = value
            let task = Task { try await renew(previous) }
            renewal = task
            defer { renewal = nil }
            value = try await task.value
            generation += 1
            return value
        }
    }

    static func connect(
        grant: Grant, name: String, labels: [String], owner: String, sessionFile: URL, renewGrant: @escaping @Sendable () async throws -> Grant,
        serviceOwned: Bool = false, sessionStorage: HostInstallation.Storage? = nil, transport: @escaping GitHubClient.Transport = { try await URLSession.shared.data(for: $0) }
    ) async throws -> Self {
        let credentials = try await credentials(repository: grant.repository, registrationToken: grant.registrationToken, transport: transport)
        let sets = credentials.url.appending(path: "_apis/runtime/runnerscalesets")
        let runners = credentials.url.appending(path: "_apis/distributedtask/pools/0/agents")
        let auth = "Bearer " + credentials.token
        let definition = Definition(name: name, labels: labels.map { Label(name: $0) })
        let desiredLabels = Set(labels.map { $0.lowercased() })
        var needsLabelRefresh = false
        var hasStaleRoutingLabels = false
        var existing = try await find(name, at: sets, authorization: auth, transport: transport)
        var updatedLabels: [Label]?
        if let found = existing, found.routingLabels != desiredLabels {
            let url = versioned(sets.appending(path: String(found.id)))
            let removed = found.routingLabels.subtracting(desiredLabels)
            // Earlier public queues could also hold jobs assigned by package or release labels.
            let requiresNewQueue = (!removed.isEmpty && found.routingLabels.contains(PublicRunnerStatus.label))
                || removed.contains(where: RunnerEnvironment.requiresSelectedXcode)
            let needsReplacement: Bool
            if requiresNewQueue {
                // Even a successful PATCH would leave this set's earlier assignments in its queue.
                needsReplacement = true
            } else {
                let updated: ScaleSet = try await json(url, method: "PATCH", authorization: auth,
                    body: JSONEncoder().encode(definition), transport: transport)
                updatedLabels = updated.labels
                needsReplacement = updated.routingLabels != desiredLabels
            }
            if needsReplacement {
                let statisticsURL = url.appending(queryItems: [.init(name: "includeStatistics", value: "true")])
                var activity: ScaleSetActivity = try await json(statisticsURL, authorization: auth, transport: transport)
                if requiresNewQueue, activity.statistics.totalRegisteredRunners > 0, activity.statistics.totalRunningJobs == 0,
                   let orphan = try await findRunner(name, scaleSet: found.id, at: runners, credentials: credentials, transport: transport) {
                    // The local ownership lock outlives the worker. Its previous unused JIT registration
                    // can survive a service crash, and stale labels prevent creating another worker to reclaim it.
                    try await removeRunner(orphan.id, at: runners, token: credentials.token, transport: transport)
                    activity = try await json(statisticsURL, authorization: auth, transport: transport)
                }
                // Available offers are unclaimed. Stale routing offers cannot be drained by running them.
                if !activity.statistics.hasClaimsOrRunners && (activity.statistics.totalAvailableJobs == 0 || requiresNewQueue) {
                    try await delete(url, token: credentials.token, transport: transport)
                    existing = nil
                } else {
                    needsLabelRefresh = true
                    hasStaleRoutingLabels = requiresNewQueue
                }
            }
        }
        let scaleSet: ScaleSet
        if let existing { scaleSet = existing }
        else {
            scaleSet = try await json(versioned(sets), method: "POST", authorization: auth,
                body: JSONEncoder().encode(definition), transport: transport)
        }
        let id = scaleSet.id
        let endpoint = sets.appending(path: String(id))
        let sessions = endpoint.appending(path: "sessions")
        let body = try JSONEncoder().encode(["ownerName": owner])
        func openSession() async throws -> Session {
            try await json(versioned(sessions), method: "POST", authorization: auth, body: body, transport: transport)
        }
        let session: Session
        do {
            do { session = try await openSession() }
            catch let conflict as GitHubError {
                guard case .response(status: 409, message: _) = conflict else { throw conflict }
                try sessionStorage?.checkSelectedVolume()
                let saved: SavedSession
                do { saved = try JSONDecoder().decode(SavedSession.self, from: Data(contentsOf: sessionFile)) }
                catch CocoaError.fileReadNoSuchFile { throw conflict }
                guard saved.set == id else { throw conflict }
                do { try await delete(versioned(sessions.appending(path: saved.session.uuidString)), token: credentials.token, transport: transport) }
                catch GitHubError.response(status: 404, message: _) { }
                session = try await openSession()
            }
            do {
                try sessionStorage?.checkSelectedVolume()
                try JSONEncoder().encode(SavedSession(set: id, session: session.sessionId)).write(to: sessionFile, options: .atomic)
            } catch {
                let original = error
                do { try await delete(versioned(sessions.appending(path: session.sessionId.uuidString)), token: credentials.token, transport: transport) }
                catch { throw HostSettingsError("\(original.localizedDescription) Could not close the new GitHub session: \(error.localizedDescription)") }
                throw original
            }
        } catch {
            guard serviceOwned, existing == nil else { throw error }
            let failure = error
            do {
                try await Task {
                    try await delete(versioned(endpoint), token: credentials.token, transport: transport)
                }.value
            } catch GitHubError.response(status: 404, message: _) {
                // The set was already removed.
            } catch {
                throw HostSettingsError("\(failure.localizedDescription) Could not remove the new scale set: \(error.localizedDescription)")
            }
            throw failure
        }
        let admin = Access(credentials) { _ in
            let grant = try await renewGrant()
            return try await Self.credentials(repository: grant.repository, registrationToken: grant.registrationToken, transport: transport)
        }
        let queue = Access(session) { old in
            try await admin.perform { credentials in
                try await json(versioned(endpoint.appending(path: "sessions/" + old.sessionId.uuidString)),
                    method: "PATCH", authorization: "Bearer " + credentials.token, transport: transport)
            }
        }
        let observedLabels = existing == nil ? scaleSet.labels : updatedLabels ?? scaleSet.labels
        return Self(id: id, labels: observedLabels.map(\.name).sorted(),
                    needsLabelRefresh: needsLabelRefresh, hasStaleRoutingLabels: hasStaleRoutingLabels,
                    sessionFile: sessionFile, sessionStorage: sessionStorage, session: session, endpoint: endpoint,
                    runnersURL: runners,
                    admin: admin, queue: queue, transport: transport)
    }

    private static func credentials(repository: String, registrationToken: String, transport: GitHubClient.Transport) async throws -> Credentials {
        try await json(URL(string: "https://api.github.com/actions/runner-registration")!, method: "POST",
            authorization: "RemoteAuth " + registrationToken,
            body: JSONEncoder().encode(["url": "https://github.com/" + repository, "runner_event": "register"]), transport: transport)
    }

    private static func find(_ name: String, at sets: URL, authorization: String, transport: GitHubClient.Transport) async throws -> ScaleSet? {
        let lookup = versioned(sets).appending(queryItems: [.init(name: "name", value: name), .init(name: "runnerGroupId", value: "1")])
        let listing: Listing<ScaleSet> = try await json(lookup, authorization: authorization, transport: transport)
        return listing.value.first
    }

    /// Removes the scale set when its repository is unlinked.
    static func remove(name: String, repository: String, registrationToken: String, transport: GitHubClient.Transport) async throws {
        let credentials = try await credentials(repository: repository, registrationToken: registrationToken, transport: transport)
        let sets = credentials.url.appending(path: "_apis/runtime/runnerscalesets")
        if let set = try await find(name, at: sets, authorization: "Bearer " + credentials.token, transport: transport) {
            let endpoint = versioned(sets.appending(path: String(set.id)))
            try await delete(endpoint, token: credentials.token, transport: transport)
        }
    }

    enum GuestDemand: Sendable { case unassigned, assignmentCount, assignment }

    /// Poll throughout the job, including while the Mac is full. GitHub can withdraw an offer before a runner starts.
    @MainActor func listen(
        pool: HostExecutionPool,
        trace context: GitHubJobTimeline.Context,
        hasCapacity: @escaping @MainActor @Sendable () -> Bool,
        jobCapacity: GitHubJobCapacity? = nil,
        isolatedGuest: Bool = false,
        initialRead: @Sendable (GuestDemand) -> Void = { _ in },
        stopWhenIdle: @escaping @MainActor @Sendable () -> Bool = { false },
        workerIsRunning: @escaping @MainActor @Sendable () throws -> Bool,
        whileAuthorized: @escaping @MainActor @Sendable (GitHubRunnerAccess) async throws -> Void,
        begin: @escaping @MainActor @Sendable () async throws -> Void, finish: @escaping @MainActor @Sendable () -> Void,
        run: @escaping @MainActor @Sendable (Int32, @MainActor @Sendable (Int) -> Void, @MainActor @Sendable () -> Void) async throws -> Void
    ) async throws {
        var trace = context
        trace.listener.scaleSetID = id
        trace.listener.sessionID = session.sessionId
        trace.listener.labels = labels
        trace.record(.sessionOpened) {
            $0.assignedJobs = session.statistics?.totalAssignedJobs
            $0.availableJobs = session.statistics?.totalAvailableJobs
        }
        defer { trace.record(.sessionStopped) }
        let jobs = Jobs(pool: pool, set: self, trace: trace, isolatedGuest: isolatedGuest, workerIsRunning: workerIsRunning,
                        authorize: { try await whileAuthorized(.acceptJob) }, begin: begin, finish: finish, run: run)
        jobs.capacity = jobCapacity
        jobs.stopWhenIdle = stopWhenIdle
        try await withTaskCancellationHandler {
            do {
                if !hasStaleRoutingLabels { try await jobs.receive([], statistics: session.statistics, recovering: true) }
                initialRead(jobs.guestDemand)
                var last: Int?
                var retryUntil: ContinuousClock.Instant?
                let done = { @MainActor @Sendable in jobs.ended || (jobs.current == nil && stopWhenIdle()) }
                while !done() {
                    try Task.checkCancellation()
                    do {
                        let capacity = { @MainActor @Sendable () -> GitHubJobTimeline.Capacity in
                            if jobs.started { return .workerRunning }
                            if jobs.holdsSlot { return .holdingSlot }
                            if needsLabelRefresh { return .refreshingLabels }
                            return hasCapacity() ? .selected : .notSelected
                        }
                        guard let result = try await next(after: last, capacity: capacity, trace: trace, ended: done) else {
                            if !done() {
                                if jobs.holdsSlot {
                                    if !jobs.started, try workerIsRunning() { jobs.workerStarted() }
                                    jobs.checkPickup()
                                } else {
                                    try await whileAuthorized(.checkConnection)
                                    if needsLabelRefresh && jobs.current == nil { break }
                                }
                            }
                            retryUntil = nil
                            continue
                        }
                        if done() { break }
                        let message = result.message
                        let body = message.body ?? ""
                        let events = body.isEmpty ? [] : try JSONDecoder().decode([Offer].self, from: Data(body.utf8))
                        if jobs.holdsSlot, !jobs.started, try workerIsRunning() { jobs.workerStarted() }
                        if let assigned = message.statistics?.totalAssignedJobs { jobs.observeDemand(assigned) }
                        // A recovered assignment may be described only by an aggregate count. Launching any
                        // worker here could pick up a job that matched an unavailable Xcode or runtime.
                        if !hasStaleRoutingLabels {
                            let previous = jobs.guestDemand
                            try await jobs.receive(events, statistics: message.statistics, pollID: result.pollID)
                            if previous != jobs.guestDemand { initialRead(jobs.guestDemand) }
                        }
                        try await acknowledge(message.messageId)
                        last = message.messageId
                        retryUntil = nil
                    } catch {
                        try Task.checkCancellation()
                        guard jobs.holdsSlot, !jobs.ended else { throw error }
                        if jobs.started { throw error }
                        if (try? workerIsRunning()) == true {
                            jobs.recordWorkerObservation()
                            throw error
                        }
                        // Keep reading withdrawals while a JIT runner is starting. If the queue stays
                        // unreachable for a minute, retire the unused worker and reconnect.
                        let deadline = retryUntil ?? ContinuousClock.now.advanced(by: .seconds(60))
                        retryUntil = deadline
                        if ContinuousClock.now >= deadline {
                            await jobs.drain(cancel: true)
                            throw error
                        }
                        try await Task.sleep(for: .seconds(2))
                    }
                }
            } catch {
                // A disconnected managing account stops admissions. A listener or network failure must not kill
                // an accepted job while its runner still owns the checkout.
                // A public guest cannot be trusted to report its own exit if the control plane is lost.
                await jobs.drain(cancel: isolatedGuest || Task.isCancelled)
                if isolatedGuest, let failure = jobs.failure {
                    throw HostSettingsError("\(error.localizedDescription) \(failure.localizedDescription)")
                }
                throw error
            }
            if let failure = jobs.failure { throw failure }
        } onCancel: {
            Task { @MainActor in await jobs.drain(cancel: true) }
        }
    }

    @MainActor @Observable fileprivate final class Jobs {
        private struct Admission {
            let requestID: Int64?
            let jobID: UUID?
            let pollID: UUID?
            let requestedAt: Date
            let queuedAt: Date?
            let priorityAt: Date
            let prioritySource: String
            let candidateJobID: Int64?
        }

        let pool: HostExecutionPool
        let set: GitHubRunnerScaleSet
        let trace: GitHubJobTimeline.Context
        let isolatedGuest: Bool
        let workerIsRunning: @MainActor @Sendable () throws -> Bool
        let authorize: @MainActor @Sendable () async throws -> Void
        let begin: @MainActor @Sendable () async throws -> Void
        let finish: @MainActor @Sendable () -> Void
        let run: @MainActor @Sendable (Int32, @MainActor @Sendable (Int) -> Void, @MainActor @Sendable () -> Void) async throws -> Void
        weak var capacity: GitHubJobCapacity?
        var stopWhenIdle: @MainActor @Sendable () -> Bool = { false }
        var current: Task<Void, Never>?
        var failure: (any Error)?
        var holdsSlot = false
        var ended = false
        private var admission: Admission?
        private var guestWaiter: HostExecutionPool.WaitingJob?
        private(set) var guestDemand = GuestDemand.unassigned
        private var runnerID: Int?

        // Zero is a placeholder. Only a UUID or a nonzero request can identify the same job across messages.
        private struct JobIdentity {
            var job: UUID?
            var request: Int64?

            init(job: UUID? = nil, request: Int64? = nil) {
                self.job = job
                self.request = request == 0 ? nil : request
            }

            init(_ event: Offer) {
                self.init(job: event.details?.jobId, request: event.runnerRequestId)
            }

            var isEmpty: Bool { job == nil && request == nil }

            func matches(_ other: Self) -> Bool {
                if let job, let id = other.job { return job == id }
                return request != nil && request == other.request
            }

            func supplemented(by other: Self, sameRunner: Bool = false) -> Self {
                if sameRunner {
                    // A runner-scoped start can supply the first real request ID for its earlier assignment.
                    if let job, let id = other.job, job != id { return self }
                    if let request, let id = other.request, request != id { return self }
                } else if !matches(other) { return self }
                return Self(job: job ?? other.job, request: request ?? other.request)
            }
        }

        // A worker can pick up a different job from the one that prompted admission.
        private var pending = JobIdentity()
        // A count cannot identify the job. A matching start lets us recognize its completion
        // but must not suppress pickup checks or override a later runner-specific assignment.
        private struct ProvisionalOffer {
            var launched = false
            var matchedStarts = [JobIdentity]()
            var identified = false
            var jobsByRunner = [Int: JobIdentity]()

            mutating func update(_ identity: JobIdentity, started: Bool = false) {
                if let index = matchedStarts.firstIndex(where: identity.matches) {
                    matchedStarts[index] = matchedStarts[index].supplemented(by: identity)
                } else if started {
                    matchedStarts.append(identity)
                }
            }
        }
        private var provisionalOffer: ProvisionalOffer?
        private var canIdentifyAssignment: Bool {
            pending.isEmpty || provisionalOffer?.identified == false || (holdsSlot && provisionalOffer != nil)
        }
        private var workerJob = JobIdentity()
        private(set) var started = false
        private var wasAssigned = false
        private var pickupRead: Task<Void, Never>?
        private var needsPickupRead = false
        private var assignmentRevision = 0

        func observeDemand(_ assigned: Int) {
            // The JobAvailable message that starts this task describes demand before acquisition.
            guard current != nil, holdsSlot || wasAssigned else { return }
            if assigned == 0 { checkPickup() }
            else {
                assignmentRevision += 1
                needsPickupRead = false
            }
        }

        /// Keep a withdrawal observed during acquisition or an outstanding read until it can be verified.
        func checkPickup() {
            needsPickupRead = true
            startPickupReadIfNeeded()
        }

        private func startPickupReadIfNeeded() {
            guard needsPickupRead, holdsSlot, wasAssigned, !started, !ended, pickupRead == nil else { return }
            pickupRead = Task {
                defer { pickupRead = nil }
                var deadline = ContinuousClock.now.advanced(by: .seconds(60))
                while needsPickupRead && !Task.isCancelled && holdsSlot && !started && !ended {
                    needsPickupRead = false
                    let revision = assignmentRevision
                    do {
                        let demand = try await set.currentStatistics()
                        guard !Task.isCancelled, holdsSlot, !started, !ended else { return }
                        guard assignmentRevision == revision else {
                            deadline = .now.advanced(by: .seconds(60))
                            continue
                        }
                        if demand?.totalAssignedJobs == 0 {
                            if try workerIsRunning() { workerStarted() }
                            else { current?.cancel(); return }
                        } else if (try? workerIsRunning()) == true {
                            workerStarted()
                        }
                        deadline = .now.advanced(by: .seconds(60))
                    } catch {
                        guard !Task.isCancelled, holdsSlot, !started, !ended else { return }
                        if assignmentRevision != revision {
                            deadline = .now.advanced(by: .seconds(60))
                            continue
                        }
                        if (try? workerIsRunning()) == true { workerStarted(); return }
                        if ContinuousClock.now >= deadline { current?.cancel(); return }
                        needsPickupRead = true
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        if assignmentRevision != revision { deadline = .now.advanced(by: .seconds(60)) }
                    }
                }
            }
        }

        func workerStarted() {
            started = true
            recordWorkerObservation()
        }

        func recordWorkerObservation() {
            trace.record(.workerObserved) { $0.runnerID = runnerID }
        }

        init(pool: HostExecutionPool, set: GitHubRunnerScaleSet, trace: GitHubJobTimeline.Context, isolatedGuest: Bool,
             workerIsRunning: @escaping @MainActor @Sendable () throws -> Bool,
             authorize: @escaping @MainActor @Sendable () async throws -> Void,
             begin: @escaping @MainActor @Sendable () async throws -> Void, finish: @escaping @MainActor @Sendable () -> Void,
             run: @escaping @MainActor @Sendable (Int32, @MainActor @Sendable (Int) -> Void, @MainActor @Sendable () -> Void) async throws -> Void) {
            self.pool = pool
            self.set = set
            self.trace = trace
            self.isolatedGuest = isolatedGuest
            self.workerIsRunning = workerIsRunning
            self.authorize = authorize
            self.begin = begin
            self.finish = finish
            self.run = run
        }

        private func identifyAssignment(_ identity: JobIdentity, sameRunner: Bool) {
            guard !identity.isEmpty else { return }
            pending = identity.supplemented(by: pending)
            if !sameRunner {
                // The job is known for withdrawals, but its runner may still be unknown.
                provisionalOffer?.identified = true
                return
            }
            if let start = provisionalOffer?.matchedStarts.first(where: pending.matches) {
                workerJob = pending.supplemented(by: start)
                started = true
            }
            provisionalOffer = nil
        }

        private func assignedElsewhere(_ identity: JobIdentity) -> Bool {
            guard let provisionalOffer, let runnerID else { return false }
            return provisionalOffer.jobsByRunner.contains { id, job in id != runnerID && identity.matches(job) }
        }

        private func completes(_ job: JobIdentity, with event: Offer) -> Bool {
            let identity = JobIdentity(event)
            return job.matches(identity) && !assignedElsewhere(job.supplemented(by: identity))
        }

        private func observeAssignment(_ assignment: Offer?, statistics: Statistics?, events: [Offer]) async throws {
            let hasAssignment = assignment != nil || (statistics?.totalAssignedJobs ?? 0) > 0
            let newlyAssigned = hasAssignment && !wasAssigned
            let identity = assignment.map(JobIdentity.init) ?? JobIdentity()
            if isolatedGuest, newlyAssigned, !holdsSlot {
                if identity.isEmpty { provisionalOffer = ProvisionalOffer() }
                else { pending = identity.supplemented(by: pending) }
            }
            if provisionalOffer != nil {
                // Each ephemeral runner executes just one job. Its ID may arrive before registration.
                for event in events where ["JobAssigned", "JobStarted", "JobCompleted"].contains(event.messageType) {
                    guard let id = event.runnerId else { continue }
                    let known = provisionalOffer?.jobsByRunner[id] ?? JobIdentity()
                    provisionalOffer?.jobsByRunner[id] = known.supplemented(by: JobIdentity(event), sameRunner: true)
                }
            }
            guard hasAssignment else { return }
            wasAssigned = true
            // Until registration, a runner-specific update can identify the assignment but not displace a known one.
            if canIdentifyAssignment, let assignment, !assignedElsewhere(identity),
               assignment.runnerId == nil || assignment.runnerId == runnerID ||
                (runnerID == nil && provisionalOffer?.identified != true) {
                identifyAssignment(identity, sameRunner: runnerID != nil && assignment.runnerId == runnerID)
            }
            guard isolatedGuest, !holdsSlot, let admission else { return }

            // The assignment may describe a different job or just one of the offer's identifiers.
            let offer = JobIdentity(job: admission.jobID, request: admission.requestID)
            guard let guestWaiter,
                  newlyAssigned || pending.isEmpty || provisionalOffer?.identified == false || pending.matches(identity) else { return }
            let sameJob = identity.matches(offer)
            let reportedTime = GitHubRunnerScaleSet.serverTime(assignment?.details?.queueTime)
            let queuedAt = reportedTime ?? (sameJob && guestDemand != .assignment ? admission.queuedAt : nil)
            if newlyAssigned || queuedAt != nil {
                let time = queuedAt ?? (sameJob ? admission.requestedAt : Date())
                try await pool.markAssigned(guestWaiter, requestedAt: time)
                guestDemand = queuedAt == nil ? .assignmentCount : .assignment
            }
        }

        /// A session serves one worker. On exit a new session reads GitHub's current demand, even if
        /// individual job messages were delayed, omitted, or delivered while the worker was shutting down.
        func receive(_ events: [Offer], statistics: Statistics?, pollID: UUID? = nil, recovering: Bool = false) async throws {
            let completed = Set(events.filter { $0.messageType == "JobCompleted" }.compactMap(\.runnerRequestId))
            let completedJobs = Set(events.filter { $0.messageType == "JobCompleted" }.compactMap { $0.details?.jobId })
            func outstanding(_ id: Int64?, job: UUID?) -> Bool {
                guard let id else { return false }
                if id == 0, let job { return !completedJobs.contains(job) }
                return !completed.contains(id)
            }
            let assigned = events.filter { event in
                guard event.messageType == "JobAssigned" else { return false }
                if isolatedGuest, let job = event.details?.jobId {
                    if completedJobs.contains(job) { return false }
                    if event.runnerRequestId == nil { return true }
                }
                return outstanding(event.runnerRequestId, job: event.details?.jobId)
            }.min { age($0.details) < age($1.details) }
            if current != nil {
                try await observeAssignment(assigned, statistics: statistics, events: events)
                for event in events where event.messageType == "JobAssigned" {
                    if let id = event.runnerId, let runnerID, id != runnerID { continue }
                    let identity = JobIdentity(event)
                    pending = pending.supplemented(by: identity)
                    provisionalOffer?.update(identity)
                    let sameRunner = runnerID != nil && event.runnerId == runnerID
                    if sameRunner, provisionalOffer != nil { identifyAssignment(identity, sameRunner: true) }
                    workerJob = workerJob.supplemented(by: identity.supplemented(by: pending), sameRunner: sameRunner)
                }
                for event in events where event.messageType == "JobStarted" {
                    let identity = JobIdentity(event)
                    if let id = event.runnerId {
                        guard id == runnerID else { continue }
                    } else {
                        // A completed assignment cannot trigger admission, but may identify a start
                        // batched with its completion when recovering a session from a count alone.
                        if workerJob.isEmpty, canIdentifyAssignment, !assignedElsewhere(identity), let candidate = events.first(where: {
                            $0.messageType == "JobAssigned" && $0.runnerId == nil && identity.matches(JobIdentity($0))
                        }) {
                            identifyAssignment(JobIdentity(candidate), sameRunner: false)
                        }
                        guard (workerJob.isEmpty ? pending : workerJob).matches(identity) else { continue }
                        if let provisionalOffer {
                            // Registration precedes authorization and delivery of the JIT configuration.
                            guard provisionalOffer.launched else { continue }
                            pending = identity.supplemented(by: pending)
                            self.provisionalOffer?.update(pending, started: true)
                            continue
                        }
                    }
                    if !identity.isEmpty {
                        provisionalOffer = nil
                        workerJob = identity.supplemented(by: workerJob, sameRunner: event.runnerId != nil).supplemented(by: pending)
                    }
                    started = true
                }
                for event in events where event.messageType == "JobCompleted" {
                    if let id = event.runnerId {
                        guard id == runnerID else { continue }
                    } else {
                        // The start hook alone never authorizes retirement using the original offer.
                        let start = provisionalOffer?.matchedStarts.first { !assignedElsewhere($0) }
                        guard workerJob.matches(JobIdentity(event)) || start.map({ completes($0, with: event) }) == true else { continue }
                    }
                    started = true
                    if isolatedGuest { current?.cancel() }
                }
                let withdrawn = events.contains { $0.messageType == "JobCompleted" && completes(pending, with: $0) }
                let awaitingStart = provisionalOffer?.matchedStarts.allSatisfy(assignedElsewhere) ?? true
                if !started, workerJob.isEmpty, awaitingStart, provisionalOffer?.identified != false, withdrawn { current?.cancel() }
                else if !started, !holdsSlot, statistics?.totalAssignedJobs == 0,
                        wasAssigned || statistics?.totalAvailableJobs == 0 { current?.cancel() }
                return
            }
            if statistics.map({ $0.totalAssignedJobs > 0 }) ?? (assigned != nil) {
                try await start(assigned?.runnerRequestId, details: assigned?.details,
                                source: assigned == nil ? .assignmentCount : .assignment, pollID: pollID)
                return
            }

            let offers = events.filter { $0.messageType == "JobAvailable" && outstanding($0.runnerRequestId, job: $0.details?.jobId) }
            let oldest = offers.min { age($0.details) < age($1.details) }
            // Availability messages can be truncated or acknowledged by an earlier session.
            let missingCount = recovering && isolatedGuest && statistics != nil && statistics?.totalAvailableJobs == nil
            if (statistics?.totalAvailableJobs ?? 0) > offers.count || (recovering && statistics == nil) || missingCount {
                let first: AvailableJob?
                do {
                    let available = try await set.availableJobs().filter { outstanding($0.runnerRequestId, job: $0.details?.jobId) }
                    first = available.min { age($0.details) < age($1.details) }
                } catch {
                    try Task.checkCancellation()
                    guard oldest != nil || missingCount, !(error is CancellationError) else { throw error }
                    first = nil
                    trace.record(.availableJobsLookupFailed) {
                        $0.pollID = pollID
                        if case GitHubError.response(let status, _) = error { $0.httpStatus = status }
                    }
                }
                if let first, oldest == nil || age(first.details) < age(oldest?.details) {
                    try await start(first.runnerRequestId, details: first.details, source: .availableJobsLookup, pollID: pollID)
                    return
                }
            }
            if let oldest, let id = oldest.runnerRequestId {
                try await start(id, details: oldest.details, source: .offer, pollID: pollID)
            }
        }

        func drain(cancel: Bool) async {
            if cancel || !holdsSlot { current?.cancel() }
            await current?.value
        }

        private func runJobs(_ details: Offer.Details?) -> [GitHubQueuedJob] {
            guard let run = details?.workflowRunId else { return [] }
            return capacity?.queues[trace.repositoryID]?.filter { $0.runID == run } ?? []
        }

        private func age(_ details: Offer.Details?) -> Date {
            runJobs(details).first?.requestedAt ?? GitHubRunnerScaleSet.serverTime(details?.queueTime) ?? .distantFuture
        }

        private func start(_ id: Int64?, details: Offer.Details?, source: GitHubJobTimeline.AdmissionSource, pollID: UUID?) async throws {
            let assigned = source == .assignment || source == .assignmentCount
            pending = JobIdentity(job: details?.jobId, request: id)
            // An assigned runner can pick up a different job. Keep the evidence that caused admission.
            let turn = capacity?.takeDiscoveryTurn(for: trace.listener.name)
            let candidateID = capacity?.candidates[trace.listener.name]?.job.id
            let predicted = capacity?.takeCandidate(for: trace.listener.name, runID: details?.workflowRunId, jobName: details?.jobDisplayName)
            let jobs = runJobs(details)
            let queuedAt = GitHubRunnerScaleSet.serverTime(details?.queueTime)
            let requestedAt: Date
            let reason: String
            if let turn { (requestedAt, reason) = (turn.requestedAt, "discoveryTurn") }
            else if let job = jobs.first { (requestedAt, reason) = (job.requestedAt, "workflowRun") }
            else if let predicted { (requestedAt, reason) = (predicted.job.requestedAt, "advertisedRun") }
            else if let queuedAt { (requestedAt, reason) = (queuedAt, "queueTime") }
            else { (requestedAt, reason) = (Date(), "firstObserved") }
            // The guest may release its slot as soon as the initial read returns, before the task below runs.
            if isolatedGuest {
                guestWaiter = try await pool.enqueue(requestedAt: requestedAt, assigned: assigned)
                if assigned { guestDemand = queuedAt == nil ? .assignmentCount : .assignment }
            }
            let waiter = guestWaiter ?? predicted?.waiter ?? turn?.waiter
            admission = Admission(requestID: id, jobID: details?.jobId, pollID: pollID, requestedAt: requestedAt,
                                  queuedAt: queuedAt, priorityAt: predicted?.priorityAt ?? requestedAt, prioritySource: reason, candidateJobID: candidateID)
            wasAssigned = assigned
            trace.record(.admissionQueued) {
                details?.record(in: &$0)
                identify(&$0)
                $0.source = source
            }
            current = Task {
                let outcome: GitHubJobTimeline.Outcome
                do {
                    try await pool.withSlotDescriptor(requestedAt: requestedAt, waiting: waiter) { slot in
                        try await self.accept(id, assigned: assigned, slot: slot)
                    }
                    outcome = Task.isCancelled ? .cancelled : .finished
                } catch {
                    let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                    if !Task.isCancelled || (isolatedGuest && !cancelled) { failure = error }
                    outcome = failure == nil || error is CancellationError ? .cancelled : .failed
                }
                guestWaiter = nil
                trace.record(.admissionEnded) {
                    identify(&$0)
                    $0.outcome = outcome
                }
                ended = true
                pickupRead?.cancel()
                await pickupRead?.value
            }
        }

        private func accept(_ id: Int64?, assigned: Bool, slot: Int32) async throws {
            guestWaiter = nil
            trace.record(.slotAcquired) { identify(&$0) }
            try await authorize()
            try Task.checkCancellation()
            try await begin()
            holdsSlot = true
            defer { holdsSlot = false; finish() }
            if !(isolatedGuest ? wasAssigned : assigned), let id {
                trace.record(.githubAcquireStarted) { identify(&$0) }
                let acquired: Bool
                do { acquired = try await set.acquire(id, stopped: stopWhenIdle) }
                catch {
                    trace.record(.githubAcquireFinished) {
                        identify(&$0)
                        if case GitHubError.response(let status, _) = error { $0.httpStatus = status }
                        $0.outcome = Task.isCancelled || error is CancellationError ? .cancelled : .failed
                    }
                    throw error
                }
                trace.record(.githubAcquireFinished) {
                    identify(&$0)
                    $0.acquired = acquired
                    $0.outcome = .finished
                }
                guard acquired else { return }
                wasAssigned = true
            }
            startPickupReadIfNeeded()
            try await run(slot, { id in
                self.runnerID = id
                if let assignment = self.provisionalOffer?.jobsByRunner[id] {
                    self.identifyAssignment(assignment, sameRunner: true)
                }
            }, {
                self.provisionalOffer?.launched = true
                self.trace.record(.runnerLaunched) { self.identify(&$0) }
            })
            if !started, !Task.isCancelled, let demand = try await set.currentStatistics(), demand.totalAssignedJobs > 0 {
                throw HostSettingsError("The GitHub runner exited while a job was still awaiting pickup. See the runner log.")
            }
        }

        private func identify(_ entry: inout GitHubJobTimeline.Entry) {
            entry.requestedAt = admission?.requestedAt
            entry.queueTime = admission?.queuedAt
            entry.priorityAt = admission?.priorityAt
            entry.prioritySource = admission?.prioritySource
            entry.candidateJobID = admission?.candidateJobID
            entry.runnerRequestID = admission?.requestID
            entry.jobID = admission?.jobID
            entry.pollID = admission?.pollID
            entry.runnerID = runnerID
        }
    }

    @MainActor private func next(after last: Int?, capacity: @escaping @MainActor @Sendable () -> GitHubJobTimeline.Capacity,
                                 trace: GitHubJobTimeline.Context,
                                 ended: @escaping @MainActor @Sendable () -> Bool) async throws -> PolledMessage? {
        let advertised = capacity()
        return try await withThrowingTaskGroup(of: PolledMessage?.self) { group in
            group.addTask { try await poll(after: last, capacity: advertised, trace: trace) }
            group.addTask {
                await Self.waitForPollChange { capacity().slots != advertised.slots || ended() }
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    @MainActor private static func waitForPollChange(_ changed: @escaping @MainActor @Sendable () -> Bool) async {
        // Reissue the long poll when the slot monitor sees a slot open or fill.
        for await value in Observations(changed) where value { return }
    }

    private func poll(after last: Int?, capacity: GitHubJobTimeline.Capacity, trace: GitHubJobTimeline.Context) async throws -> PolledMessage? {
        try await queue.perform { session in try await poll(session, after: last, capacity: capacity, trace: trace) }
    }

    private func poll(_ session: Session, after last: Int?, capacity: GitHubJobTimeline.Capacity,
                      trace: GitHubJobTimeline.Context) async throws -> PolledMessage? {
        var url = session.messageQueueUrl
        if let last { url = url.appending(queryItems: [.init(name: "lastMessageId", value: String(last))]) }
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue(String(capacity.slots), forHTTPHeaderField: "X-ScaleSetMaxCapacity")
        request.setValue("Bearer " + session.messageQueueAccessToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json; api-version=6.0-preview", forHTTPHeaderField: "Accept")
        let pollID = UUID()
        trace.record(.pollSent) {
            $0.pollID = pollID
            $0.capacity = capacity.slots
            $0.capacityReason = capacity
        }
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await Self.send(request, transport: transport)
        } catch {
            trace.record(.pollInterrupted) {
                $0.pollID = pollID
                if case GitHubError.response(let code, _) = error { $0.httpStatus = code }
                $0.outcome = Task.isCancelled ? .cancelled : .failed
            }
            throw error
        }

        let receivedAt = Date()
        let status = response.statusCode
        let message: Message?
        do { message = status == 202 ? nil : try JSONDecoder().decode(Message.self, from: data) }
        catch {
            trace.record(.pollResponded) {
                $0.pollID = pollID
                $0.httpStatus = status
                $0.timestamp = receivedAt
            }
            trace.record(.messageUndecodable) {
                $0.pollID = pollID
                $0.timestamp = receivedAt
            }
            throw error
        }
        // Trace even a discarded response without decoding its body in the capacity race.
        trace.timeline.record {
            Self.pollEntries(message: message, pollID: pollID, status: status, receivedAt: receivedAt, trace: trace)
        }
        return message.map { PolledMessage(message: $0, pollID: pollID) }
    }

    private static func pollEntries(message: Message?, pollID: UUID, status: Int, receivedAt: Date,
                                    trace: GitHubJobTimeline.Context) -> [GitHubJobTimeline.Entry] {
        var entries = [trace.entry(.pollResponded) {
            $0.timestamp = receivedAt
            $0.pollID = pollID
            $0.httpStatus = status
            $0.messageID = message?.messageId
            $0.assignedJobs = message?.statistics?.totalAssignedJobs
            $0.availableJobs = message?.statistics?.totalAvailableJobs
        }]
        guard let message, let body = message.body, !body.isEmpty else { return entries }
        do {
            let events = try JSONDecoder().decode([Offer].self, from: Data(body.utf8))
            entries += events.compactMap { entry(for: $0, messageID: message.messageId, pollID: pollID, receivedAt: receivedAt, trace: trace) }
        } catch {
            entries.append(trace.entry(.messageUndecodable) {
                $0.timestamp = receivedAt
                $0.pollID = pollID
                $0.messageID = message.messageId
            })
        }
        return entries
    }

    private static func entry(for offer: Offer, messageID: Int, pollID: UUID, receivedAt: Date,
                              trace: GitHubJobTimeline.Context) -> GitHubJobTimeline.Entry? {
        let event: GitHubJobTimeline.Event
        switch offer.messageType {
        case "JobAvailable": event = .offerReceived
        case "JobAssigned": event = .assignmentReceived
        case "JobStarted": event = .jobStarted
        case "JobCompleted": event = .jobCompleted
        default: return nil
        }
        return trace.entry(event) {
            $0.timestamp = receivedAt
            $0.messageID = messageID
            $0.pollID = pollID
            $0.runnerRequestID = offer.runnerRequestId
            $0.runnerID = offer.runnerId
            offer.details?.record(in: &$0)
        }
    }

    private static func serverTime(_ value: String?) -> Date? {
        guard let value, !value.hasPrefix("0001-01-01") else { return nil }
        return (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(value, strategy: .iso8601))
    }

    private func currentStatistics() async throws -> Statistics? {
        struct State: Decodable { let statistics: Statistics? }
        let url = Self.versioned(endpoint).appending(queryItems: [.init(name: "includeStatistics", value: "true")])
        let state: State = try await admin.perform { credentials in
            try await Self.json(url, authorization: "Bearer " + credentials.token, transport: transport)
        }
        return state.statistics
    }

    private func availableJobs() async throws -> [AvailableJob] {
        return try await admin.perform { credentials in
            var request = URLRequest(url: Self.versioned(endpoint.appending(path: "acquirablejobs")))
            request.setValue("Bearer " + credentials.token, forHTTPHeaderField: "Authorization")
            let (data, response) = try await Self.send(request, transport: transport)
            if response.statusCode == 204 { return [] }
            return try JSONDecoder().decode(Listing<AvailableJob>.self, from: data).value
        }
    }

    func acquire(_ job: Int64, stopped: @MainActor @Sendable () -> Bool) async throws -> Bool {
        let jobs: Listing<Int64> = try await queue.perform { session in
            // A 401 can suspend the attempt for credential renewal. A pause takes effect before the retry.
            guard await !stopped() else { return Listing(value: []) }
            return try await Self.json(Self.versioned(endpoint.appending(path: "acquirejobs")), method: "POST",
                authorization: "Bearer " + session.messageQueueAccessToken,
                body: JSONEncoder().encode([job]), transport: transport)
        }
        return jobs.value.contains(job)
    }

    func configuration(name: String, workFolder: String) async throws -> JIT {
        let url = Self.versioned(endpoint.appending(path: "generatejitconfig"))
        let body = try JSONEncoder().encode(["name": name, "workFolder": workFolder])
        do { return try await admin.perform { credentials in try await Self.json(url, method: "POST", authorization: "Bearer " + credentials.token, body: body, transport: transport) } }
        catch GitHubError.response(status: 409, message: _) {
            // The service's ownership lock outlives its helpers. A previous process can leave an unused JIT registration.
            let orphan = try await admin.perform { credentials in
                try await Self.findRunner(name, scaleSet: id, at: runnersURL, credentials: credentials, transport: transport)
            }
            guard let orphan else {
                throw HostSettingsError("Another runner already uses the GitHub job runner name \(name).")
            }
            try await removeRunner(orphan.id)
            return try await admin.perform { credentials in try await Self.json(url, method: "POST", authorization: "Bearer " + credentials.token, body: body, transport: transport) }
        }
    }

    func removeRunner(_ id: Int) async throws {
        try await admin.perform { credentials in
            try await Self.removeRunner(id, at: runnersURL, token: credentials.token, transport: transport)
        }
    }

    private static func findRunner(_ name: String, scaleSet: Int, at runners: URL, credentials: Credentials,
                                   transport: GitHubClient.Transport) async throws -> Runner? {
        let list: Listing<Runner> = try await json(versioned(runners).appending(queryItems: [.init(name: "agentName", value: name)]),
            authorization: "Bearer " + credentials.token, transport: transport)
        return list.value.first { $0.runnerScaleSetId == scaleSet }
    }

    private static func removeRunner(_ id: Int, at runners: URL, token: String, transport: GitHubClient.Transport) async throws {
        do { try await delete(versioned(runners.appending(path: String(id))), token: token, transport: transport) }
        catch GitHubError.response(status: 404, message: _) { }
    }

    func acknowledge(_ message: Int) async throws {
        try await queue.perform { session in
            try await Self.delete(session.messageQueueUrl.appending(path: String(message)), token: session.messageQueueAccessToken, transport: transport)
        }
    }

    func close() async throws {
        do {
            try await admin.perform { credentials in
                try await Self.delete(Self.versioned(endpoint.appending(path: "sessions/" + session.sessionId.uuidString)), token: credentials.token, transport: transport)
            }
        } catch GitHubError.response(status: 404, message: _) { }
        try sessionStorage?.checkSelectedVolume()
        do { try FileManager.default.removeItem(at: sessionFile) } catch CocoaError.fileNoSuchFile { }
    }

    /// The dedicated VM service owns this set across all of its short-lived sessions.
    func removeScaleSet() async throws {
        do {
            try await admin.perform { credentials in
                try await Self.delete(Self.versioned(endpoint), token: credentials.token, transport: transport)
            }
        } catch GitHubError.response(status: 404, message: _) {}
    }

    private static func delete(_ url: URL, token: String, transport: GitHubClient.Transport) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        _ = try await Self.send(request, transport: transport)
    }

    private static func versioned(_ url: URL) -> URL {
        url.appending(queryItems: [.init(name: "api-version", value: "6.0-preview")])
    }

    private static func json<Value: Decodable>(
        _ url: URL, method: String = "GET", authorization: String, body: Data? = nil,
        transport: GitHubClient.Transport
    ) async throws -> Value {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        let (data, _) = try await send(request, transport: transport)
        return try JSONDecoder().decode(Value.self, from: data)
    }

    private static func send(_ request: URLRequest, transport: GitHubClient.Transport) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await transport(request)
        guard let response = response as? HTTPURLResponse else { throw GitHubError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw GitHubError.response(status: response.statusCode, message: HTTPURLResponse.localizedString(forStatusCode: response.statusCode))
        }
        return (data, response)
    }
}
