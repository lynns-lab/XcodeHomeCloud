import DistributionKit
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerVM

/// This object never crosses the host link. One dispatch authorizes exactly one coordinator task.
@MainActor
final class KeyJobs {
    private let perform: @MainActor @Sendable (KeyRequest, UUID, HostSettingsModel) async throws -> HostLinkReply

    init(perform: @escaping @MainActor @Sendable (KeyRequest, UUID, HostSettingsModel) async throws -> HostLinkReply = { request, client, host in
        switch request {
        case .keys(let action): .releaseKeys(try await host.manageReleaseKeys(action, from: client))
        case .distribution(let action): .distribution(try await host.distribution.answer(action, from: client, settings: host))
        }
    }) {
        self.perform = perform
    }

    @MainActor final class Job {
        let access: KeyAccess
        let client: UUID?
        var status: KeyJobStatus
        var receipt: GitHubClient.AuthorizationRun?
        var failure: (any Error)?
        var verify: (@MainActor @Sendable () async throws -> Void)?
        var heartbeat = 0
        var claimed = false
        var finished = false
        var success = false

        init(_ access: KeyAccess, client: UUID?) {
            self.access = access
            self.client = client
            status = KeyJobStatus(id: UUID(), grant: access.grant)
        }
    }

    private enum RequestState {
        case preparing(Task<Void, Never>?)
        /// The cancellation reply was sent; preparation still owns its cleanup.
        case cancellationDelivered(Task<Void, Never>)
        case completed(HostLinkReply, at: ContinuousClock.Instant)
        case delivered(HostLinkReply, at: ContinuousClock.Instant)

        var result: HostLinkReply? {
            switch self { case .preparing, .cancellationDelivered: nil; case .completed(let result, _), .delivered(let result, _): result }
        }
        var completedAt: ContinuousClock.Instant? {
            switch self { case .preparing, .cancellationDelivered: nil; case .completed(_, let at), .delivered(_, let at): at }
        }
    }

    @MainActor private final class Request {
        let client: UUID
        let requiresAdministrator: Bool
        var state: RequestState = .preparing(nil)

        init(client: UUID, requiresAdministrator: Bool) {
            self.client = client
            self.requiresAdministrator = requiresAdministrator
        }
    }

    private enum Receipt {
        case none
        case result(Request)
        case cancellation(Request)
    }

    private var requests: [UUID: Request] = [:]
    private typealias Response = (reply: HostLinkReply, receipt: Receipt)

    private func discardExpiredRequests() {
        let now = HostLink.clock.now
        requests = requests.filter { $0.value.state.completedAt.map { now < $0.advanced(by: .seconds(900)) } ?? true }
    }

    func reply(_ id: UUID, request: KeyRequest?, client: UUID, on host: HostSettingsModel,
               send: @Sendable (HostLinkReply) async throws -> Void) async throws {
        try await deliver(response(id, request: request, client: client, on: host), id: id, client: client, send: send)
    }

    private func response(_ id: UUID, request: KeyRequest?, client: UUID, on host: HostSettingsModel) -> Response {
        guard host.authorizesClient(client) else { return (.refused("Client pairing changed."), .none) }
        discardExpiredRequests()
        if let current = requests[id] {
            guard current.client == client else { return (.refused("Request belongs to another Mac."), .none) }
            if current.requiresAdministrator {
                do { try host.requireAdmin(client) }
                catch { return (.refused(error.localizedDescription), .none) }
            }
            if let result = current.state.result { return (result, .result(current)) }
            return (.pendingKeyRequest(id), .none)
        }
        guard let request else { return (.refused("Request expired. Refresh Runs before trying again."), .none) }
        do {
            guard try !host.isUpdatingHost() else { return (.refused("The coordinator is being updated. Retry when it returns."), .none) }
        } catch { return (.refused(error.localizedDescription), .none) }
        let requiresAdministrator: Bool = switch request {
        case .keys, .distribution(.save), .distribution(.remove): true
        default: false
        }
        let current = Request(client: client, requiresAdministrator: requiresAdministrator)
        requests[id] = current
        let task = Task {
            let result: HostLinkReply
            do { result = try await perform(request, client, host) }
            catch { result = .refused(error.localizedDescription) }
            let at = HostLink.clock.now
            if case .cancellationDelivered = current.state { current.state = .delivered(result, at: at) }
            else { current.state = .completed(result, at: at) }
        }
        switch request {
        case .distribution(.prepare), .distribution(.start): current.state = .preparing(task)
        default: break
        }
        return (.pendingKeyRequest(id), .none)
    }

    func cancelPreparation(_ id: UUID, client: UUID, on host: HostSettingsModel,
                           send: @Sendable (HostLinkReply) async throws -> Void) async throws {
        let response: Response
        if host.authorizesClient(client), let request = requests[id], request.client == client, !request.requiresAdministrator {
            switch request.state {
            case .completed(let result, _), .delivered(let result, _): response = (result, .result(request))
            case .preparing(let task?), .cancellationDelivered(let task):
                task.cancel()
                response = (.pendingKeyRequest(id), .cancellation(request))
            case .preparing(nil): response = (.refused("Check Runs before cancelling this operation."), .none)
            }
        } else { response = (.refused("Check the coordinator and refresh Runs."), .none) }
        try await deliver(response, id: id, client: client, send: send)
    }

    private func deliver(_ response: Response, id: UUID, client: UUID,
                         send: @Sendable (HostLinkReply) async throws -> Void) async throws {
        try await send(response.reply)
        let owner: Request
        switch response.receipt {
        case .none: return
        case .result(let request), .cancellation(let request): owner = request
        }
        guard let current = requests[id], current === owner, current.client == client else { return }
        switch current.state {
        case .completed(let result, let at): current.state = .delivered(result, at: at)
        case .preparing(let task?):
            if case .cancellation = response.receipt { current.state = .cancellationDelivered(task) }
        case .preparing(nil), .cancellationDelivered, .delivered: break
        }
    }

    private var jobs: [UUID: Job] = [:]
    var activeCount: Int { jobs.count }
    var pendingRequestCount: Int {
        discardExpiredRequests()
        return requests.values.count { if case .delivered = $0.state { false } else { true } }
    }

    func statuses(for client: UUID?) -> [KeyJobStatus] {
        jobs.values.filter { $0.client == client || $0.client == nil }.map {
            var status = $0.status
            status.canCancel = $0.client != nil && $0.verify == nil
            return status
        }
    }

    func cancel(_ id: UUID, from client: UUID) throws {
        guard let job = jobs[id], job.client == client, job.verify == nil else { throw HostLinkError.rejected }
        job.failure = CancellationError()
    }

    func begin(_ access: KeyAccess, on host: HostSettingsModel, client: UUID?,
               validate: @MainActor () async throws -> Void) async throws -> Job {
        guard try !host.isUpdatingHost() else { throw HostSettingsError("The coordinator is being updated. Retry when it returns.") }
        let job = Job(access, client: client)
        let id = job.status.id
        jobs[id] = job
        do {
            let grant = access.grant
            try Task.checkCancellation()
            // A local cancellation still needs the dispatch receipt to retire the pending workflow.
            let receipt = try await Task { try await host.github.dispatch(grant, requestID: id) }.value
            job.receipt = receipt
            job.status.run = URL(string: "https://github.com/\(grant.repository.fullName)/actions/runs/\(receipt.id)")
            job.status.state = "Waiting for the GitHub Actions job"
            var nextPoll = Date()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3600))
            while job.verify == nil {
                try Task.checkCancellation()
                if let failure = job.failure { throw failure }
                guard ContinuousClock.now < deadline, host.isRunning else {
                    throw HostSettingsError("Authorization timed out or the coordinator stopped. Retry the request.")
                }
                if !job.claimed && nextPoll <= Date() {
                    try await validate()
                    let state = try await host.github.authorizationState(receipt, repository: grant.repository)
                    if state == "completed" { throw HostSettingsError("The authorization workflow ended. Check its run on GitHub.") }
                    if state == "waiting" { job.status.state = "Waiting for approval on GitHub" }
                    nextPoll = Date().addingTimeInterval(15)
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            try await validate()
            return job
        } catch let failure {
            finish(job, on: host)
            if let receipt = job.receipt, !job.claimed {
                do {
                    try await Task { try await host.github.cancelAuthorization(receipt, grant: access.grant) }.value
                } catch {
                    var event = host.auditEvent("keys.cancelWorkflow", category: "signing", requester: client, outcome: "failed")
                    event.repository = String(access.grant.repository.id)
                    event.details["githubRunID"] = String(receipt.id)
                    event.restricted = true
                    host.audit.record(event)
                    throw HostSettingsError("\(failure.localizedDescription) Could not cancel GitHub run \(receipt.id). \(error.localizedDescription)")
                }
            }
            throw failure
        }
    }

    func finish(_ job: Job, on host: HostSettingsModel) {
        job.finished = true
        job.verify = nil
        jobs[job.status.id] = nil
        var event = host.auditEvent("keys.authorization", category: "signing", requester: job.client,
                                    outcome: job.success ? "succeeded" : "failed")
        event.operationID = job.status.id.uuidString
        event.repository = String(job.status.repository)
        event.details = ["operation": job.status.operation, "keys": job.access.keys.map { $0.id.uuidString }.joined(separator: ","),
                         "phase": job.status.state, "actorID": String(job.access.grant.user?.id ?? 0)]
        event.details["githubRunID"] = job.receipt.map { String($0.id) }
        if job.client == nil { event.actor = "system"; event.source = "system" }
        event.restricted = true
        host.audit.record(event)
    }

    func check(_ job: Job) async throws {
        try Task.checkCancellation()
        if let failure = job.failure { throw failure }
        guard jobs[job.status.id] === job, let verify = job.verify else { throw HostLinkError.rejected }
        let previous = job.heartbeat
        try await verify()
        while job.heartbeat == previous && job.failure == nil && !job.finished {
            try await Task.sleep(for: .milliseconds(100))
        }
        if let failure = job.failure { throw failure }
        guard !job.finished else { throw HostLinkError.rejected }
        try Task.checkCancellation()
    }

    func connect(_ id: UUID, repository: GitHubRepository, host: HostSettingsModel, runner: Int, audit: SigningAudit,
                 send: @escaping ReleaseSigning.Send, receive: @escaping ReleaseSigning.Receive,
                 assignment: @escaping @MainActor @Sendable () throws -> Void) async throws {
        guard let job = jobs[id], !job.claimed, job.access.grant.repository == repository else { throw HostLinkError.rejected }
        // A fast runner may connect while the dispatch receipt is still in flight.
        while job.receipt == nil && !job.finished { try await Task.sleep(for: .milliseconds(100)) }
        guard !job.claimed, !job.finished, let receipt = job.receipt else { throw HostLinkError.rejected }
        var ownsJob = false
        do {
            var proof: ReleaseClaims?
            while !job.finished {
                try assignment()
                if let failure = job.failure { throw failure }
                if (proof?.exp ?? 0) < Date().timeIntervalSince1970 + 45 {
                    let claims = try await ReleaseSigning.proof(for: id.uuidString, send: send, receive: receive)
                    let verify: @MainActor @Sendable () async throws -> Void = {
                        try assignment()
                        try await host.github.checkSigningRun(claims, repository: repository, runner: runner,
                            policy: job.access.policy, grant: job.access.grant, expected: receipt, verified: audit.verified)
                        try assignment()
                        guard claims.exp > Date().timeIntervalSince1970 else { throw HostLinkError.rejected }
                    }
                    do { try await verify() }
                    catch where ownsJob && job.finished { break }
                    if ownsJob && job.finished { break }
                    guard !job.finished, job.failure == nil, ownsJob || !job.claimed else { throw HostLinkError.rejected }
                    job.claimed = true
                    ownsJob = true
                    proof = claims
                    job.verify = verify
                    job.status.state = "Authorized by GitHub"
                    for key in job.access.keys { audit.allowed(key: key.id) }
                } else {
                    try await send(SigningFrame(bytes: Data()))
                    _ = try await receive()
                }
                job.heartbeat += 1
                try await Task.sleep(for: .seconds(1))
            }
            guard ownsJob else { throw HostLinkError.rejected }
            job.verify = nil
            try await send(SigningFrame(error: job.success ? nil : "The coordinator stopped the operation.", done: true))
            audit.record("receipt", job.success ? "succeeded" : "failed")
        } catch {
            if ownsJob {
                job.failure = error
                job.verify = nil
            }
            throw error
        }
    }
}

extension ReleaseSigning {
    static func proof(for subject: String, send: Send, receive: Receive) async throws -> ReleaseClaims {
        let audience = "urn:xcodehomecloud:keys:\(UUID().uuidString):\(subject)"
        try await send(SigningFrame(challenge: audience))
        guard let token = try await receive().token else { throw HostLinkError.rejected }
        let url = URL(string: "https://token.actions.githubusercontent.com/.well-known/jwks")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url else { throw HostLinkError.rejected }
        return try ReleaseClaims.verify(token, audience: audience, keys: data, now: Date())
    }
}
