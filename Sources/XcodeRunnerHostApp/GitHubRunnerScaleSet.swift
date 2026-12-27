import Foundation
import Observation
import XcodeRunnerHostProtocol
import XcodeRunnerKit
import XcodeRunnerVM

/// One repository runner's GitHub scale set. An offer remains on GitHub until the runner acquires it.
package struct GitHubRunnerScaleSet: Sendable {
    package struct Grant: Sendable {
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
            let workflowRunAttempt: Int?
            let jobId: UUID?
            let requestLabels: [String]?
            let queueTime: String?
            let scaleSetAssignTime: String?
            let runnerAssignTime: String?
            let finishTime: String?

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                workflowRunAttempt = try? values.decode(Int.self, forKey: .workflowRunAttempt)
                workflowRunId = try? values.decode(Int64.self, forKey: .workflowRunId)
                jobId = try? values.decode(UUID.self, forKey: .jobId)
                requestLabels = try? values.decode([String].self, forKey: .requestLabels)
                queueTime = try? values.decode(String.self, forKey: .queueTime)
                scaleSetAssignTime = try? values.decode(String.self, forKey: .scaleSetAssignTime)
                runnerAssignTime = try? values.decode(String.self, forKey: .runnerAssignTime)
                finishTime = try? values.decode(String.self, forKey: .finishTime)
            }

            private enum CodingKeys: String, CodingKey {
                case workflowRunId, workflowRunAttempt, jobId, requestLabels, queueTime, scaleSetAssignTime, runnerAssignTime, finishTime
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
    let id: Int
    let repository: String
    let labels: [String]
    let needsLabelRefresh: Bool
    let hasStaleRoutingLabels: Bool
    private let sessionFile: URL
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
        transport: @escaping GitHubClient.Transport = { try await URLSession.shared.data(for: $0) }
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
            let requiresNewQueue = !found.routingLabels.isSubset(of: desiredLabels)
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
                let activity: ScaleSetActivity = try await json(statisticsURL, authorization: auth, transport: transport)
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
                let saved: SavedSession
                do { saved = try JSONDecoder().decode(SavedSession.self, from: Data(contentsOf: sessionFile)) }
                catch CocoaError.fileReadNoSuchFile { throw conflict }
                guard saved.set == id else { throw conflict }
                do { try await delete(versioned(sessions.appending(path: saved.session.uuidString)), token: credentials.token, transport: transport) }
                catch GitHubError.response(status: 404, message: _) { }
                session = try await openSession()
            }
            do {
                try JSONEncoder().encode(SavedSession(set: id, session: session.sessionId)).write(to: sessionFile, options: .atomic)
            } catch {
                let original = error
                do { try await delete(versioned(sessions.appending(path: session.sessionId.uuidString)), token: credentials.token, transport: transport) }
                catch { throw HostSettingsError("\(original.localizedDescription) Could not close the new GitHub session: \(error.localizedDescription)") }
                throw original
            }
        } catch {
            guard existing == nil else { throw error }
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
        return Self(id: id, repository: grant.repository, labels: observedLabels.map(\.name).sorted(),
                    needsLabelRefresh: needsLabelRefresh, hasStaleRoutingLabels: hasStaleRoutingLabels,
                    sessionFile: sessionFile, session: session, endpoint: endpoint,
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

    private func opened(_ context: GitHubJobTimeline.Context) -> GitHubJobTimeline.Context {
        var trace = context
        trace.listener.scaleSetID = id
        trace.listener.sessionID = session.sessionId
        trace.listener.labels = labels
        trace.record(.sessionOpened) {
            $0.assignedJobs = session.statistics?.totalAssignedJobs
            $0.availableJobs = session.statistics?.totalAvailableJobs
        }
        return trace
    }

    @MainActor func listen(
        for dispatch: GitHubJobDispatch, trace context: GitHubJobTimeline.Context,
        authorize: @escaping @MainActor () async throws -> VMNetworkPolicy?
    ) async throws {
        let trace = opened(context)
        let intake = GitHubJobDispatch.Intake(set: self, trace: trace, authorize: authorize)
        defer { trace.record(.sessionStopped) }
        try await dispatch.retryRemovals(for: trace.repositoryID) { try await removeRunner($0) }
        dispatch.open(intake)
        defer { dispatch.close(intake) }
        let ended: @MainActor @Sendable () -> Bool = { intake.failure != nil || dispatch.canRefreshLabels(intake) }
        var last: Int?
        while !ended() {
            try Task.checkCancellation()
            guard let result = try await next(after: last, capacity: {
                dispatch.capacity(for: trace.repositoryID)
            }, trace: trace, ended: ended) else { continue }
            let message = result.message
            let body = message.body ?? ""
            let events = body.isEmpty ? [] : try JSONDecoder().decode([Offer].self, from: Data(body.utf8))
            // GitHub can offer work while all slots are busy. Only the assignment count requests runners.
            let available = events.filter { $0.messageType == "JobAvailable" }.compactMap(\.runnerRequestId)
            // JobAvailable can precede the statistics update that reflects acquisition.
            let outstanding = intake.acquiring
            if !available.isEmpty { intake.acquiring = true }
            var acquired = false
            if !hasStaleRoutingLabels && !available.isEmpty { acquired = try await acquire(available) }
            var statistics = message.statistics
            if statistics == nil { statistics = try await currentStatistics() }
            guard let statistics else { throw GitHubError.invalidResponse }
            try dispatch.receive(events, statistics: statistics, pollID: result.pollID, in: intake)
            // A message may omit both the assignment body and the availability count.
            // Keep earlier acquisitions visible throughout any statistics read.
            let reconciled = statistics.totalAssignedJobs > 0 || statistics.totalAvailableJobs == 0 ||
                events.contains { $0.messageType == "JobCompleted" }
            intake.acquiring = acquired || (outstanding && !reconciled)
            try await acknowledge(message.messageId)
            last = message.messageId
        }
        if let failure = intake.failure { throw failure }
    }

    @MainActor private func next(after last: Int?, capacity: @escaping @MainActor @Sendable () -> Int,
                                 trace: GitHubJobTimeline.Context,
                                 ended: @escaping @MainActor @Sendable () -> Bool) async throws -> PolledMessage? {
        let advertised = capacity()
        return try await withThrowingTaskGroup(of: PolledMessage?.self) { group in
            group.addTask { try await poll(after: last, capacity: advertised, trace: trace) }
            group.addTask {
                await Self.waitForPollChange { capacity() != advertised || ended() }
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

    private func poll(after last: Int?, capacity: Int, trace: GitHubJobTimeline.Context) async throws -> PolledMessage? {
        try await queue.perform { session in try await poll(session, after: last, capacity: capacity, trace: trace) }
    }

    private func poll(_ session: Session, after last: Int?, capacity: Int,
                      trace: GitHubJobTimeline.Context) async throws -> PolledMessage? {
        var url = session.messageQueueUrl
        if let last { url = url.appending(queryItems: [.init(name: "lastMessageId", value: String(last))]) }
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue(String(capacity), forHTTPHeaderField: "X-ScaleSetMaxCapacity")
        request.setValue("Bearer " + session.messageQueueAccessToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json; api-version=6.0-preview", forHTTPHeaderField: "Accept")
        let pollID = UUID()
        trace.record(.pollSent) {
            $0.pollID = pollID
            $0.capacity = capacity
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

    static func serverTime(_ value: String?) -> Date? {
        guard let value, !value.hasPrefix("0001-01-01") else { return nil }
        return (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(value, strategy: .iso8601))
    }

    func currentStatistics() async throws -> Statistics? {
        struct State: Decodable { let statistics: Statistics? }
        let url = Self.versioned(endpoint).appending(queryItems: [.init(name: "includeStatistics", value: "true")])
        let state: State = try await admin.perform { credentials in
            try await Self.json(url, authorization: "Bearer " + credentials.token, transport: transport)
        }
        return state.statistics
    }

    private func acquire(_ jobs: [Int64]) async throws -> Bool {
        let acquired: Listing<Int64> = try await queue.perform { session in
            return try await Self.json(Self.versioned(endpoint.appending(path: "acquirejobs")), method: "POST",
                authorization: "Bearer " + session.messageQueueAccessToken,
                body: JSONEncoder().encode(jobs), transport: transport)
        }
        return !acquired.value.isEmpty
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
        do { try FileManager.default.removeItem(at: sessionFile) } catch CocoaError.fileNoSuchFile { }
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
        try GitHubClient.checkStatus(response, data: data)
        return (data, response)
    }
}
