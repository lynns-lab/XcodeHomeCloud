@testable import CompilerCacheKit
import CryptoExtras
import Foundation
import Synchronization
import Testing
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

actor GitHubTestTransport {
    struct Reply: Sendable {
        let path: String
        let body: String
        var status = 200
        var headers: [String: String] = [:]
        var beforeReply: (@Sendable () async -> Void)?
    }

    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let reply = try #require(replies.first, "Unexpected HTTP request: \(request.url?.absoluteString ?? "nil")")
        replies.removeFirst()
        #expect(request.url?.path == reply.path)
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers
        ))
        await reply.beforeReply?()
        return (Data(reply.body.utf8), response)
    }

    var client: GitHubClient { GitHubClient(transport: { try await self.send($0) }) }
}

@MainActor
func publicIntake(_ id: Int, at root: URL, runners: [Int], assigned: Int = 0,
                  after: [GitHubTestTransport.Reply] = [], poll: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil)
async throws -> (GitHubJobDispatch.Intake, GitHubTestTransport) {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let sets = "/_apis/runtime/runnerscalesets"
    let transport = GitHubTestTransport([
        .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
        .init(path: sets, body: #"{"value":[{"id":1,"labels":[]}]}"#),
        .init(path: sets + "/1/sessions",
              body: #"{"sessionId":"\#(UUID())","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue","statistics":{"totalAssignedJobs":\#(assigned)}}"#),
    ] + runners.flatMap { runner -> [GitHubTestTransport.Reply] in
        [.init(path: sets + "/1/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":\#(runner)}}"#),
         .init(path: "/_apis/distributedtask/pools/0/agents/\(runner)", body: "")]
    } + after)
    let grant = GitHubRunnerScaleSet.Grant(repository: "owner/Project\(id)", registrationToken: "host-only")
    let set = try await GitHubRunnerScaleSet.connect(grant: grant, name: "manager", labels: [], owner: "manager",
        sessionFile: root.appending(path: "\(id).json"), renewGrant: { grant }, transport: { request in
            if request.url?.path.hasPrefix("/queue") == true, let poll { return try await poll(request) }
            return try await transport.send(request)
        })
    let trace = GitHubJobTimeline.Context(timeline: GitHubJobTimeline(logsDirectory: root), repositoryID: id,
                                          workload: .macOS, listener: .init(name: "manager"))
    return (.init(set: set, trace: trace, authorize: { nil }), transport)
}

struct GitHubClientTests {
    @Test func compilerContributionsBelongToTheAuthenticatedMac() {
        let id = UUID()
        let job = CompilerJobID(run: 8, runner: 11, name: PublicRunnerStatus.listenerName(pairing: id, slot: 2))
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: true)
        #expect(job.belongs(to: id, scope: scope, runners: []))
        #expect(!job.belongs(to: UUID(), scope: scope, runners: []))
        let native = CompilerScope(repository: 4, owner: 2, isPublic: false)
        let row = RunnerSettingsRow(directory: .temporaryDirectory, name: "bootstrap", state: .listening,
                                    configurationError: nil, jobName: "listener", jobRepositoryID: 4)
        let listener = CompilerJobID(run: 8, runner: 11, name: "listener")
        #expect(!job.belongs(to: id, scope: native, runners: [row]))
        #expect(listener.belongs(to: id, scope: native, runners: [row]))
        #expect(!listener.belongs(to: id, scope: .init(repository: 5, owner: 2, isPublic: false), runners: [row]))
    }

    @Test func compilerContributionsRequireSuccessfulJobsFromTheProtectedDefaultBranch() async throws {
        let scope = CompilerScope(repository: 7, owner: 2, isPublic: true)
        let job = CompilerJobID(run: 8, runner: 11, name: "vm")
        func access(event: String = "push", visibility: String = "public", owner: Int = 2, protected: Bool = true, runner: Int = 11,
                    head: String = "current", tag: String = "main-preview", branchStatus: Int = 200, completed: Bool = true,
                    conclusion: String = "success") async throws -> GitHubClient.CompilerAccess {
            let path = "/repositories/7"
            let transport = GitHubTestTransport([
                .init(path: path + "/actions/runs/8",
                      body: #"{"id":8,"run_attempt":2,"event":"\#(event)","head_repository":{"id":7},"head_branch":"main","head_sha":"current"}"#),
                .init(path: path, body: #"{"id":7,"visibility":"\#(visibility)","owner":{"id":\#(owner)},"default_branch":"main"}"#),
                .init(path: path + "/branches/main", body: #"{"name":"main","protected":\#(protected),"commit":{"sha":"\#(head)"}}"#, status: branchStatus),
                .init(path: path + "/git/matching-refs/tags/main", body: #"[{"ref":"refs/tags/\#(tag)"}]"#),
            ] + (head == "current" ? [] : [
                .init(path: path + "/compare/current...\(head)", body: #"{"status":"diverged"}"#)
            ]) + [
                .init(path: path + "/actions/runs/8/jobs",
                      body: #"{"jobs":[{"runner_id":\#(runner),"runner_name":"vm","status":"completed","conclusion":"\#(conclusion)"}]}"#)
            ])
            let store = visibility == "public" ? scope : CompilerScope(repository: 7, owner: 2, isPublic: false)
            let access = try await transport.client.compilerAccess(job, in: store, token: "fixture", quota: .init(), completed: completed)
            if access == .contribute {
                let query = await transport.requests.last?.url?.query()
                #expect(query?.contains("filter=all") == true)
            }
            return access
        }
        #expect(try await access() == .contribute)
        #expect(try await access(visibility: "private") == .contribute)
        #expect(try await access(visibility: "internal") == .denied)
        #expect(try await access(event: "pull_request") == .read)
        #expect(try await access(event: "workflow_dispatch") == .denied)
        #expect(try await access(owner: 3) == .denied)
        await #expect(throws: GitHubError.self) { try await access(branchStatus: 401, completed: false) }
        #expect(try await access(branchStatus: 503, completed: false) == .read)
        await #expect(throws: GitHubError.self) { try await access(branchStatus: 503) }
        #expect(try await access(protected: false, completed: false) == .read)
        #expect(try await access(protected: false) == .read)
        #expect(try await access(runner: 12) == .read)
        #expect(try await access(tag: "main", completed: false) == .read)
        #expect(try await access(tag: "main") == .read)
        #expect(try await access(head: "unrelated") == .read)
        #expect(try await access(conclusion: "failure") == .read)
    }

    @Test func queuedJobsUseTheCurrentAttemptAndExcludeBlockedDependencies() async throws {
        let path = "/repositories/7/actions/runs"
        let active = #"{"id":8,"run_attempt":2,"created_at":"2026-01-01T01:00:00Z","run_started_at":"2026-01-03T01:00:00Z","path":false}"#
        let jobs = """
        {"jobs":[
          {"id":3,"created_at":"2026-01-03T02:00:00Z","status":"queued","name":"after build","labels":["macOS"]},
          {"id":4,"created_at":"2026-01-03T01:00:00Z","status":"waiting","name":"approval","labels":["macOS"]},
          {"id":5,"status":"completed","name":"build","conclusion":"success","started_at":"invalid"}
        ]}
        """
        let transport = GitHubTestTransport([
            .init(path: path, body: #"{"workflow_runs":[]}"#),
            .init(path: path, body: #"{"workflow_runs":[\#(active)]}"#),
            .init(path: path, body: #"{"workflow_runs":[]}"#),
            .init(path: path, body: #"{"workflow_runs":[]}"#),
            .init(path: path, body: #"{"workflow_runs":[]}"#),
            .init(path: path + "/8/attempts/2/jobs", body: jobs)
        ])
        let queue = try await transport.client.queuedJobs(repositoryID: 7, accessToken: "fixture", quota: .init())
        #expect(queue.jobs.map(\.id) == [3])
        #expect(queue.jobs.first?.requestedAt.ISO8601Format() == "2026-01-03T01:00:00Z")
        #expect(queue.jobs.first?.queuedAt?.ISO8601Format() == "2026-01-03T02:00:00Z")
    }

    @MainActor @Test func conditionalPagesKeepTheSchedulingDecisionUntilTheJobsChange() async throws {
        let path = "/repositories/7/actions/runs"
        let jobsPath = path + "/8/attempts/1/jobs"
        let empty = #"{"workflow_runs":[]}"#
        let runs = #"{"workflow_runs":[{"id":8,"run_attempt":1,"created_at":"2026-01-01T01:00:00Z"}]}"#
        let older = #"{"id":3,"status":"queued","name":"old","labels":["macOS"]}"#
        let newer = #"{"id":4,"status":"queued","name":"next","labels":["macOS"]}"#
        let listings: [GitHubTestTransport.Reply] = [
            .init(path: path, body: runs, headers: ["ETag": "\"active\"",
                  "Link": "<https://api.github.com/repositories/7/actions/runs?page=2>; rel=\"next\""]),
            .init(path: path, body: empty, headers: ["ETag": "\"second\""])
        ] + Array(repeating: .init(path: path, body: empty, headers: ["ETag": "\"empty\""]), count: 4)
        let unchangedRuns = listings.map { GitHubTestTransport.Reply(path: $0.path, body: "", status: 304) }
        var expandedRuns = unchangedRuns
        expandedRuns[1].headers["Link"] = "<https://api.github.com/repositories/7/actions/runs?page=3>; rel=\"next\""
        expandedRuns.insert(.init(path: path, body: empty), at: 2)
        let transport = GitHubTestTransport(listings + [
            .init(path: jobsPath, body: #"{"jobs":[\#(older),\#(newer)]}"#, headers: ["ETag": "\"jobs-1\""])
        ] + unchangedRuns + [.init(path: jobsPath, body: "", status: 304)] + expandedRuns + [
            .init(path: jobsPath, body: #"{"jobs":[\#(newer)]}"#, headers: ["ETag": "\"jobs-2\""])
        ])
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pool = HostExecutionPool(directory: directory.appending(path: "pool"))
        try await pool.configure(maximumConcurrentJobs: 1)
        let timeline = GitHubJobTimeline(logsDirectory: directory)
        let capacity = GitHubJobCapacity()
        capacity.labels = ["fixture": ["macos"]]
        let client = await transport.client
        let quota = GitHubClient.QueueQuota()
        var snapshot = GitHubClient.QueueSnapshot()
        for id in [3, 3, 4] {
            snapshot = try await client.queuedJobs(repositoryID: 7, accessToken: "fixture", quota: quota,
                                                   previous: snapshot, timeline: timeline)
            capacity.queues[7] = snapshot.jobs
            try await capacity.schedule(listening: [7: ["fixture"]], pool: pool, freeSlots: 1, waitingJobs: 0, enabled: true)
            #expect(capacity.candidates["fixture"]?.job.id == Int64(id))
        }
        let requests = await transport.requests
        let validators = requests.map { $0.value(forHTTPHeaderField: "If-None-Match") }
        let expected: [String?] = ["\"active\"", "\"second\"", "\"empty\"", "\"empty\"", "\"empty\"", "\"empty\"", "\"jobs-1\""]
        var expanded = expected
        expanded.insert(nil, at: 2)
        #expect(validators == Array(repeating: nil, count: 7) + expected + expanded)
        #expect(requests[8].url?.query()?.contains("page=2") == true)
        #expect(requests[16].url?.query()?.contains("page=3") == true)
        await timeline.flush()
        let entries = try timelineEntries(at: directory.appending(path: "github-job-timeline.jsonl"))
        #expect(entries.compactMap { $0["queueReadResult"] as? String }.filter { $0 == "unchanged" }.count == 13)
        #expect(entries.compactMap { $0["queueReadResult"] as? String }.filter { $0 == "fetched" }.count == 9)
    }

    @Test func queuedJobsRepliesRemainCompatibleWithPeersWithoutRefreshTiming() throws {
        enum PreviousReply: Codable { case queuedJobs([GitHubQueuedJob]) }
        let oldData = try JSONEncoder().encode(PreviousReply.queuedJobs([]))
        let old = try JSONDecoder().decode(HostLinkReply.self, from: oldData)
        guard case .queuedJobs(let jobs, let refreshAfter) = old else {
            Issue.record("Unexpected reply \(old)")
            return
        }
        #expect(jobs.isEmpty)
        #expect(refreshAfter == nil)
        let newData = try JSONEncoder().encode(HostLinkReply.queuedJobs([], refreshAfter: 20))
        let decoded = try JSONDecoder().decode(PreviousReply.self, from: newData)
        if case .queuedJobs(let jobs) = decoded { #expect(jobs.isEmpty) }
    }

    @Test func actionsRepliesRemainCompatibleWithPeersWithoutRefreshTiming() throws {
        enum PreviousReply: Codable {
            case actionRuns([ActionRun])
            case actionJobs([ActionJob])
        }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let runs = try decoder.decode(HostLinkReply.self, from: encoder.encode(PreviousReply.actionRuns([])))
        let jobs = try decoder.decode(HostLinkReply.self, from: encoder.encode(PreviousReply.actionJobs([])))
        guard case .actionRuns(let list, let refresh, let readAt) = runs,
              case .actionJobs(let details, let status, let conclusion, let next, let checked, nil) = jobs else {
            throw HostLinkError.unexpectedReply
        }
        #expect(list.isEmpty && refresh == nil && readAt == nil)
        #expect(details.isEmpty && status == nil && conclusion == nil && next == nil && checked == nil)

        let newRuns = HostLinkReply.actionRuns([], refreshAfter: 30, readAt: Date())
        let newJobs = HostLinkReply.actionJobs([], status: "in_progress", refreshAfter: 10, readAt: Date())
        guard case .actionRuns(let oldRuns) = try decoder.decode(PreviousReply.self, from: encoder.encode(newRuns)),
              case .actionJobs(let oldJobs) = try decoder.decode(PreviousReply.self, from: encoder.encode(newJobs)) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(oldRuns.isEmpty && oldJobs.isEmpty)
    }

    @Test func actionJobDependenciesRemainCompatibleWithPreviousPeers() throws {
        enum PreviousReply: Codable {
            case actionJobs([ActionJob], status: String?, conclusion: String?, refreshAfter: TimeInterval?, readAt: Date?)
        }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let job = ActionJob(id: 12, name: "Test", status: "queued", conclusion: nil, htmlUrl: nil, steps: nil)
        let checked = Date(timeIntervalSinceReferenceDate: 123)
        let old = PreviousReply.actionJobs([job], status: "in_progress", conclusion: nil, refreshAfter: 10, readAt: checked)
        guard case .actionJobs(let list, "in_progress", nil, 10, checked, nil) =
            try decoder.decode(HostLinkReply.self, from: encoder.encode(old)) else { throw HostLinkError.unexpectedReply }
        #expect(list.map(\.id) == [12])

        let graph = ActionJobGraph(jobs: [.init(id: "build", jobIDs: [], needs: []),
                                          .init(id: "test", jobIDs: [12], needs: ["build"])], reason: nil)
        let data = try encoder.encode(HostLinkReply.actionJobs([job], status: "in_progress", refreshAfter: 10,
                                                              readAt: checked, dependencies: graph))
        guard case .actionJobs(let previous, "in_progress", nil, 10, checked) = try decoder.decode(PreviousReply.self, from: data),
              case .actionJobs(_, _, _, _, _, graph) = try decoder.decode(HostLinkReply.self, from: data) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(previous.map(\.id) == [12])
        #expect(HostLink.version == 56)
    }

    @Test func workflowFileUsesTheAttemptCommitAndTheSharedQuota() async throws {
        let sha = String(repeating: "a", count: 40)
        let file = try #require(GitHubClient.WorkflowFile(attempt: .init(runAttempt: 2, status: "completed", conclusion: nil,
                                                                         path: ".github/workflows/CI mac.yaml", headSha: sha)))
        let yaml = Data("jobs:\n  build:\n    runs-on: macos\n".utf8).base64EncodedString()
        let path = "/repositories/7/contents/.github/workflows/CI mac.yaml"
        let transport = GitHubTestTransport([
            .init(path: path, body: #"{"type":"file","encoding":"base64","content":"\#(yaml)\n"}"#),
            .init(path: path, body: "", status: 429, headers: ["Retry-After": "120"])
        ])
        let client = await transport.client
        let quota = GitHubClient.QueueQuota()
        let jobs = try await client.workflowJobs(in: 7, file: file, accessToken: "token", quota: quota)
        #expect(jobs.map(\.id) == ["build"])
        let first = try #require(await transport.requests.first)
        #expect(first.url?.query == "ref=\(sha)")
        #expect(first.httpMethod == "GET")
        #expect(first.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(first.value(forHTTPHeaderField: "Authorization") == "Bearer token")
        await #expect(throws: GitHubClient.QueueQuota.Pause.self) {
            try await client.workflowJobs(in: 7, file: file, accessToken: "token", quota: quota)
        }
        await #expect(throws: GitHubClient.QueueQuota.Pause.self) { try await quota.check() }
        #expect(await transport.requests.count == 2)
    }

    @Test(arguments: [
        (#"{"type":"file","encoding":"none","content":"","size":1048577}"#, GitHubClient.WorkflowFailure.tooLarge),
        (#"{"type":"dir","encoding":"base64","content":"YWJj"}"#, .missing),
        (#"{"type":"file","encoding":"base64"}"#, .decoding),
        (#"{"type":"file","encoding":"base64","content":"YWJj#"}"#, .decoding),
        (#"{"type":"file","encoding":"base64","content":"/w=="}"#, .decoding),
        (#"{"type":"file","encoding":"base64","content":"YWJj"}"#, .unsupported)
    ])
    func workflowFileFailuresExplainMissingOrUnreadableContent(body: String, reason: GitHubClient.WorkflowFailure) async throws {
        let transport = GitHubTestTransport([.init(path: "/repositories/7/contents/.github/workflows/ci.yml", body: body)])
        let attempt = GitHubClient.AttemptState(runAttempt: 1, status: nil, conclusion: nil, path: ".github/workflows/ci.yml",
                                                headSha: String(repeating: "1", count: 40))
        let file = try #require(GitHubClient.WorkflowFile(attempt: attempt))
        await #expect(throws: reason) {
            try await transport.client.workflowJobs(in: 7, file: file, accessToken: "token", quota: .init())
        }
    }

    @Test func actionRunsReadTheLatestAttemptTimesAndOriginalActorIndependently() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repositories/7/actions/runs", body: """
                {"workflow_runs":[
                  {"id":8,"run_number":4,"run_attempt":2,"event":"push","head_sha":"abc123",
                   "status":"completed","conclusion":"success","created_at":"2026-01-01T01:00:00Z",
                   "run_started_at":"2026-01-03T01:00:00Z","updated_at":"2026-01-03T01:21:38Z",
                   "actor":{"login":"author"},"triggering_actor":{"login":"maintainer"},
                   "html_url":"https://github.com/owner/Project/actions/runs/8"},
                  {"id":7,"run_number":3,"event":"push","head_sha":"def456","created_at":"2026-01-02T01:00:00Z",
                   "run_started_at":"invalid","updated_at":"2026-01-02T01:05:00Z","actor":{"login":"dev"},
                   "html_url":"https://github.com/owner/Project/actions/runs/7"},
                  {"id":6,"run_number":2,"event":"push","head_sha":"def456","created_at":"2026-01-02T00:00:00Z",
                   "run_started_at":"2026-01-02T00:00:00Z","updated_at":"invalid","actor":{"login":"bot"},
                   "html_url":"https://github.com/owner/Project/actions/runs/6"},
                  {"id":5,"run_number":1,"event":"push","head_sha":"abc123","created_at":"2026-01-01T00:00:00Z",
                   "run_started_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:02:00Z","actor":{"id":42},
                   "html_url":"https://github.com/owner/Project/actions/runs/5"},
                  {"id":4,"run_number":1,"event":"schedule","head_sha":"abc123","created_at":"2025-12-31T00:00:00Z",
                   "actor":null,"html_url":"https://github.com/owner/Project/actions/runs/4"}
                ]}
                """)
        ])
        let result = try await transport.client.actions(in: 7, attempt: nil, accessToken: "fixture",
                                                        quota: .init(), previous: nil)
        guard case .runs(let page) = result else { throw HostLinkError.unexpectedReply }
        let runs = page.contents
        #expect(runs.map(\.id) == [8, 7, 6, 5, 4])
        #expect(runs.map { $0.runStartedAt?.ISO8601Format() } == [
            "2026-01-03T01:00:00Z", nil, "2026-01-02T00:00:00Z", "2026-01-01T00:00:00Z", nil
        ])
        #expect(runs.map { $0.updatedAt?.ISO8601Format() } == [
            "2026-01-03T01:21:38Z", "2026-01-02T01:05:00Z", nil, "2026-01-01T00:02:00Z", nil
        ])
        #expect(runs.map { $0.actor?.login } == ["author", "dev", "bot", nil, nil])
    }

    @Test func actionRunsRemainCompatibleWithPeersWithoutTimingsOrActors() throws {
        struct PreviousRun: Codable, Equatable {
            let id: Int64
            let name: String?
            let displayTitle: String?
            let runNumber: Int
            let runAttempt: Int?
            let event: String
            let headBranch: String?
            let headSha: String
            let status: String?
            let conclusion: String?
            let createdAt: Date
            let htmlUrl: URL
        }
        enum PreviousReply: Codable {
            case actionRuns([PreviousRun], refreshAfter: TimeInterval?, readAt: Date?)
        }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let checked = Date(timeIntervalSinceReferenceDate: 100)
        let run = PreviousRun(id: 8, name: "CI", displayTitle: "Build", runNumber: 4, runAttempt: 2,
                              event: "push", headBranch: "main", headSha: "abc123", status: "completed",
                              conclusion: "success", createdAt: checked.addingTimeInterval(-60),
                              htmlUrl: URL(string: "https://github.com/owner/Project/actions/runs/8")!)
        let old = PreviousReply.actionRuns([run], refreshAfter: 30, readAt: checked)
        guard case .actionRuns(let runs, 30, checked) =
            try decoder.decode(HostLinkReply.self, from: encoder.encode(old)) else { throw HostLinkError.unexpectedReply }
        var current = try #require(runs.first)
        #expect(current.runStartedAt == nil && current.updatedAt == nil && current.actor == nil)

        current.runStartedAt = checked.addingTimeInterval(-20)
        current.updatedAt = checked
        current.actor = .init(login: "author")
        let data = try encoder.encode(HostLinkReply.actionRuns([current], refreshAfter: 30, readAt: checked))
        guard case .actionRuns(let previous, 30, checked) = try decoder.decode(PreviousReply.self, from: data),
              case .actionRuns(let updated, _, _) = try decoder.decode(HostLinkReply.self, from: data) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(previous == [run])
        #expect(updated == [current])
    }

    @Test func actionJobsReadEachTimestampIndependently() async throws {
        let path = "/repositories/7/actions/runs/8/attempts/2"
        let transport = GitHubTestTransport([
            .init(path: path, body: #"{"status":"in_progress"}"#),
            .init(path: path + "/jobs", body: """
                {"jobs":[
                  {"id":1,"name":"Build","status":"completed","conclusion":"success","runner_name":"Mac Studio",
                   "started_at":"2026-01-01T01:00:00Z","completed_at":"2026-01-01T01:00:12.500Z","steps":[
                     {"number":1,"name":"Compile","status":"completed","started_at":"2026-01-01T10:00:01.250+09:00",
                      "completed_at":"2026-01-01T01:00:12Z"}]},
                  {"id":2,"name":"Test","status":"in_progress","runner_name":null,"started_at":"invalid","completed_at":null,
                   "steps":[{"number":1,"name":"Checkout","status":"completed","started_at":"2026-01-01T01:00:15Z","completed_at":"bad"},
                            {"number":2,"name":"Tests","status":"queued"}]},
                  {"id":3,"name":"Archive","status":"queued","labels":["macOS"]},
                  {"id":4,"name":"Deploy","status":"queued","runner_name":"  "}
                ]}
                """)
        ])
        let result = try await transport.client.actions(in: 7, attempt: .init(run: 8, number: 2), accessToken: "fixture",
                                                        quota: .init(), previous: nil)
        guard case .jobs(let jobs, _, _) = result else { throw HostLinkError.unexpectedReply }
        #expect(await transport.requests.count == 2)
        #expect(jobs.map(\.name) == ["Build", "Test", "Archive", "Deploy"])
        #expect(jobs.compactMap(\.runnerName) == ["Mac Studio"])
        let start = try Date("2026-01-01T01:00:00Z", strategy: .iso8601)
        #expect(jobs.compactMap(\.startedAt) == [start])
        #expect(jobs.compactMap(\.completedAt) == [start.addingTimeInterval(12.5)])
        let steps = jobs.flatMap { $0.steps ?? [] }
        #expect(steps.map(\.name) == ["Compile", "Checkout", "Tests"])
        #expect(steps.compactMap(\.startedAt) == [start.addingTimeInterval(1.25), start.addingTimeInterval(15)])
        #expect(steps.compactMap(\.completedAt) == [start.addingTimeInterval(12)])
    }

    @Test func actionJobsRemainCompatibleWithPeersWithoutTimingsOrRunners() throws {
        struct PreviousJob: Codable, Equatable {
            struct Step: Codable, Equatable {
                let name: String
                let number: Int
                let status: String
                let conclusion: String?
            }
            let id: Int64
            let name: String
            let status: String
            let conclusion: String?
            let htmlUrl: URL?
            let steps: [Step]?
        }
        enum PreviousReply: Codable {
            case actionJobs([PreviousJob], status: String?, conclusion: String?, refreshAfter: TimeInterval?, readAt: Date?)
        }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let checked = Date(timeIntervalSinceReferenceDate: 100)
        let job = PreviousJob(id: 1, name: "Build", status: "completed", conclusion: "success",
                              htmlUrl: URL(string: "https://github.com/owner/Project/actions/runs/8/job/1"),
                              steps: [.init(name: "Compile", number: 1, status: "completed", conclusion: "success")])
        let old = PreviousReply.actionJobs([job], status: "in_progress", conclusion: nil, refreshAfter: 10, readAt: checked)
        guard case .actionJobs(let jobs, "in_progress", nil, 10, checked, nil) =
            try decoder.decode(HostLinkReply.self, from: encoder.encode(old)) else { throw HostLinkError.unexpectedReply }
        let build = try #require(jobs.first)
        var step = try #require(build.steps?.first)
        #expect(build.startedAt == nil && build.completedAt == nil && build.runnerName == nil)
        #expect(step.startedAt == nil && step.completedAt == nil)

        step.startedAt = checked.addingTimeInterval(-15.5)
        step.completedAt = checked.addingTimeInterval(-1)
        let current = ActionJob(id: build.id, name: build.name, status: build.status, conclusion: build.conclusion,
                                htmlUrl: build.htmlUrl, steps: [step], startedAt: checked.addingTimeInterval(-20),
                                completedAt: checked, runnerName: "Mac Studio")
        let data = try encoder.encode(HostLinkReply.actionJobs([current], status: "in_progress", refreshAfter: 10, readAt: checked))
        guard case .actionJobs(let previous, "in_progress", nil, 10, checked) = try decoder.decode(PreviousReply.self, from: data),
              case .actionJobs(let updated, _, _, _, _, _) = try decoder.decode(HostLinkReply.self, from: data) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(previous == [job])
        #expect(updated.first?.runnerName == current.runnerName)
        #expect(updated.first?.startedAt == current.startedAt && updated.first?.completedAt == current.completedAt)
        #expect(updated.first?.steps?.first?.startedAt == step.startedAt && updated.first?.steps?.first?.completedAt == step.completedAt)
    }

    @Test func backgroundQueueReadsLeaveQuotaForRunnerRegistration() async throws {
        let reset = String(Int(Date().timeIntervalSince1970) + 3600)
        let path = "/repositories/7/actions/runs"
        let transport = GitHubTestTransport([
            .init(path: path, body: #"{"workflow_runs":[]}"#,
                  headers: ["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "500", "X-RateLimit-Reset": reset]),
            .init(path: "/repositories/7", body: #"{"id":7,"full_name":"example/project","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/7/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repositories/7/actions/runners/registration-token", body: #"{"token":"grant"}"#),
            .init(path: path, body: #"{"workflow_runs":[]}"#,
                  headers: ["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "2500", "X-RateLimit-Reset": reset])
        ] + Array(repeating: .init(path: path, body: #"{"workflow_runs":[]}"#), count: 4))
        let client = await transport.client
        let account = GitHubClient.QueueQuota()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        _ = try await client.queuedJobs(repositoryID: 7, accessToken: "fixture", quota: account)
                        Issue.record("Discovery continued into the reserved quota")
                    } catch GitHubError.queueReadPaused { }
                    catch { Issue.record(error) }
                }
            }
        }
        #expect(await transport.requests.count == 1)
        let repository = GitHubRepository(id: 7, fullName: "example/project")
        #expect(try await client.registrationToken(repository: repository, accessToken: "fixture") == "grant")
        #expect(try await client.queuedJobs(repositoryID: 7, accessToken: "other", quota: .init()).jobs.isEmpty)
    }

    @Test func secondaryLimitPausesOtherRepositoriesWhilePermissionDenialDoesNot() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repositories/1/actions/runs", body: #"{"message":"Resource not accessible by integration"}"#, status: 403),
            .init(path: "/repositories/2/actions/runs", body: #"{"message":"You have exceeded a secondary rate limit."}"#, status: 403)
        ])
        let client = await transport.client
        let quota = GitHubClient.QueueQuota()
        let start = Date()
        for id in 1...3 {
            do {
                _ = try await client.queuedJobs(repositoryID: id, accessToken: "fixture", quota: quota)
                Issue.record("Unexpected discovery success")
            } catch GitHubError.queueAccessDenied(status: 403) { #expect(id == 1) }
            catch GitHubError.queueReadPaused(let until) {
                #expect(id >= 2)
                #expect(until.timeIntervalSince(start) >= 60)
            }
        }
        #expect(await transport.requests.count == 2)
    }

    @Test func exhaustedQuotaUsesTheServerResetWithoutALimitHeader() async throws {
        let reset = Int(Date().timeIntervalSince1970) + 600
        let transport = GitHubTestTransport([
            .init(path: "/repositories/1/actions/runs", body: "{}", status: 403,
                  headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": String(reset)])
        ])
        do {
            _ = try await transport.client.queuedJobs(repositoryID: 1, accessToken: "fixture", quota: .init())
            Issue.record("Expected the exhausted quota to pause discovery")
        } catch GitHubError.queueReadPaused(let until) {
            #expect(until == Date(timeIntervalSince1970: Double(reset)))
        }
    }

    @Test(arguments: [false, true]) func repeatedSecondaryLimitsBackOffAcrossSuccessfulPagesAndOtherRepositories(_ retryAfter: Bool) async throws {
        let start = Date()
        let time = Mutex(start)
        let quota = GitHubClient.QueueQuota(now: { time.withLock { $0 } })
        let empty = #"{"workflow_runs":[]}"#
        let status = retryAfter ? 429 : 403
        let headers = retryAfter ? ["Retry-After": "10"] : [:]
        let limited = GitHubTestTransport.Reply(path: "/repositories/1/actions/runs", body: #"{"message":"Secondary rate limit"}"#,
                                               status: status, headers: headers)
        let runs = GitHubTestTransport.Reply(path: limited.path, body: empty)
        let partial = [runs, limited]
        let other = GitHubTestTransport.Reply(path: "/repositories/2/actions/runs", body: empty)
        let nextRepository = GitHubTestTransport.Reply(path: other.path, body: limited.body, status: status, headers: headers)
        let replies = partial + Array(repeating: other, count: 5) + [runs] + partial + [runs, nextRepository]
        let client = await GitHubTestTransport(replies).client
        let first = retryAfter ? 10.0 : 60.0
        for (repository, delay) in [(1, first), (1, first * 2), (2, first * 4)] {
            let previous = time.withLock { $0 }
            do {
                _ = try await client.queuedJobs(repositoryID: repository, accessToken: "fixture", quota: quota)
                Issue.record("Expected secondary throttling")
            } catch GitHubError.queueReadPaused(let until) {
                #expect(until == previous.addingTimeInterval(delay))
                time.withLock { $0 = until }
            }
            if delay == first {
                #expect(try await client.queuedJobs(repositoryID: 2, accessToken: "fixture", quota: quota).jobs.isEmpty)
            }
            if repository == 1 {
                _ = try await client.actions(in: repository, attempt: nil, accessToken: "fixture", quota: quota, previous: nil)
            }
        }
    }

    @MainActor @Test func verifiesPendingDemandAfterObservingAWorkerDuringAPollFailure() async throws {
        let (launches, launch) = AsyncStream<Void>.makeStream()
        let (observations, observed) = AsyncStream<Void>.makeStream()
        let sets = "/_apis/runtime/runnerscalesets"
        let transport = GitHubTestTransport([
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[{"id":1,"labels":[{"name":"fixture","type":"System"}]}]}"#),
            .init(path: sets + "/1/sessions",
                  body: #"{"sessionId":"00000000-0000-0000-0000-000000000001","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue","statistics":{"totalAssignedJobs":1}}"#),
            .init(path: "/queue", body: "", status: 503, beforeReply: {
                for await _ in launches { break }
            }),
            .init(path: sets + "/1", body: #"{"statistics":{"totalAssignedJobs":1}}"#),
        ])
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pool = HostExecutionPool(directory: directory.appending(path: "pool"))
        try await pool.configure(maximumConcurrentJobs: 1)
        let grant = GitHubRunnerScaleSet.Grant(repository: "example/project", registrationToken: "test")
        let set = try await GitHubRunnerScaleSet.connect(grant: grant, name: "runner", labels: ["fixture"], owner: "runner",
            sessionFile: directory.appending(path: "session.json"), renewGrant: { grant }, transport: { try await transport.send($0) })
        let timeline = GitHubJobTimeline(logsDirectory: directory)
        await #expect(throws: GitHubError.self) {
            try await set.listen(pool: pool,
                trace: .init(timeline: timeline, repositoryID: 1, workload: .simulator, listener: .init(name: "runner")),
                hasCapacity: { true }, workerIsRunning: {
                    observed.yield(())
                    return true
                }, whileAuthorized: { #expect($0 == .acceptJob) },
                begin: {}, finish: {}, run: { _, registered, launched in
                    registered(9)
                    launched()
                    launch.yield(())
                    for await _ in observations { break }
                })
        }
        await timeline.flush()
        let entries = try timelineEntries(at: directory.appending(path: "github-job-timeline.jsonl"))
        let worker = try #require(entries.first { $0["event"] as? String == "workerObserved" })
        let ended = try #require(entries.first { $0["event"] as? String == "admissionEnded" })
        #expect(worker["runnerID"] as? Int == 9)
        #expect(ended["outcome"] as? String == "failed")
        #expect(await transport.requests.last?.url?.path == sets + "/1")
    }

    @MainActor @Test func aPauseDuringCredentialRenewalStopsAcquisition() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let controls = PublicRunnerControls(installation: HostInstallation(homeDirectory: root))
        let sets = "/_apis/runtime/runnerscalesets"
        let id = UUID()
        let session = #"{"sessionId":"\#(id)","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue"}"#
        let transport = GitHubTestTransport([
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[{"id":1,"labels":[]}]}"#),
            .init(path: sets + "/1/sessions", body: session),
            .init(path: sets + "/1/acquirejobs", body: "", status: 401),
            .init(path: sets + "/1/sessions/" + id.uuidString, body: session, beforeReply: {
                await controls.apply(.init(id: UUID(), operation: .setPaused(true)))
            }),
        ])
        let grant = GitHubRunnerScaleSet.Grant(repository: "example/Project", registrationToken: "test")
        let set = try await GitHubRunnerScaleSet.connect(grant: grant, name: "runner", labels: [], owner: "runner",
            sessionFile: root.appending(path: "session.json"), renewGrant: { grant }, transport: { try await transport.send($0) })
        let acquired = try await set.acquire(1, stopped: { controls.isPaused })
        #expect(controls.isPaused && !acquired)
        #expect(await transport.requests.count == 5)
    }

    @Test func aNewPublicScaleSetIsRemovedWhenOpeningItsSessionFails() async throws {
        let sets = "/_apis/runtime/runnerscalesets"
        let transport = GitHubTestTransport([
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[]}"#),
            .init(path: sets, body: #"{"id":1,"labels":[]}"#),
            .init(path: sets + "/1/sessions", body: "", status: 503),
            .init(path: sets + "/1", body: ""),
        ])
        let grant = GitHubRunnerScaleSet.Grant(repository: "example/project", registrationToken: "test")
        await #expect(throws: GitHubError.self) {
            _ = try await GitHubRunnerScaleSet.connect(grant: grant, name: "runner", labels: [], owner: "runner",
                sessionFile: .temporaryDirectory, renewGrant: { grant }, serviceOwned: true, transport: { try await transport.send($0) })
        }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerDispatchesOldestAssignmentsAcrossMacs() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = GitHubJobDispatch()
        let (a, transport) = try await publicIntake(1, at: root, runners: [9])
        let (b, _) = try await publicIntake(2, at: root.appending(path: "B"), runners: [10])
        dispatch.open(a)
        dispatch.open(b)
        let first = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 2)
        let idle = Task { try await dispatch.offer(first, pinned: nil) { _ in } }
        defer { idle.cancel() }
        try await waitUntil { dispatch.capacity(for: 1) == 1 }
        for (intake, time) in [(a, "09:00"), (b, "08:00")] {
            let body = #"[{"messageType":"JobAssigned","runnerRequestId":0,"jobId":"\#(UUID())","queueTime":"2026-12-20T\#(time):00Z"}]"#
            let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(body.utf8))
            try dispatch.receive(events, statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        }
        let older = try await idle.value
        #expect(older.repositoryID == 2)
        #expect(dispatch.capacity(for: 1) == 0)
        #expect(dispatch.capacity(for: 2) == 1)
        let newer = try await dispatch.offer(second, pinned: nil) { _ in }
        #expect(newer.repositoryID == 1)
        let data = try #require(await transport.requests.last?.httpBody)
        let jit = try JSONDecoder().decode([String: String].self, from: data)
        #expect(jit["name"] == PublicRunnerStatus.listenerName(pairing: second.mac, slot: 2))
        let started = #"[{"messageType":"JobStarted","runnerId":9,"runnerRequestId":77}]"#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(started.utf8)),
                         statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let done = #"[{"messageType":"JobCompleted","runnerRequestId":77}]"#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(done.utf8)),
                         statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        #expect(dispatch.plan([], for: second.mac).completed == [newer.id])
        #expect(dispatch.plan([], for: first.mac).completed.isEmpty)
        try await dispatch.finish(second, id: newer.id, error: nil)
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        #expect(dispatch.capacity(for: 1) == 0)
        await a.trace.timeline.flush()
        let entries = try timelineEntries(at: root.appending(path: "github-job-timeline.jsonl"))
        let sent = try #require(entries.first { $0["event"] as? String == "runnerDispatched" && $0["repositoryID"] as? Int == 1 })
        #expect(sent["macID"] as? String == second.mac.uuidString)
        #expect(sent["vmSlot"] as? Int == 2 && sent["runnerID"] as? Int == 9)
        #expect(sent["dispatchID"] as? String == newer.id.uuidString)
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func managerUsesOnlyIdleMacsAndRetriesFailedDelivery(measured: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = GitHubJobDispatch()
        let (a, transport) = try await publicIntake(1, at: root, runners: [9, 10])
        dispatch.open(a)
        let first = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 2)
        let durations = JobDurations(root: root)
        dispatch.durations = durations
        let key = JobDurations.Job.github(route: measured ? .publicVM : .runner, repository: 1, workflow: "ci.yml", name: "Build")
        durations.record([.init(job: key, mac: first.mac, startedAt: Date(timeIntervalSinceNow: -45), exitedAt: .now),
                          .init(job: key, mac: second.mac, startedAt: Date(timeIntervalSinceNow: -15), exitedAt: .now)])
        _ = await durations.warning()
        let disconnected = measured ? second : first
        func wait(_ slot: GitHubJobDispatch.Slot) -> Task<PublicVMJob, any Error> {
            Task {
                try await dispatch.offer(slot, pinned: nil) { job in
                    if job.runnerID == 9 {
                        #expect(slot == disconnected)
                        throw HostLinkError.unexpectedReply
                    }
                    #expect(job.runnerID == 10)
                }
            }
        }
        let one = wait(first)
        defer { one.cancel() }
        try await waitUntil { dispatch.capacity(for: 2) == 1 }
        let two = wait(second)
        defer { two.cancel() }
        try await waitUntil { dispatch.capacity(for: 2) == 2 }
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let rejected = measured ? two : one
        await #expect(throws: HostLinkError.self) { _ = try await rejected.value }
        let job = try await (measured ? one : two).value
        #expect(job.runnerID == 10 && dispatch.capacity(for: 2) == 0)
        let requests = await transport.requests
        #expect(requests.suffix(3).map(\.httpMethod) == ["POST", "DELETE", "POST"])
        let data = try #require(requests[3].httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: data)["name"] == disconnected.name)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let winner = measured ? first : second
        let again = wait(winner)
        defer { again.cancel() }
        try await waitUntil { dispatch.capacity(for: 2) == 1 }
        #expect(await transport.requests.last?.url?.path.hasSuffix("agents/10") == true)
        again.cancel()
        _ = await again.result
        #expect(dispatch.capacity(for: 1) == 0)
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerReissuesPollAsSharedCapacityChanges() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = GitHubJobDispatch()
        let (values, sent) = AsyncStream<String>.makeStream()
        let (a, _) = try await publicIntake(1, at: root, runners: [9])
        let (b, _) = try await publicIntake(2, at: root, runners: []) { request in
            sent.yield(request.value(forHTTPHeaderField: "X-ScaleSetMaxCapacity") ?? "")
            try await Task.sleep(for: .seconds(90))
            throw URLError(.timedOut)
        }
        dispatch.open(a)
        let listener = Task { try await b.set.listen(for: dispatch, trace: b.trace, authorize: { nil }) }
        defer { listener.cancel() }
        var polls = values.makeAsyncIterator()
        #expect(await polls.next() == "0")
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let idle = Task { try await dispatch.offer(slot, pinned: nil) { _ in } }
        defer { idle.cancel() }
        #expect(await polls.next() == "1")
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let job = try await idle.value
        #expect(await polls.next() == "0")
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        try await dispatch.finish(slot, id: job.id, error: nil)
        let free = Task { try await dispatch.offer(slot, pinned: nil) { _ in } }
        defer { free.cancel() }
        #expect(await polls.next() == "1")
        free.cancel()
        #expect(await polls.next() == "0")
        listener.cancel()
        _ = await listener.result
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerRestoresRunningSlotsAndRefreshesDemandWhenAnExitArrivesFirst() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1, after: [
            .init(path: "/_apis/runtime/runnerscalesets/1", body: #"{"statistics":{"totalAssignedJobs":0}}"#)
        ])
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let dispatch = GitHubJobDispatch()
        try dispatch.restore(in: root)
        dispatch.open(intake)
        let job = try await dispatch.offer(slot, pinned: nil) { _ in }
        let restarted = GitHubJobDispatch()
        try restarted.restore(in: root)
        restarted.open(.init(set: intake.set, trace: intake.trace, authorize: { nil }))
        #expect(restarted.capacity(for: 1) == 1)
        let spare = GitHubJobDispatch.Slot(mac: UUID(), number: 2)
        let idle = Task {
            try await restarted.offer(spare, pinned: nil) { _ in Issue.record("The previous job already has a runner") }
        }
        defer { idle.cancel() }
        try await waitUntil { restarted.capacity(for: 1) == 2 }
        try await restarted.finish(slot, id: job.id, error: nil)
        #expect(restarted.capacity(for: 2) == 1)
        #expect(await transport.requests.suffix(2).map(\.httpMethod) == ["DELETE", "GET"])
        let empty = GitHubJobDispatch()
        try empty.restore(in: root)
        #expect(empty.capacity(for: 1) == 0)
        idle.cancel()
        _ = await idle.result
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerRemovesTheRunnerWhenThePairingEnds() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        let dispatch = GitHubJobDispatch()
        dispatch.open(intake)
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        _ = try await dispatch.offer(slot, pinned: nil) { _ in }
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        dispatch.unpair(slot.mac)
        try await waitUntil { dispatch.capacity(for: 1) == 0 }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerReportsPolicyFailureAndKeepsOtherRepositoriesOpen() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (a, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        let (b, _) = try await publicIntake(2, at: root.appending(path: "B"), runners: [10], assigned: 1)
        let dispatch = GitHubJobDispatch()
        let rejected = GitHubJobDispatch.Intake(set: a.set, trace: a.trace) { throw HostSettingsError("Policy changed") }
        dispatch.open(rejected)
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        await #expect(throws: HostSettingsError.self) {
            _ = try await dispatch.offer(slot, pinned: nil) { _ in Issue.record("Unauthorized handoff") }
        }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        dispatch.open(b)
        let job = try await dispatch.offer(slot, pinned: nil) { _ in }
        #expect(job.repositoryID == 2)
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerWithdrawsOnlyTheSurplusRunnerWhenAnotherJobIsRunning() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (intake, transport) = try await publicIntake(1, at: root, runners: [], assigned: 2, after: [9, 10].map { id in
            .init(path: "/_apis/runtime/runnerscalesets/1/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":\#(id)}}"#)
        })
        let dispatch = GitHubJobDispatch()
        dispatch.open(intake)
        let first = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let unused = try await dispatch.offer(first, pinned: nil) { _ in }
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 2, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        let busy = try await dispatch.offer(second, pinned: nil) { _ in }
        let started = #"[{"messageType":"JobStarted","runnerId":10,"runnerRequestId":77}]"#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(started.utf8)),
                         statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        #expect(dispatch.plan([], for: first.mac).withdrawn == [unused.id])
        #expect(!dispatch.plan([], for: second.mac).withdrawn.contains(busy.id))
        #expect(await transport.requests.filter { $0.url?.lastPathComponent == "generatejitconfig" }.count == 2)
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerReadsCurrentDemandBeforeAcknowledgingAnAssignmentWithoutStatistics() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = GitHubJobDispatch()
        let queue = GitHubTestTransport([
            .init(path: "/queue", body: #"{"messageId":1,"body":"[{\"messageType\":\"JobAssigned\",\"runnerRequestId\":77}]"}"#),
            .init(path: "/queue/1", body: ""),
            .init(path: "/queue", body: "", status: 202, beforeReply: { try? await Task.sleep(for: .seconds(60)) })
        ])
        let set = "/_apis/runtime/runnerscalesets/1"
        let (intake, transport) = try await publicIntake(1, at: root, runners: [], after: [
            .init(path: set, body: #"{"statistics":{"totalAssignedJobs":1}}"#),
            .init(path: set + "/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":9}}"#)
        ], poll: { try await queue.send($0) })
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let waiting = Task { try await dispatch.offer(slot, pinned: nil) { _ in } }
        defer { waiting.cancel() }
        try await waitUntil { dispatch.capacity(for: 1) == 1 }
        let listener = Task { try await intake.set.listen(for: dispatch, trace: intake.trace, authorize: { nil }) }
        defer { listener.cancel() }
        try await waitUntil { await queue.requests.count >= 2 }
        #expect(await queue.requests[1].httpMethod == "DELETE")
        try #require(await transport.requests.contains { $0.url?.query?.contains("includeStatistics=true") == true })
        let job = try await waiting.value
        #expect(job.repositoryID == 1 && job.runnerID == 9)
        listener.cancel()
        _ = await listener.result
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [200, 503])
    func managerLeavesTheMessageUnacknowledgedWhenStatisticsAreUnavailable(status: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = GitHubTestTransport([
            .init(path: "/queue", body: #"{"messageId":1,"body":"[{\"messageType\":\"JobAssigned\",\"runnerRequestId\":77}]"}"#)
        ])
        let (intake, _) = try await publicIntake(1, at: root, runners: [], after: [
            .init(path: "/_apis/runtime/runnerscalesets/1", body: "{}", status: status)
        ], poll: { try await queue.send($0) })
        let dispatch = GitHubJobDispatch()
        await #expect(throws: GitHubError.self) {
            try await intake.set.listen(for: dispatch, trace: intake.trace, authorize: { nil })
        }
        #expect(await queue.requests.map(\.httpMethod) == ["GET"])
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerDispatchesTheNextJobBeforeTheCompletedGuestExits() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (intake, transport) = try await publicIntake(1, at: root, runners: [], assigned: 1, after: [9, 10].map { id in
            .init(path: "/_apis/runtime/runnerscalesets/1/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":\#(id)}}"#)
        })
        let dispatch = GitHubJobDispatch()
        try dispatch.restore(in: root)
        dispatch.open(intake)
        let first = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let previous = try await dispatch.offer(first, pinned: nil) { _ in }
        let waiting = Task { try await dispatch.offer(second, pinned: nil) { _ in } }
        defer { waiting.cancel() }
        try await waitUntil { dispatch.capacity(for: 1) == 2 }
        let body = #"[{"messageType":"JobCompleted","runnerId":9},{"messageType":"JobAssigned","runnerRequestId":78}]"#
        let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(body.utf8))
        try dispatch.receive(events, statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        try #require(dispatch.capacity(for: 1) == 1)
        let restarted = GitHubJobDispatch()
        try restarted.restore(in: root)
        #expect(restarted.capacity(for: 1) == 0)
        #expect(restarted.plan([], for: first.mac).completed == [previous.id])
        let job = try await waiting.value
        #expect(job.repositoryID == 1 && job.runnerID == 10)
        let plan = dispatch.plan([], for: first.mac)
        #expect(plan.completed == [previous.id] && plan.readySlots.isEmpty)
        #expect(dispatch.capacity(for: 2) == 0)
        let data = try #require(await transport.requests.last?.httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: data)["name"] == second.name)
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func managerAcquiresOffersAndProvisionsFromTheAssignmentCount(initiallyIdle: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = GitHubJobDispatch()
        let queue = GitHubTestTransport([
            .init(path: "/queue", body: #"{"messageId":1,"statistics":{"totalAssignedJobs":0},"body":"[{\"messageType\":\"JobAvailable\",\"runnerRequestId\":77},{\"messageType\":\"JobAvailable\",\"runnerRequestId\":78}]"}"#),
            .init(path: "/queue/1", body: ""),
            .init(path: "/queue", body: #"{"messageId":2,"statistics":{"totalAssignedJobs":1},"body":"[]"}"#),
            .init(path: "/queue/2", body: "")
        ])
        let sets = "/_apis/runtime/runnerscalesets/1"
        let (intake, transport) = try await publicIntake(1, at: root, runners: [], after: [
            .init(path: sets + "/acquirejobs", body: #"{"value":[77,78]}"#),
            .init(path: sets + "/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":9}}"#)
        ], poll: { request in
            if request.url?.query?.contains("lastMessageId=2") == true {
                try await Task.sleep(for: .seconds(90))
                throw URLError(.timedOut)
            }
            return try await queue.send(request)
        })
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let waiting = Task {
            if !initiallyIdle { try await waitUntil { await queue.requests.count >= 4 } }
            return try await dispatch.offer(slot, pinned: nil) { _ in }
        }
        defer { waiting.cancel() }
        if initiallyIdle { try await waitUntil { dispatch.capacity(for: 1) == 1 } }
        let listener = Task { try await intake.set.listen(for: dispatch, trace: intake.trace, authorize: { nil }) }
        defer { listener.cancel() }
        try await waitUntil { await queue.requests.count >= 4 }
        let body = try #require(await transport.requests.first { $0.url?.lastPathComponent == "acquirejobs" }?.httpBody)
        #expect(try JSONDecoder().decode([Int].self, from: body) == [77, 78])
        #expect(await queue.requests.first?.value(forHTTPHeaderField: "X-ScaleSetMaxCapacity") == (initiallyIdle ? "1" : "0"))
        let job = try await waiting.value
        #expect(job.runnerID == 9)
        let requests = await transport.requests
        #expect(requests.suffix(2).map { $0.url?.lastPathComponent } == ["acquirejobs", "generatejitconfig"])
        #expect(await queue.requests.prefix(4).map(\.httpMethod) == ["GET", "DELETE", "GET", "DELETE"])
        listener.cancel()
        _ = await listener.result
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerLeavesTheOfferUnacknowledgedWhenAcquisitionFails() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = GitHubTestTransport([
            .init(path: "/queue", body: #"{"messageId":1,"statistics":{"totalAssignedJobs":0},"body":"[{\"messageType\":\"JobAvailable\",\"runnerRequestId\":77}]"}"#)
        ])
        let (intake, _) = try await publicIntake(1, at: root, runners: [], after: [
            .init(path: "/_apis/runtime/runnerscalesets/1/acquirejobs", body: "", status: 503)
        ], poll: { try await queue.send($0) })
        let dispatch = GitHubJobDispatch()
        await #expect(throws: GitHubError.self) {
            try await intake.set.listen(for: dispatch, trace: intake.trace, authorize: { nil })
        }
        #expect(await queue.requests.map(\.httpMethod) == ["GET"])
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func managerRetriesFailedRemovalWithoutOccupyingTheVM() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = "/_apis/distributedtask/pools/0/agents/9"
        let (a, transport) = try await publicIntake(1, at: root, runners: [], assigned: 1, after: [
            .init(path: "/_apis/runtime/runnerscalesets/1/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":9}}"#),
            .init(path: runner, body: "", status: 503),
            .init(path: runner, body: "", status: 404)
        ])
        let dispatch = GitHubJobDispatch()
        try dispatch.restore(in: root)
        dispatch.open(a)
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let job = try await dispatch.offer(slot, pinned: nil) { _ in }
        await #expect(throws: GitHubError.self) { try await dispatch.finish(slot, id: job.id, error: nil) }
        let (b, _) = try await publicIntake(2, at: root.appending(path: "B"), runners: [10], assigned: 1)
        dispatch.open(b)
        let next = try await dispatch.offer(slot, pinned: nil) { _ in }
        #expect(next.repositoryID == 2)
        let restarted = GitHubJobDispatch()
        try restarted.restore(in: root)
        try await restarted.retryRemovals(for: 1, on: a.set)
        #expect(await transport.requests.suffix(2).map(\.httpMethod) == ["DELETE", "DELETE"])
    }

    @MainActor @Test func recordsAnOfferEvenWhenTheCapacityWatcherReissuesItsPoll() async throws {
        let capacity = GitHubJobCapacity()
        capacity.update(listening: [1: ["runner"]], freeSlots: 1)
        let sets = "/_apis/runtime/runnerscalesets"
        let offer = #"[{"messageType":"JobAvailable","runnerRequestId":47}]"#
        let message = String(decoding: try JSONEncoder().encode(offer), as: UTF8.self)
        let transport = GitHubTestTransport([
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[{"id":1,"labels":[{"name":"fixture","type":"System"}]}]}"#),
            .init(path: sets + "/1/sessions",
                  body: #"{"sessionId":"00000000-0000-0000-0000-000000000001","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue","statistics":{"totalAssignedJobs":0}}"#),
            .init(path: "/queue", body: #"{"messageId":3,"body":\#(message)}"#, beforeReply: {
                await capacity.update(listening: [1: ["runner"]], freeSlots: 0)
                // A response can already be in flight when cancellation reaches the transport.
                try? await Task.sleep(for: .seconds(5))
            }),
        ])
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let grant = GitHubRunnerScaleSet.Grant(repository: "example/project", registrationToken: "test")
        let set = try await GitHubRunnerScaleSet.connect(grant: grant, name: "runner", labels: ["fixture"], owner: "runner",
            sessionFile: directory.appending(path: "session.json"), renewGrant: { grant }, transport: { try await transport.send($0) })
        let timeline = GitHubJobTimeline(logsDirectory: directory)
        await #expect(throws: CancellationError.self) {
            try await set.listen(pool: HostExecutionPool(directory: directory),
                trace: .init(timeline: timeline, repositoryID: 1, workload: .simulator, listener: .init(name: "runner")),
                hasCapacity: { capacity.offered.contains("runner") }, workerIsRunning: { false },
                whileAuthorized: { _ in throw CancellationError() },
                begin: { Issue.record("A discarded response started admission") }, finish: {},
                run: { _, _, _ in Issue.record("A discarded response launched a runner") })
        }
        await timeline.flush()
        let entries = try timelineEntries(at: directory.appending(path: "github-job-timeline.jsonl"))
        let sent = try #require(entries.first { $0["event"] as? String == "pollSent" })
        let received = try #require(entries.first { $0["event"] as? String == "offerReceived" })
        #expect(received["runnerRequestID"] as? Int == 47)
        #expect(received["pollID"] as? String == sent["pollID"] as? String)
        #expect(!entries.contains { $0["event"] as? String == "admissionQueued" })
    }

    enum LabelChange: CaseIterable {
        case idle, busy, stalePublicOffer, staleReleaseOffer, staleXcodeOffer, staleXcodeAssignment, staleXcodeOrphan
    }

    @Test(arguments: LabelChange.allCases)
    func replacesStaleScaleSetLabelsAfterRegisteredRunnersFinish(_ change: LabelChange) async throws {
        let sets = "/_apis/runtime/runnerscalesets"
        let runners = "/_apis/distributedtask/pools/0/agents"
        let requiresNewQueue = change != .idle && change != .busy
        let hasActiveRunner = change == .busy || change == .staleXcodeAssignment
        let hasOrphan = change == .staleXcodeOrphan
        let oldLabels: [String] = switch change {
        case .stalePublicOffer: [PublicRunnerStatus.label]
        case .staleReleaseOffer: [PublicRunnerStatus.label, "xcode-runnerkit-pypi", "xcode-runnerkit-release"]
        case .idle, .busy: ["old"]
        default: ["ios-simulator-27.2"]
        }
        let newLabel = change == .staleReleaseOffer ? PublicRunnerStatus.label : "new"
        func scaleSet(_ id: Int, _ labels: [String]) -> String {
            let values = labels.map { #"{"type":"System","name":"\#($0)"}"# }.joined(separator: ",")
            return #"{"id":\#(id),"labels":[\#(values)]}"#
        }
        let old = scaleSet(1, oldLabels)
        let fresh = scaleSet(2, [newLabel])
        let assigned = change == .staleXcodeAssignment ? 1 : 0
        let available = [.staleXcodeOffer, .stalePublicOffer, .staleReleaseOffer].contains(change) ? 1 : 0
        let registered = hasActiveRunner || hasOrphan ? 1 : 0
        var replies: [GitHubTestTransport.Reply] = [
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[\#(old)]}"#),
        ]
        if !requiresNewQueue { replies.append(.init(path: sets + "/1", body: old)) }
        replies.append(.init(path: sets + "/1", body: #"{"statistics":{"totalAvailableJobs":\#(available),"totalAcquiredJobs":0,"totalAssignedJobs":\#(assigned),"totalRunningJobs":0,"totalRegisteredRunners":\#(registered)}}"#))
        if change == .staleXcodeAssignment { replies.append(.init(path: runners, body: #"{"value":[]}"#)) }
        if hasOrphan {
            replies += [
                .init(path: runners, body: #"{"value":[{"id":8,"runnerScaleSetId":3},{"id":9,"runnerScaleSetId":1}]}"#),
                .init(path: runners + "/9", body: "", status: 204),
                .init(path: sets + "/1", body: #"{"statistics":{"totalAvailableJobs":0,"totalAcquiredJobs":0,"totalAssignedJobs":0,"totalRunningJobs":0,"totalRegisteredRunners":0}}"#),
            ]
        }
        if !hasActiveRunner {
            replies += [.init(path: sets + "/1", body: "", status: 204), .init(path: sets, body: fresh)]
        }
        let selected = hasActiveRunner ? 1 : 2
        replies.append(.init(path: sets + "/\(selected)/sessions", body: #"{"sessionId":"00000000-0000-0000-0000-000000000001","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue","statistics":{"totalAssignedJobs":\#(assigned),"totalAvailableJobs":0}}"#))
        if hasActiveRunner { replies.append(.init(path: "/queue", body: "", status: 202)) }
        let transport = GitHubTestTransport(replies)
        let grant = GitHubRunnerScaleSet.Grant(repository: "example/project", registrationToken: "test")
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = directory.appending(path: "session.json")
        let set = try await GitHubRunnerScaleSet.connect(grant: grant, name: "runner", labels: [newLabel], owner: "runner",
            sessionFile: session, renewGrant: { grant }, transport: { try await transport.send($0) })
        if hasActiveRunner {
            let timeline = GitHubJobTimeline(logsDirectory: directory)
            try await set.listen(pool: HostExecutionPool(directory: directory),
                trace: .init(timeline: timeline, repositoryID: 1, workload: .simulator, listener: .init(name: "runner")),
                hasCapacity: { true }, workerIsRunning: { false },
                whileAuthorized: { #expect($0 == .checkConnection) },
                begin: { Issue.record("Unexpected reservation during label migration") }, finish: {},
                run: { _, _, _ in Issue.record("Unexpected job during label migration") })
            #expect(await transport.requests.last?.value(forHTTPHeaderField: "X-ScaleSetMaxCapacity") == "0")
            await timeline.flush()
            let entries = try timelineEntries(at: directory.appending(path: "github-job-timeline.jsonl"))
            let poll = try #require(entries.first { $0["event"] as? String == "pollSent" })
            let listener = try #require(poll["listener"] as? [String: Any])
            #expect(listener["labels"] as? [String] == oldLabels)
            #expect(poll["capacity"] as? Int == 0)
            #expect(poll["capacityReason"] as? String == "refreshingLabels")
        }
        let requests = await transport.requests
        #expect(requests.contains { $0.httpMethod == "DELETE" && $0.url?.path == sets + "/1" } == !hasActiveRunner)
        #expect(requests.contains { $0.httpMethod == "DELETE" && $0.url?.path == runners + "/9" } == hasOrphan)
        #expect(requests.contains { $0.httpMethod == "PATCH" } == !requiresNewQueue)
    }

    @Test func jobTimelineRepairsAnInterruptedWriteAndRotatesCompleteRecords() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let current = directory.appending(path: "github-job-timeline.jsonl")
        let previous = directory.appending(path: "github-job-timeline.previous.jsonl")
        let timeline = GitHubJobTimeline(logsDirectory: directory)
        let entry = GitHubJobTimeline.Entry(event: .admissionQueued, workload: RunnerWorkload.checks.rawValue, runnerRequestID: 1)
        timeline.record(entry)
        await timeline.flush()
        let size = UInt64(try Data(contentsOf: current).count)
        let interrupted = try FileHandle(forWritingTo: current)
        try interrupted.seekToEnd()
        try interrupted.write(contentsOf: Data("{\"event\":\"poolSamp".utf8))
        try interrupted.close()

        // Allow exactly two complete records per file.
        let restarted = GitHubJobTimeline(logsDirectory: directory, maximumBytes: 2 * size)
        var second = entry
        second.runnerRequestID = 2
        restarted.record(second)
        await restarted.flush()
        #expect(try timelineEntries(at: current).map { $0["runnerRequestID"] as? Int } == [1, 2])

        for request in [Int64(3), 4, 5] {
            var next = entry
            next.runnerRequestID = request
            restarted.record(next)
        }
        await restarted.flush()
        #expect(try timelineEntries(at: previous).map { $0["runnerRequestID"] as? Int } == [3, 4])
        #expect(try timelineEntries(at: current).map { $0["runnerRequestID"] as? Int } == [5])
        let archived = directory.appending(path: "archive.jsonl")
        try files.moveItem(at: current, to: archived)
        var sixth = entry
        sixth.runnerRequestID = 6
        restarted.record(sixth)
        await restarted.flush()
        #expect(try timelineEntries(at: archived).map { $0["runnerRequestID"] as? Int } == [5])
        #expect(try timelineEntries(at: current).map { $0["runnerRequestID"] as? Int } == [6])
    }

    private func timelineEntries(at url: URL) throws -> [[String: Any]] {
        try Data(contentsOf: url).split(separator: 0x0a).map {
            try #require(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
    }

    @Test func repositoryLookupUsesTheRegistrationNameAndReturnsTheStableIdentifier() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repos/example/Previous", body: #"{"id":1,"full_name":"example/Renamed"}"#),
        ])
        let client = await transport.client
        let repository = try await client.repository(fullName: "example/Previous", accessToken: "user-token")
        #expect(repository.id == 1)
        #expect(repository.fullName == "example/Renamed")
    }

    @Test func repositoriesFollowEveryInstallationPageAndDeduplicate() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10,"account":{"id":1},"html_url":"https://github.com/settings/installations/10"}]}"#,
                  headers: ["Link": #"<https://api.github.com/user/installations?page=2>; rel="next""#]),
            .init(path: "/user/installations", body: #"{"installations":[{"id":20}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Zebra"}]}"#,
                  headers: ["Link": #"<https://api.github.com/user/installations/10/repositories?page=2>; rel="next""#]),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":2,"full_name":"owner/Apple"}]}"#),
            .init(path: "/user/installations/20/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Zebra"}]}"#),
        ])
        let client = await transport.client
        let access = try await client.listInstallations(accessToken: "user-token")
        #expect(access.repositories.map(\.fullName) == ["owner/Apple", "owner/Zebra"])
        #expect(access.installations == [
            GitHubInstallation(
                id: 10, account: .init(id: 1), settingsPage: URL(string: "https://github.com/settings/installations/10")
            ),
            GitHubInstallation(id: 20, account: nil, settingsPage: nil),
        ])
        let requests = await transport.requests
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer user-token" })
        #expect(requests.allSatisfy { $0.url?.host == "api.github.com" })
        #expect(URLComponents(url: try #require(requests[1].url), resolvingAgainstBaseURL: false)?.queryItems?.contains(
            URLQueryItem(name: "page", value: "2")
        ) == true)
    }

    @Test(arguments: [true, false]) func nativeAdmissionRejectsPublicRepositories(issueToken: Bool) async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/Project","private":false}"#),
        ])
        let client = await transport.client
        await #expect(throws: ProvisioningError.self) {
            _ = try await client.authorizeJob(in: 1, issueToken: issueToken, accessToken: "user")
        }
    }

    @Test func publicVMRequiresCurrentVisibilityAndAllExternalApprovals() async throws {
        let repository = GitHubTestTransport.Reply(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/App","private":false,"visibility":"public","owner":{"id":42}}"#)
        let policy = "/repositories/1/actions/permissions/fork-pr-contributor-approval"
        let transport = GitHubTestTransport([
            repository, .init(path: policy, body: #"{"approval_policy":"all_external_contributors"}"#),
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration"}"#),
            repository, .init(path: policy, body: #"{"approval_policy":"first_time_contributors"}"#),
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/App","private":true,"visibility":"private"}"#),
        ])
        let client = await transport.client
        let grant = try await client.authorizeJob(in: 1, issueToken: true, publicVM: true, accessToken: "user")
        #expect(grant?.registrationToken == "registration")
        #expect(grant?.ownerID == 42)
        await #expect(throws: ProvisioningError.self) {
            _ = try await client.authorizeJob(in: 1, issueToken: false, publicVM: true, accessToken: "user")
        }
        await #expect(throws: ProvisioningError.self) {
            _ = try await client.authorizeJob(in: 1, issueToken: true, publicVM: true, accessToken: "user")
        }
        #expect(await transport.requests.count == 6)
    }

    enum NativeJobResult: CaseIterable { case success, failure, cancelled }

    @MainActor @Test(arguments: NativeJobResult.allCases)
    func nativeJobKeepsTheMacAwakeThroughRunnerRemoval(_ result: NativeJobResult) async throws {
        let activities = RunActivityCounter()
        let sets = "/_apis/runtime/runnerscalesets"
        let transport = GitHubTestTransport([
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[{"id":1,"labels":[]}]}"#),
            .init(path: sets + "/1/sessions",
                  body: #"{"sessionId":"00000000-0000-0000-0000-000000000001","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue"}"#),
            .init(path: sets + "/1/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":9}}"#,
                  beforeReply: { #expect(activities.active == 1) }),
            .init(path: "/_apis/distributedtask/pools/0/agents/9", body: "", beforeReply: { #expect(activities.active == 1) }),
        ])
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let grant = GitHubRunnerScaleSet.Grant(repository: "example/project", registrationToken: "test")
        let set = try await GitHubRunnerScaleSet.connect(grant: grant, name: "runner", labels: [], owner: "runner",
            sessionFile: file, renewGrant: { grant }, transport: { try await transport.send($0) })
        let (launches, launch) = AsyncStream<Void>.makeStream()
        let job = Task {
            defer { launch.finish() }
            try await set.runNativeJob(name: "runner", workFolder: "_work", registered: { #expect($0 == 9) },
                                       beginActivity: activities.begin) { configuration, runner in
                #expect(runner == 9)
                #expect(configuration == "one-job")
                #expect(activities.active == 1)
                launch.yield(())
                switch result {
                case .success: return
                case .failure: throw HostLinkError.unexpectedReply
                case .cancelled: try await Task.sleep(for: .seconds(30))
                }
            }
        }
        switch result {
        case .success: try await job.value
        case .failure: await #expect(throws: HostLinkError.unexpectedReply) { try await job.value }
        case .cancelled:
            for await _ in launches { break }
            job.cancel()
            await #expect(throws: CancellationError.self) { try await job.value }
        }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        #expect(activities.started == 1 && activities.active == 0)
    }

    #if arch(arm64)
    @available(macOS 27, *)
    @Test(arguments: [true, false])
    func compilerUploadsRequireAnExplicitFinish(interrupted: Bool) async throws {
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { close(sockets[0]) }
        let host = try VMWire(sockets[0])
        let guest = try GuestCompilerCache(connection: FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true))
        let sent = Mutex(false)
        let session = CompilerJobSession { _ in
            CompilerSession(read: { _ in nil }, submit: { _ in sent.withLock { $0 = true } })
        }
        async let serve: Void = VMImage.serveCompiler(session, on: host)
        let key = CacheKey(.action, hashing: Data("task".utf8))
        var value = CompilerActionValue()
        var result = CompilerActionResult()
        result.primary.embedded = Data("inline".utf8)
        value.entries = ["value": try result.serializedData()]
        _ = await guest.request(CacheMessage(.stage(key, try value.serializedData()), runID: 18))
        if interrupted {
            _ = write(sockets[1], "{", 1)
        } else {
            await guest.finish()
        }
        shutdown(sockets[1], SHUT_WR)
        await serve
        #expect(sent.withLock { $0 } == !interrupted)
    }

    @Test func aMissedWriteKeepsOtherCompilerResults() async throws {
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { close(sockets[0]) }
        let host = try VMWire(sockets[0])
        let guest = try GuestCompilerCache(connection: FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true))
        let key = CacheKey(.action, hashing: Data("task".utf8))
        let message = CacheMessage(.read(key), runID: 18)
        let result = Data("result".utf8)
        let upload = CacheMessage(.stage(key, result), runID: 18)
        _ = await guest.request(upload, timeout: .zero)
        #expect(host.isWaiting)
        async let active = guest.request(message)
        _ = try await host.receive(VMCacheRequest.self, timeout: .seconds(2), limit: VMWire.cacheLimit)
        let queued = await guest.request(message, timeout: .milliseconds(50))
        #expect(queued == nil)
        _ = await guest.request(upload, timeout: .milliseconds(50))
        #expect(host.isWaiting)
        try await host.send(VMCacheReply(result, available: true, acceptsWrites: true))
        defer { shutdown(host.fd, SHUT_RDWR) }
        let answer = await active
        async let finish: Void = guest.finish()
        #expect(answer == result)
        let request = try await host.receive(VMCacheRequest.self, timeout: .seconds(2), limit: VMWire.cacheLimit)
        guard case .finish = request else { throw HostLinkError.unexpectedReply }
        try await host.send(VMCacheReply(nil, available: false, acceptsWrites: false))
        await finish
    }

    @available(macOS 27, *)
    @MainActor @Test(arguments: [
        (VMReport(exitStatus: 0), nil),
        (VMReport(exitStatus: 4), "The guest Actions listener ended with status 4."),
        (VMReport(error: "Proxy unavailable"), "The guest Actions listener could not start. Proxy unavailable")
    ])
    func onlyTheSingleJobConfigurationCrossesTheGuestSocket(report: VMReport, expectedError: String?) async throws {
        let activities = RunActivityCounter()
        let job = PublicVMJob(id: UUID(), repositoryID: 1, repository: "example/project", runnerID: 9, jit: "one-job", policy: nil)
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { for fd in sockets { close(fd) } }
        let host = try VMWire(sockets[0])
        let guest = try VMWire(sockets[1])
        var channel: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &channel) == 0)
        defer { for fd in channel { close(fd) } }
        let cacheHost = try VMWire(channel[0])
        let cacheGuest = try VMWire(channel[1])
        let key = CacheKey(.action, hashing: Data("task".utf8))
        let output = Data(repeating: 42, count: VMWire.messageLimit + 1)
        let agent = Task {
            defer { shutdown(guest.fd, SHUT_WR) }
            let job = try await guest.receive(VMTask.self, timeout: .seconds(5))
            guard case .run("one-job", let access) = job else { throw HostLinkError.unexpectedReply }
            if report.error == nil {
                #expect(access == true)
                try await cacheGuest.send(VMCacheRequest.exchange(CacheMessage(.read(key), runID: 18)))
                let answer = try await cacheGuest.receive(VMCacheReply.self, timeout: .seconds(5), limit: VMWire.cacheLimit)
                #expect(answer.value == output)
                #expect(answer.available)
                #expect(!answer.acceptsWrites)
                // An interrupted cache frame must not prevent the final listener report.
                _ = write(cacheGuest.fd, "{", 1)
                shutdown(cacheGuest.fd, SHUT_WR)
            } else {
                #expect(access == false)
            }
            try await guest.send(report)
        }
        defer { agent.cancel() }
        var retired = false
        let controls = PublicRunnerControls(installation: .init(homeDirectory: .temporaryDirectory), pinnedRepositoryID: 1)
        controls.updateRepositories([.init(id: 1, fullName: job.repository, isPrivate: false, visibility: "public")])
        let slot = PublicVMSlot(1, controls: controls, beginActivity: activities.begin)
        do {
            try await slot.withFreshGuest {
                try await slot.claim(1, name: "example/project")
                defer { slot.release() }
                try slot.consume(1)
                try await VMImage.dispatchJob(on: host, job: job, cacheWire: cacheHost, openCache: { runner in
                    #expect(runner == 9)
                    guard report.error == nil else { return nil }
                    return CompilerJobSession { run in
                        #expect(run == 18)
                        return CompilerSession(read: { $0 == key ? output : nil }, submit: nil)
                    }
                }, launched: {
                    #expect(activities.active == 1)
                }, monitor: {
                    try await slot.monitor(job, started: { false }, observed: {})
                }, retire: {
                    #expect(activities.active == 1)
                    retired = true
                })
            }
            #expect(expectedError == nil)
        } catch let error as HostSettingsError {
            #expect(error.message == expectedError)
        }
        try await agent.value
        #expect(retired)
        #expect(activities.started == 1 && activities.active == 0)
    }

    @Test func releaseAccessRequiresGitHubClaimsBoundToThisGuest() throws {
        let policy = try JSONDecoder().decode(VMNetworkPolicy.self, from: Data("""
        {"ownerID":42,"pypi":true,"release":{"workflow":"release.yml","branch":"main","environment":"release-signing"}}
        """.utf8))
        let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let publicKey = try key.publicKey.getKeyPrimitives()
        func encoded(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let keys = Data("""
        {"keys":[{"kty":"RSA","kid":"test","alg":"RS256","n":"\(encoded(publicKey.modulus))","e":"\(encoded(publicKey.publicExponent))"}]}
        """.utf8)
        let claims: [String: Any] = [
            "iss": "https://token.actions.githubusercontent.com", "aud": "guest", "nbf": 100, "exp": 200,
            "repository": "owner/repo", "repository_id": "12", "repository_owner_id": "42", "repository_visibility": "public",
            "runner_environment": "self-hosted", "event_name": "workflow_dispatch", "ref": "refs/heads/main",
            "workflow_ref": "owner/repo/.github/workflows/release.yml@refs/heads/main", "workflow_sha": "abc", "sha": "abc"
        ]
        func token(_ updates: [String: Any]) throws -> String {
            let header = encoded(Data(#"{"alg":"RS256","kid":"test"}"#.utf8))
            let payload = try JSONSerialization.data(withJSONObject: claims.merging(updates) { _, new in new })
            let message = header + "." + encoded(payload)
            let signature = try key.signature(for: Data(message.utf8), padding: .insecurePKCS1v1_5)
            return message + "." + encoded(signature.rawRepresentation)
        }
        func access(_ token: String, signing: Bool = false) throws -> VMEgress.Access {
            try policy.authorize(token, signing: signing, repositoryID: 12, audience: "guest", keys: keys, now: Date(timeIntervalSince1970: 150))
        }
        #expect(try access(token([:])) == .publish)
        let signing = try token(["environment": "release-signing"])
        #expect(try access(signing, signing: true) == .sign)
        #expect(throws: HostSettingsError.self) { try access(signing) }
        let publish = try token([:])
        #expect(throws: HostSettingsError.self) { try access(publish, signing: true) }
        #expect(throws: HostSettingsError.self) { try access(signing + "AAAA", signing: true) }
        for change: [String: Any] in [
            ["aud": "another-guest"], ["exp": 149], ["nbf": 151], ["repository_id": "13"], ["repository_owner_id": "43"],
            ["event_name": "pull_request_target"], ["ref": "refs/tags/main"], ["workflow_ref": "other"],
            ["job_workflow_ref": "untrusted/repo"], ["environment": "preview"], ["workflow_sha": "xyz"]
        ] {
            let jwt = try token(change)
            #expect(throws: HostSettingsError.self) { try access(jwt) }
        }
    }

    @Test func networkRulesApplyToBothTheProxyAndNativeSigningTools() throws {
        let policy = try JSONDecoder().decode(VMNetworkPolicy.self, from: Data("""
        {
          "ownerID": 42,
          "jobs": {"allow": ["Cache.Example.org"], "deny": ["blocked.example.org", "github.com"]},
          "signing": {"allow": ["ticket.example.org", "blocked.example.org"], "deny": ["timestamp.apple.com"]},
          "publishing": {"allow": ["cdn.example.org"], "deny": ["uploads.github.com"]}
        }
        """.utf8))
        func permits(_ host: String, _ access: VMEgress.Access) -> Bool {
            VMEgress.destination("CONNECT \(host):443 HTTP/1.1", access: access, policy: policy) != nil
        }
        for role: VMEgress.Access in [[], .sign, .publish] {
            #expect(permits("cache.example.org", role))
            #expect(!permits("github.com", role))
            #expect(!permits("blocked.example.org", role))
            #expect(permits("ticket.example.org", role) == (role == .sign))
            #expect(permits("cdn.example.org", role) == (role == .publish))
        }
        #expect(!permits("uploads.github.com", .publish))
        #expect(!permits("timestamp.apple.com", .sign))
        let hosts = policy.signingServices.map(\.host)
        #expect(!hosts.contains("timestamp.apple.com"))
        #expect(!hosts.contains("blocked.example.org"))
        #expect(!hosts.contains("cdn.example.org"))
        #expect(hosts.contains("ticket.example.org"))
        #expect(hosts.contains("notary-artifacts-prod.s3.amazonaws.com"))
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"ownerID":42,"jobs":{"denyHosts":["github.com"]}}"#.utf8).write(to: file)
        #expect(throws: HostSettingsError.self) { try VMNetworkPolicy.load(at: file) }
        try Data(#"{"ownerID":42,"jobs":{},"jobs":{"deny":["github.com"]}}"#.utf8).write(to: file)
        #expect(throws: HostSettingsError.self) { try VMNetworkPolicy.load(at: file) }
        let hostsToAdd = (0..<129).map { "additional-\($0).example.org" }
        let large: [String: Any] = ["ownerID": 42, "signing": ["allow": hostsToAdd],
                                    "release": ["workflow": "release.yml", "branch": "main", "environment": "signing"]]
        try JSONSerialization.data(withJSONObject: large).write(to: file)
        #expect(throws: HostSettingsError.self) { try VMNetworkPolicy.load(at: file) }
        for name in ["*", "*.example.org", "a.b\nlocalhost", "192.168.0.1", "example.org:443", "https://example.org"] {
            let data = try JSONSerialization.data(withJSONObject: ["ownerID": 42, "signing": ["allow": [name]]])
            #expect(throws: HostSettingsError.self) { try JSONDecoder().decode(VMNetworkPolicy.self, from: data) }
        }
    }

    @Test func onlyTheSelectedServiceCanBeReachedFromEachJob() {
        for (host, role): (String, VMEgress.Access) in [
            ("pypi.org", .pypi), ("files.pythonhosted.org", .pypi), ("uploads.github.com", .publish),
            ("appstoreconnect.apple.com", .sign), ("notary-submissions-prod.s3.us-west-2.amazonaws.com", .sign),
            ("api.apple-cloudkit.com", .sign), ("notary-artifacts-prod.s3.amazonaws.com", .sign)
        ] {
            for access: VMEgress.Access in [[], .pypi, .sign, .publish, [.pypi, .sign], [.pypi, .publish]] {
                let result = VMEgress.destination("CONNECT \(host):443 HTTP/1.1", access: access)
                #expect(result == (access.contains(role) ? host : nil))
                #expect(VMEgress.destination("CONNECT \(host).example.org:443 HTTP/1.1", access: access) == nil)
            }
        }
    }

    @Test func anIsolatedRunnerCanOnlyRequestGitHubHTTPSTunnelsToPublicAddresses() {
        #expect(VMEgress.destination("CONNECT api.github.com:443 HTTP/1.1") == "api.github.com")
        #expect(VMEgress.destination("CONNECT pipelines.actions.githubusercontent.com:443 HTTP/1.0") != nil)
        for destination in ["github.com:22", "github.com.example.org:443", "fakeactions.githubusercontent.com:443",
                            "localhost:443", "foo@github.com:443", "[::1]:443", "x\u{0}.actions.githubusercontent.com:443"] {
            #expect(VMEgress.destination("CONNECT \(destination) HTTP/1.1") == nil)
        }
        #expect(VMEgress.isPublic(in_addr(s_addr: inet_addr("140.82.112.3"))))
        for ip in ["127.0.0.1", "169.254.169.254", "10.0.0.2", "100.64.0.1", "172.16.0.1", "192.168.64.1", "224.0.0.1"] {
            #expect(!VMEgress.isPublic(in_addr(s_addr: inet_addr(ip))))
        }
    }
    #endif

    @Test func jobGrantUsesTheSelectedRepositoryIDAfterARename() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/Renamed","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration"}"#),
        ])
        let client = await transport.client
        let grant = try await client.authorizeJob(in: 1, issueToken: true, accessToken: "token")
        #expect(grant?.repository == "owner/Renamed")
        #expect(grant?.registrationToken == "registration")
    }

    @Test func internalVisibilityDoesNotQualifyAsPrivate() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/App","private":true,"visibility":"internal"}"#),
        ])
        let client = await transport.client
        await #expect(throws: ProvisioningError.self) {
            _ = try await client.authorizeJob(in: 1, issueToken: false, accessToken: "user")
        }
    }

    @Test func runnerRegistrationUsesTheRepositoryEndpoint() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repos/owner/repository/actions/runners", body: #"{"runners":[{"id":3,"name":"runner-1","status":"online","busy":true,"labels":[{"name":"xcode-runner"}]}]}"#),
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/repository","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration"}"#),
        ])
        let client = await transport.client
        let repository = GitHubRepository(id: 1, fullName: "owner/repository")
        let runners = try await client.listRunners(repository: repository, accessToken: "user")
        #expect(runners.first?.busy == true)
        #expect(runners.first?.labels.map(\.name) == ["xcode-runner"])
        #expect(try await client.registrationToken(repository: repository, accessToken: "user") == "registration")
        let requests = await transport.requests
        #expect(requests.map(\.httpMethod) == ["GET", "GET", "GET", "POST"])
    }

    @Test func forkApprovalUsesTheRepositorysActionsSettings() async throws {
        let prefix = "/repos/owner/project/actions/permissions/"
        let transport = GitHubTestTransport([
            .init(path: prefix + "fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: prefix + "fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":true,"require_approval_for_fork_pr_workflows":true}"#),
            .init(path: prefix + "fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":true,"require_approval_for_fork_pr_workflows":false}"#),
        ])
        let client = await transport.client
        let publicRepo = GitHubRepository(id: 1, fullName: "owner/project", isPrivate: false)
        let privateRepo = GitHubRepository(id: 2, fullName: "owner/project", isPrivate: true, visibility: "private")
        await #expect(throws: ProvisioningError.self) { try await client.requireForkApproval(for: publicRepo, accessToken: "user") }
        try await client.requireForkApproval(for: privateRepo, accessToken: "user")
        try await client.requireForkApproval(for: privateRepo, accessToken: "user")
        await #expect(throws: ProvisioningError.self) { try await client.requireForkApproval(for: privateRepo, accessToken: "user") }
        #expect(await transport.requests.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData })
    }

    @Test func runnerArchiveComesFromTheOfficialReleaseWithItsDigest() async throws {
        let checksum = String(repeating: "a", count: 64)
        let transport = GitHubTestTransport([
            .init(path: "/repos/actions/runner/releases/latest", body: """
                {"assets":[{"name":"actions-runner-osx-arm64-2.0.0.tar.gz",
                "browser_download_url":"https://github.com/actions/runner/releases/download/v2.0.0/runner.tar.gz",
                "digest":"sha256:\(checksum)"}]}
                """),
            .init(path: "/repos/actions/runner/releases/latest", body: #"{"assets":[{"name":"actions-runner-osx-arm64-2.0.0.tar.gz","browser_download_url":"https://github.com/runner.tar.gz","digest":null}]}"#),
        ])
        let client = await transport.client
        let download = try await client.runnerDownload(accessToken: "user")
        #expect(download.sha256Checksum == checksum)
        #expect(download.filename == "actions-runner-osx-arm64-2.0.0.tar.gz")
        #expect(await transport.requests.first?.value(forHTTPHeaderField: "Authorization") == nil)
        await #expect(throws: GitHubError.self) { try await client.runnerDownload(accessToken: "user") }
    }

    @Test func permissionFailuresKeepGitHubsExplanation() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/repository","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repositories/1/actions/runners/registration-token",
                  body: #"{"message":"Resource not accessible by integration"}"#, status: 403),
        ])
        let client = await transport.client
        do {
            _ = try await client.registrationToken(repository: GitHubRepository(id: 1, fullName: "owner/repository"), accessToken: "user")
            Issue.record("Registration unexpectedly succeeded.")
        } catch let GitHubError.response(status, message) {
            #expect(status == 403)
            #expect(message == "Resource not accessible by integration")
        }
    }
}
