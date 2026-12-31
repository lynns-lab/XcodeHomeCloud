@testable import CompilerCacheKit
import CryptoExtras
@testable import DistributionKit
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

private func scaleSet(_ id: Int, _ labels: [String]) -> String {
    let values = labels.map { #"{"type":"System","name":"\#($0)"}"# }.joined(separator: ",")
    return #"{"id":\#(id),"labels":[\#(values)]}"#
}

@MainActor
func publicIntake(_ id: Int, at root: URL, runners: [Int], assigned: Int = 0, labels: [String] = [], setID: Int = 1,
                  after: [GitHubTestTransport.Reply] = [], poll: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil)
async throws -> (GitHubJobDispatch.Intake, GitHubTestTransport) {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let sets = "/_apis/runtime/runnerscalesets"
    let transport = GitHubTestTransport([
        .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
        .init(path: sets, body: #"{"value":[\#(scaleSet(setID, labels))]}"#),
        .init(path: sets + "/\(setID)/sessions",
              body: #"{"sessionId":"\#(UUID())","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue","statistics":{"totalAssignedJobs":\#(assigned)}}"#),
    ] + runners.flatMap { runner -> [GitHubTestTransport.Reply] in
        [.init(path: sets + "/\(setID)/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":\#(runner)}}"#),
         .init(path: "/_apis/distributedtask/pools/0/agents/\(runner)", body: "")]
    } + after)
    let grant = GitHubRunnerScaleSet.Grant(repository: "owner/Project\(id)", registrationToken: "host-only")
    let set = try await GitHubRunnerScaleSet.connect(grant: grant, name: "coordinator", labels: labels, owner: "coordinator",
        sessionFile: root.appending(path: "\(id).json"), renewGrant: { grant }, transport: { request in
            if request.url?.path.hasPrefix("/queue") == true, let poll { return try await poll(request) }
            return try await transport.send(request)
        })
    let trace = GitHubJobTimeline.Context(timeline: GitHubJobTimeline(logsDirectory: root), repositoryID: id,
                                          workload: .macOS, listener: .init(name: "coordinator"))
    return (.init(set: set, trace: trace, authorize: { nil }), transport)
}

private extension AuditLog {
    func trace(_ query: AuditQuery) async throws -> AuditPage {
        let access = AuditEvent(actor: "local", source: "cli", mac: "coordinator", category: "audit", event: "audit.read", outcome: "succeeded")
        return try await answer(.list(query), administrator: false, access: access) { true }
    }
}

struct GitHubClientTests {
    @Test func distributionChecksTheProtectedBranchAndEnabledWorkflowsWithoutDispatching() async throws {
        let repo = GitHubRepository(id: 17, fullName: "owner/App", isPrivate: true, visibility: "private")
        let branch = GitHubTestTransport.Reply(path: "/repositories/17", body: #"{"default_branch":"stable"}"#)
        let protection = GitHubTestTransport.Reply(path: "/repositories/17/branches/stable", body: #"{"protected":true}"#)
        let transport = GitHubTestTransport([
            branch, protection,
            .init(path: "/repositories/17/actions/workflows/release.yml", body: #"{"path":".github/workflows/release.yml","state":"active"}"#),
            branch, protection,
            .init(path: "/repositories/17/actions/workflows/testflight-read.yml", body: #"{"path":".github/workflows/testflight-read.yml","state":"active"}"#),
            .init(path: "/repositories/17/actions/workflows/ios.yaml", body: #"{"path":".github/workflows/ios.yaml","state":"disabled_manually"}"#),
            branch, .init(path: "/repositories/17/branches/stable", body: #"{"protected":false}"#),
            branch, protection,
            .init(path: "/repositories/17/actions/workflows/ios.yaml", body: "{}", status: 401)
        ])
        let client = await transport.client
        #expect(try await client.checkWorkflows(repository: repo, files: ["release.yml"], branch: nil, accessToken: "token") == "stable")
        for files in [["testflight-read.yml", "ios.yaml"], ["release.yml"]] {
            await #expect(throws: HostSettingsError.self) {
                try await client.checkWorkflows(repository: repo, files: files, branch: "stable", accessToken: "token")
            }
        }
        await #expect(throws: GitHubError.self) {
            try await client.checkWorkflows(repository: repo, files: ["ios.yaml"], branch: "stable", accessToken: "token")
        }
        #expect(await transport.requests.allSatisfy { $0.httpMethod == "GET" })
    }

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
        #expect(job.belongs(to: id, scope: native, runners: [row]))
        #expect(!job.belongs(to: UUID(), scope: native, runners: [row]))
        #expect(!listener.belongs(to: id, scope: scope, runners: [row]))
        #expect(listener.belongs(to: id, scope: native, runners: [row]))
        #expect(!listener.belongs(to: id, scope: .init(repository: 5, owner: 2, isPublic: false), runners: [row]))
    }

    @Test func onlyMergedHeadsOnTheIntegrationBranchCanPublishCompilerResults() async throws {
        let path = "/repositories/7"
        let scope = CompilerScope(repository: 7, owner: 2, isPublic: true)
        let review = CompilerReview(run: 8, attempt: 1, number: 33, head: "current", branch: "develop")
        func access(head: String = "current", base: String = "develop", target: String? = "develop",
                    merged: Bool = true, eventAvailable: Bool = true, protected: Bool = true, conclusion: String = "success",
                    linked: Int = 33, ambiguous: Bool = false, attempt: Int = 1, tip: String = "accepted") async throws -> GitHubClient.CompilerAccess {
            let time = merged ? #""2026-01-01T01:00:00Z""# : "null"
            let refs = #"""
                "base":{"repo":{"id":7},"sha":"initial","ref":"\#(base)"},
                "head":{"repo":{"id":7},"sha":"\#(head)","ref":"work"}
                """#
            let also = ambiguous ? #",{"number":37,\#(refs)}"# : ""
            let transport = GitHubTestTransport([
                .init(path: path + "/pulls/33",
                      body: #"{"number":33,"state":"closed","merged_at":\#(time),\#(refs)}"#),
                .init(path: path + "/actions/runs/8/attempts/1", body: #"""
                    {"id":8,"run_attempt":\#(attempt),"event":"pull_request","status":"completed","conclusion":"\#(conclusion)",
                     "head_repository":{"id":7},"head_branch":"work","head_sha":"current",
                     "pull_requests":[{"number":\#(linked),\#(refs)}\#(also)]}
                    """#),
                .init(path: path, body: #"{"id":7,"visibility":"public","owner":{"id":2},"default_branch":"main"}"#),
                .init(path: path + "/branches/develop", body: #"{"name":"develop","protected":\#(protected),"commit":{"sha":"\#(tip)"}}"#),
                .init(path: path + "/issues/33/events", body: eventAvailable
                      ? #"[{"event":"merged","commit_id":"accepted"}]"# : "[]"),
                .init(path: path + "/compare/accepted..." + tip, body: #"{"status":"diverged"}"#)
            ])
            let (access, _) = try await transport.client.compilerAccess(for: review, in: scope, token: "fixture", quota: .init(), branch: target)
            return access
        }
        #expect(try await access() == .contribute)
        #expect(try await access(head: "superseded") == .read)
        #expect(try await access(base: "other") == .read)
        #expect(try await access(target: nil) == .read)
        #expect(try await access(merged: false) == .read)
        #expect(try await access(eventAvailable: false) == .pending)
        #expect(try await access(protected: false) == .read)
        #expect(try await access(conclusion: "failure") == .read)
        #expect(try await access(attempt: 2) == .read)
        #expect(try await access(linked: 34) == .read)
        #expect(try await access(ambiguous: true) == .read)
        #expect(try await access(tip: "unrelated") == .read)
    }

    @Test func aWorkflowNeedsExactlyOnePullRequestAssociation() async throws {
        let path = "/repositories/7"
        let main = #"{"number":33,"head":{"repo":{"id":7},"sha":"current","ref":"work"},"base":{"repo":{"id":7},"ref":"main","sha":"a"}}"#
        let release = #"{"number":34,"head":{"repo":{"id":7},"sha":"current","ref":"work"},"base":{"repo":{"id":7},"ref":"release","sha":"b"}}"#
        func access(_ linked: [String], completed: Bool = true, failed: Bool = false, branch: String? = nil) async throws -> GitHubClient.CompilerAccess {
            let run = #"""
                {"id":8,"run_attempt":1,"event":"pull_request","head_repository":{"id":7},"head_branch":"work",
                 "status":"\#(failed ? "completed" : "in_progress")","conclusion":"\#(failed ? "failure" : "")",
                 "head_sha":"current","pull_requests":[\#(linked.joined(separator: ","))]}
                """#
            let transport = GitHubTestTransport([
                .init(path: path + "/actions/runs/8", body: run),
                .init(path: path, body: #"{"id":7,"visibility":"private","owner":{"id":2},"default_branch":"main"}"#),
                .init(path: path + "/actions/runs/8/jobs", body: #"""
                    {"jobs":[{"runner_id":11,"run_attempt":1,"runner_name":"runner","status":"completed","conclusion":"success"}]}
                    """#),
                .init(path: path + "/actions/runs/8/attempts/1", body: run)
            ])
            return try await transport.client.compilerAccess(.init(run: 8, runner: 11, name: "runner"),
                in: .init(repository: 7, owner: 2, isPublic: false), token: "fixture", quota: .init(), completed: completed, branch: branch)
        }
        #expect(try await access([]) == .read)
        #expect(try await access([main, release]) == .read)
        #expect(try await access([release], completed: false) == .read)
        #expect(try await access([main], failed: true) == .read)
        let decomposed = main.replacingOccurrences(of: "main", with: "de\u{301}v")
        #expect(try await access([decomposed], completed: false, branch: "dév") == .read)
    }

    @Test func compilerContributionsRequireSuccessfulJobsOnTheSelectedBranch() async throws {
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
        #expect(try await access(event: "pull_request", completed: false) == .stage)
        #expect(try await access(event: "workflow_dispatch") == .read)
        #expect(try await access(event: "workflow_dispatch", visibility: "private", completed: false) == .read)
        #expect(try await access(event: "pull_request_target") == .denied)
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
                   "pull_requests":[{"number":14}], "head_branch":"feature/reader",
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
        #expect(runs.first?.origin == "Re-run · maintainer #14 · feature/reader")
    }

    @Test func workflowCacheCountsEachJobOnceAndWeightsHitsByTaskCount() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let steps = root.appending(path: "Build")
        try FileManager.default.createDirectory(at: steps, withIntermediateDirectories: true)
        let app = "2026-12-21T12:43:33.2959720Z note: 8 hits / 8 cacheable tasks (100%)\n"
        try Data(app.utf8).write(to: root.appending(path: "0_Build.txt"))
        try Data(app.utf8).write(to: steps.appending(path: "1_Build.txt"))
        let other = """
        2026-12-21T12:44:33.2959720Z note: 1 hit / 2 cacheable tasks (50%)
        2026-12-21T12:44:34.2959720Z note: 0 hits / 0 cacheable tasks (0%)
        2026-12-21T12:44:35.2959720Z echo 'note: 1 hit / 1 cacheable task (100%)'
        """
        try Data((other + "\n").utf8).write(to: root.appending(path: "1_Tests.txt"))
        let zip = root.appending(path: "logs.zip")
        let archive = Process()
        archive.executableURL = URL(filePath: "/usr/bin/zip")
        archive.currentDirectoryURL = root
        archive.arguments = ["-q", zip.path, "0_Build.txt", "Build/1_Build.txt", "1_Tests.txt"]
        try archive.run()
        archive.waitUntilExit()
        try #require(archive.terminationStatus == 0)
        #expect(try await GitHubClient.cacheUsage(inLogs: zip) == CompilationCacheUsage(hits: 9, cacheableTasks: 10))
        #expect(try await GitHubClient.cacheUsage(inLogs: root.appending(path: "1_Tests.txt"), archived: false)
            == CompilationCacheUsage(hits: 1, cacheableTasks: 2))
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

    @Test func initialCompilerChecksRunAheadOfQueuedStatusReads() async throws {
        let transport = GitHubTestTransport(["current", "run", "repository", "jobs", "logs"].map {
            .init(path: "/" + $0, body: "")
        })
        let client = await transport.client
        let base = try #require(URL(string: "https://api.github.com"))
        // Submit the entire burst on the quota actor before the first response can release it.
        func enqueue(on quota: isolated GitHubClient.QueueQuota) -> [Task<Void, Error>] {
            ["current", "jobs", "cancelled", "run", "logs", "repository"].map { page in
                let request = URLRequest(url: base.appending(path: page))
                let admission = ["run", "repository", "cancelled"].contains(page)
                let task = Task.immediate {
                    _ = try await quota.read(request, repository: 7, compilerAdmission: admission, transport: client.transport)
                }
                if page == "cancelled" { task.cancel() }
                return task
            }
        }
        let reads = await enqueue(on: .init())
        for read in reads {
            if read.isCancelled {
                await #expect(throws: CancellationError.self) { try await read.value }
            } else {
                try await read.value
            }
        }
        #expect(await transport.requests.count == 5)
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
                _ = try await client.actions(in: id, attempt: nil, accessToken: "fixture", quota: quota, previous: nil)
                Issue.record("Unexpected discovery success")
            } catch GitHubError.response(status: 403, message: _) { #expect(id == 1) }
            catch let pause as GitHubClient.QueueQuota.Pause {
                let until = pause.until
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
            _ = try await transport.client.actions(in: 1, attempt: nil, accessToken: "fixture", quota: .init(), previous: nil)
            Issue.record("Expected the exhausted quota to pause discovery")
        } catch let pause as GitHubClient.QueueQuota.Pause {
                let until = pause.until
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
        let other = GitHubTestTransport.Reply(path: "/repositories/2/actions/runs", body: empty, headers: ["ETag": #""other""#])
        let nextRepository = GitHubTestTransport.Reply(path: other.path, body: limited.body, status: status, headers: headers)
        let recovered = retryAfter ? GitHubTestTransport.Reply(path: other.path, body: "", status: 304) : other
        let replies = [limited, other, runs, limited, runs, nextRepository, other, recovered, limited]
        let client = await GitHubTestTransport(replies).client
        let first = retryAfter ? 10.0 : 60.0
        for (repository, delay) in [(1, first), (1, first * 2), (2, first * 4)] {
            let previous = time.withLock { $0 }
            do {
                _ = try await client.actions(in: repository, attempt: nil, accessToken: "fixture", quota: quota, previous: nil)
                Issue.record("Expected secondary throttling")
            } catch let pause as GitHubClient.QueueQuota.Pause {
                let until = pause.until
                #expect(until == previous.addingTimeInterval(delay))
                time.withLock { $0 = until }
            }
            if delay == first {
                _ = try await client.actions(in: 2, attempt: nil, accessToken: "fixture", quota: quota, previous: nil)
            }
            if repository == 1 {
                _ = try await client.actions(in: repository, attempt: nil, accessToken: "fixture", quota: quota, previous: nil)
            }
        }
        let previous = try await client.actions(in: 2, attempt: nil, accessToken: "fixture", quota: quota, previous: nil)
        time.withLock { $0.addTimeInterval(first * 4) }
        _ = try await client.actions(in: 2, attempt: nil, accessToken: "fixture", quota: quota, previous: previous)
        let recoveredAt = time.withLock { $0 }
        do {
            _ = try await client.actions(in: 1, attempt: nil, accessToken: "fixture", quota: quota, previous: nil)
            Issue.record("Expected secondary throttling after recovery")
        } catch let pause as GitHubClient.QueueQuota.Pause {
            #expect(pause.until == recoveredAt.addingTimeInterval(first))
        }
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
                sessionFile: .temporaryDirectory, renewGrant: { grant }, transport: { try await transport.send($0) })
        }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
    }

    @MainActor private func offer(_ slot: GitHubJobDispatch.Slot, to dispatch: GitHubJobDispatch,
                                  labels: [Int: Set<String>] = [1: [], 2: []],
                                  deliver: @MainActor (GitHubRunnerJob) async throws -> Void) async throws -> GitHubRunnerJob {
        if let workload = dispatch.workload {
            try dispatch.updateLabels(labels, for: slot.mac)
            let native = NativeOffer(service: UUID(), workload: workload, number: slot.number, repositories: [1, 2])
            return try await dispatch.offer(slot, pinned: nil, native: native, prepare: { _ in
                RunnerTarget(name: "native-\(slot.number)", workFolder: "Work")
            }, deliver: deliver)
        }
        return try await dispatch.offer(slot, pinned: nil, deliver: deliver)
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func nativeJobsOfferDevelopmentSigningOnlyForGrantedRepositories(granted: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = HostPairingTests().managedMac(at: root)
        defer { await closeAuditLogs(host) }
        host.releaseKeys = ReleaseKeychain(store: MemorySecretStore(), localStore: MemorySecretStore())
        let dispatch = try #require(host.github.native[.macOS])
        let (intake, _) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        defer { await intake.trace.timeline.flush() }
        if granted {
            let repository = GitHubRepository(id: 1, fullName: "owner/Project1", isPrivate: true, visibility: "private")
            let (key, _) = try await host.releaseKeys.addDevelopmentFixture()
            let grant = KeyGrant(.development, repository: repository)
            _ = try await host.releaseKeys.answer(.grant(key.id, key.revision, grant, login: "")) { [repository] }
        }
        dispatch.open(intake)
        let slot = GitHubJobDispatch.Slot(mac: host.management.hostID, number: 1)
        let job = try await offer(slot, to: dispatch) { _ in }
        #expect((job.developmentSigning != nil) == granted)
        let request = DevelopmentSigningJob.actions(repository: job.repositoryID, runner: job.runnerID, dispatch: job.id, workerObserved: false)
        if granted {
            await #expect(throws: HostSettingsError.self) { try await host.developmentSigning(for: request, on: nil) }
            guard case .audit(let page) = await host.answerAudit(.list(.init(dispatchID: job.id.uuidString))) else {
                throw HostLinkError.unexpectedReply
            }
            #expect(page.events.contains { $0.event == "signing.development" && $0.outcome == "refused" })
            try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
            try #require(dispatch.plan([], for: slot.mac).withdrawn.contains(job.id))
            #expect(dispatch.assignment(repository: 1, runner: job.runnerID, mac: slot.mac)?.developmentGrant == nil)
            #expect(dispatch.assignment(repository: 1, runner: job.runnerID, mac: slot.mac, observedWorker: job.id)?.developmentGrant != nil)
            let finishing = Task.immediate { try await dispatch.finish(slot, id: job.id, error: nil) }
            #expect(dispatch.assignment(repository: 1, runner: job.runnerID, mac: slot.mac, observedWorker: job.id) == nil)
            try await finishing.value
        }
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func nativeDispatchRequiresTheOpenScaleSetsLabels() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = GitHubJobDispatch(workload: .simulator)
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9],
            labels: [RunnerWorkload.simulator.rawValue.uppercased(), "Self-Hosted", "GPU"])
        dispatch.open(intake)
        let first = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 2)
        var receiver: UUID?
        let one = Task {
            try await offer(first, to: dispatch, labels: [1: ["self-hosted", "gpu"], 2: ["gpu"]]) { _ in receiver = first.mac }
        }
        defer { one.cancel() }
        try await waitUntil { dispatch.capacity(for: 1) == 1 }
        try dispatch.updateLabels([1: ["self-hosted"], 2: ["gpu"]], for: first.mac)
        #expect(dispatch.capacity(for: 1) == 0)
        let two = Task {
            try await offer(second, to: dispatch, labels: [1: ["SELF-HOSTED", "gpu", "extra"], 2: []]) { _ in receiver = second.mac }
        }
        defer { two.cancel() }
        try await waitUntil { dispatch.capacity(for: 2) == 2 }
        #expect(dispatch.capacity(for: 1) == 1)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        try await waitUntil { receiver != nil }
        #expect(receiver == second.mac)
        let body = try #require(await transport.requests.last?.httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: body)["name"] == "native-2")
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func coordinatorDispatchesOldestAssignmentsAcrossMacs(native: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = GitHubJobDispatch(workload: native ? .macOS : nil)
        let audit = AuditLog(root: root)
        dispatch.audit = audit
        defer { await #expect(throws: Never.self) { try await audit.close() } }
        let (a, transport) = try await publicIntake(1, at: root, runners: [9])
        let (b, _) = try await publicIntake(2, at: root.appending(path: "B"), runners: [10])
        dispatch.open(a)
        dispatch.open(b)
        let first = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 2)
        let idle = Task { try await offer(first, to: dispatch) { _ in } }
        defer { idle.cancel() }
        try await waitUntil { dispatch.capacity(for: 1) == 1 }
        for (intake, time) in [(a, "09:00"), (b, "08:00")] {
            let body = #"[{"messageType":"JobAssigned","workflowRunId":301,"runnerRequestId":0,"jobId":"\#(UUID())","queueTime":"2026-12-20T\#(time):00Z"}]"#
            let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(body.utf8))
            try dispatch.receive(events, statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        }
        let older = try await idle.value
        #expect(older.repositoryID == 2)
        #expect(dispatch.capacity(for: 1) == 0)
        #expect(dispatch.capacity(for: 2) == 1)
        let newer = try await offer(second, to: dispatch) { _ in }
        #expect(newer.repositoryID == 1)
        let data = try #require(await transport.requests.last?.httpBody)
        let jit = try JSONDecoder().decode([String: String].self, from: data)
        #expect(jit["name"] == (native ? "native-2" : second.name))
        let picked = UUID()
        let early = #"""
        [{"messageType":"JobCompleted","runnerRequestId":77,"jobId":"\#(picked)"},
         {"messageType":"JobCompleted","runnerRequestId":77,"jobId":"\#(picked)"}]
        """#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(early.utf8)),
                             statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let pickup = #"[{"messageType":"JobStarted","runnerId":9,"runnerRequestId":77}]"#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(pickup.utf8)),
                             statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let started = #"[{"messageType":"JobStarted","workflowRunId":302,"jobId":"\#(picked)","runnerId":9,"runnerRequestId":77}]"#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(started.utf8)),
                         statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let done = #"[{"messageType":"JobCompleted","runnerRequestId":77}]"#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(done.utf8)),
                         statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let enriched = #"[{"messageType":"JobCompleted","runnerId":9,"runnerRequestId":77,"workflowRunId":302}]"#
        for _ in 0..<2 {
            try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(enriched.utf8)),
                                 statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        }
        #expect(dispatch.plan([], for: second.mac).completed == [newer.id])
        #expect(dispatch.plan([], for: first.mac).completed.isEmpty)
        try await dispatch.finish(second, id: newer.id, error: nil)
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        #expect(dispatch.capacity(for: 1) == 0)
        await a.trace.timeline.flush()
        let entries = try timelineEntries(at: root.appending(path: "github-job-timeline.jsonl"))
        let sent = try #require(entries.first { $0["event"] as? String == "runnerDispatched" && $0["repositoryID"] as? Int == 1 })
        #expect(sent["macID"] as? String == second.mac.uuidString)
        #expect(sent["vmSlot"] as? Int == (native ? nil : 2) && sent["runnerID"] as? Int == 9)
        #expect(sent["dispatchID"] as? String == newer.id.uuidString)
        let trace = audit.trace
        let initial = try await trace(.init(dispatchID: newer.id.uuidString))
        #expect(initial.events.filter { $0.event == "dispatch.jobCompleted" }.count == 4)
        #expect(initial.events.first { $0.event == "dispatch.jobCompleted" }?.details["githubRunID"] == "302")
        let actual = try #require(initial.events.first { $0.event == "dispatch.jobStarted" })
        #expect(actual.details["scaleSetJobID"] == picked.uuidString && actual.details["demandRunID"] == "301")
        #expect(actual.details["githubRunID"] == "302" && actual.details["demandJobID"] != picked.uuidString)
        #expect(initial.events.contains { $0.event == "dispatch.candidate" && $0.outcome == "selected" })
        #expect(!String(decoding: try JSONEncoder().encode(initial), as: UTF8.self).contains("one-job"))
        let missing = try await trace(.init(githubRunID: "302", githubAttempt: 2))
        #expect(missing.coverage.gaps == ["unresolvedAttempt/" + newer.id.uuidString])
        let job = ActionJob(id: 223, name: "Build", status: "completed", conclusion: "success", htmlUrl: nil, steps: nil, runnerId: 9)
        for _ in 0..<2 { audit.identify([job], repository: 1, run: 302, attempt: 2) }
        let result = try await trace(.init(githubRunID: "302", githubAttempt: 2))
        #expect(result.coverage.gaps.isEmpty)
        #expect(result.events.filter { $0.details["actionsJobID"] == "223" }.count == 1)
        let open = ActionJob(id: 224, name: "Other", status: "in_progress", conclusion: nil, htmlUrl: nil, steps: nil, runnerId: 10)
        audit.identify([open], repository: 2, run: 303, attempt: nil)
        let unknown = try await trace(.init(githubRunID: "303", githubAttempt: 1))
        #expect(unknown.coverage.gaps == ["unresolvedAttempt/" + older.id.uuidString])
        audit.identify([open], repository: 2, run: 303, attempt: 1)
        let other = try await trace(.init(githubRunID: "303", githubAttempt: 1))
        #expect(other.events.contains { $0.details["actionsJobID"] == "224" })
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(done.utf8)),
                             statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let late = try await trace(.init(dispatchID: newer.id.uuidString))
        #expect(late.events.first?.event == "dispatch.jobCompleted" && late.events.first?.details["runnerID"] == "9")
        var timeout = actual
        timeout.event = "dispatch.withdrawn"
        timeout.outcome = "cancelled"
        var retry = timeout
        retry.event = "dispatch.reserved"
        retry.outcome = "pending"
        retry.operationID = UUID().uuidString
        retry.details["previousDispatchID"] = timeout.operationID
        retry.details["dispatchID"] = retry.operationID
        #expect(AuditTrace(events: [timeout, retry], gaps: []).summary.outcome == "pending")
        var latePickup = actual
        latePickup.event = "dispatch.jobCompleted"
        #expect(AuditTrace(events: [timeout, retry, latePickup], gaps: [], dispatchID: retry.operationID).summary.outcome == "pending")
        var replacementJob = retry
        replacementJob.event = "dispatch.actionsJob"
        replacementJob.outcome = "success"
        replacementJob.details["conclusion"] = "success"
        latePickup.event = "dispatch.actionsJob"
        latePickup.outcome = "failure"
        latePickup.details["conclusion"] = "failure"
        let delivered = AuditTrace(events: [timeout, retry, replacementJob, latePickup], gaps: [], dispatchID: retry.operationID)
        #expect(delivered.summary.outcome == "success")
        #expect(AuditTrace(events: [replacementJob], gaps: [], dispatchID: timeout.operationID).summary.outcome == "success")
        var failed = actual
        failed.event = "dispatch.listenerExit"
        failed.outcome = "failed"
        #expect(AuditTrace(events: [actual, failed], gaps: []).summary.outcome == "failed")
        #expect(AuditTrace(events: [failed], gaps: []).summary.outcome == "failed")
        var restored = failed
        restored.event = "dispatch.reserved"
        restored.outcome = "pending"
        #expect(AuditTrace(events: [restored, failed], gaps: []).summary.outcome == "failed")
        #expect(AuditTrace(events: [restored, failed], gaps: []).gaps.isEmpty)
        #expect(AuditTrace(events: [restored, failed], gaps: [], dispatchID: restored.operationID).gaps.count == 2)
        failed.event = "dispatch.released"
        #expect(AuditTrace(events: [actual, failed], gaps: []).summary.outcome == "unknown")
        var orphan = actual
        orphan.details["dispatchID"] = nil
        var completion = orphan
        completion.operationID = UUID().uuidString
        completion.event = "dispatch.jobCompleted"
        #expect(AuditTrace(events: [orphan, completion], gaps: []).summary.outcome == "completed")
        var duplicate = orphan
        duplicate.operationID = UUID().uuidString
        orphan.details["scaleSetJobID"] = nil
        completion.operationID = orphan.operationID
        #expect(AuditTrace(events: [duplicate, orphan, completion], gaps: []).summary.outcome == "completed")
        #expect(AuditTrace(events: [orphan, completion], gaps: []).summary.outcome == "completed")
        let conflict = #"[{"messageType":"JobCompleted","runnerRequestId":77,"runnerId":42}]"#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(conflict.utf8)),
                             statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let filtered = try await trace(.init(dispatchID: newer.id.uuidString))
        #expect(!filtered.events.contains { $0.details["runnerID"] == "42" })
        let mixed = #"""
        [{"messageType":"JobStarted","runnerId":35,"runnerRequestId":88},
         {"messageType":"JobCompleted","jobId":"2E97ABB1-C660-4F2C-9B5D-15E667BB5931","workflowRunId":304},
         {"messageType":"JobStarted","runnerRequestId":88,"jobId":"2E97ABB1-C660-4F2C-9B5D-15E667BB5931","workflowRunId":304}]
        """#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(mixed.utf8)),
                             statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let repeated = try await trace(.init(githubRunID: "304"))
        #expect(AuditTrace(events: repeated.events.reversed(), gaps: repeated.coverage.gaps).summary.outcome == "completed")
        let reordered = #"""
        [{"messageType":"JobCompleted","runnerRequestId":90,"workflowRunId":305},
         {"messageType":"JobStarted","runnerRequestId":90,"workflowRunId":305},
         {"messageType":"JobStarted","runnerRequestId":90,"jobId":"87A71341-B046-46B4-9C10-6885163E2C76","workflowRunId":305},
         {"messageType":"JobStarted","runnerRequestId":91,"workflowRunId":306},
         {"messageType":"JobCompleted","runnerId":35,"runnerRequestId":91,"workflowRunId":306},
         {"messageType":"JobStarted","runnerId":42,"runnerRequestId":91,"workflowRunId":306}]
        """#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(reordered.utf8)),
                             statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let firstCompletion = try await trace(.init(githubRunID: "305"))
        #expect(AuditTrace(events: firstCompletion.events.reversed(), gaps: []).summary.outcome == "completed")
        let separate = try await trace(.init(githubRunID: "306"))
        #expect(AuditTrace(events: separate.events.reversed(), gaps: []).summary.outcome == "running")
        let attempts = #"""
        [{"messageType":"JobCompleted","runnerRequestId":92,"workflowRunId":307,"workflowRunAttempt":1},
         {"messageType":"JobStarted","runnerRequestId":92,"workflowRunId":307,"workflowRunAttempt":2},
         {"messageType":"JobCompleted","runnerRequestId":92},
         {"messageType":"JobStarted","runnerId":35,"runnerRequestId":93,"workflowRunId":308},
         {"messageType":"JobCompleted","runnerId":42,"runnerRequestId":93,"workflowRunId":309},
         {"messageType":"JobCompleted","runnerId":35,"runnerRequestId":93}]
        """#
        try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(attempts.utf8)),
                             statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: a)
        let rerun = try await trace(.init(githubRunID: "307"))
        #expect(AuditTrace(events: rerun.events.reversed(), gaps: []).summary.outcome == "running")
        let earlier = try await trace(.init(githubRunID: "308"))
        #expect(earlier.events.contains { $0.event == "dispatch.jobCompleted" })
        var partial = orphan
        partial.details["runnerID"] = "42"
        partial.operationID = UUID().uuidString
        var resumed = completion
        resumed.details["runnerID"] = "42"
        resumed.details["attempt"] = "2"
        var old = completion
        old.operationID = UUID().uuidString
        old.details["attempt"] = "1"
        old.details["runnerID"] = "35"
        #expect(AuditTrace(events: [old, partial, resumed], gaps: []).summary.outcome == "completed")
        old.details["runnerID"] = nil
        resumed.details["runnerID"] = nil
        resumed.event = "dispatch.jobStarted"
        resumed.outcome = "running"
        #expect(AuditTrace(events: [old, partial, resumed], gaps: []).summary.outcome == "running")
        var last = resumed
        last.event = "dispatch.jobCompleted"
        last.operationID = UUID().uuidString
        last.details["runnerID"] = "42"
        #expect(AuditTrace(events: [old, resumed, last], gaps: []).summary.outcome == "completed")
        old.details["runnerID"] = "35"
        last.details["runnerID"] = "36"
        completion.details["runnerID"] = nil
        completion.operationID = UUID().uuidString
        #expect(AuditTrace(events: [completion, old, last, partial], gaps: []).summary.outcome == "running")
        var verified = actual
        verified.operationID = UUID().uuidString
        verified.category = "signing"
        verified.event = "signing.authorization"
        verified.outcome = "succeeded"
        verified.details["attempt"] = "2"
        #expect(AuditTrace(events: [verified], gaps: [], workflow: true).summary.outcome == "unknown")
        var previous = old
        previous.event = "dispatch.actionsJob"
        previous.details["conclusion"] = "failure"
        previous.outcome = "failure"
        var finished = actual
        finished.event = "dispatch.jobCompleted"
        #expect(AuditTrace(events: [previous, finished, verified], gaps: []).summary.outcome == "completed")
        var replacement = actual
        replacement.details["githubRunID"] = "310"
        replacement.details["attempt"] = "1"
        replacement.details["runnerID"] = "43"
        replacement.operationID = UUID().uuidString
        replacement.details["dispatchID"] = replacement.operationID
        #expect(AuditTrace(events: [last, replacement], gaps: []).summary.outcome == "running")
        var timedOut = replacement
        timedOut.event = "dispatch.actionsJob"
        timedOut.details["conclusion"] = "timed_out"
        timedOut.outcome = "timed_out"
        #expect(AuditTrace(events: [last, timedOut], gaps: []).summary.outcome == "failed")
        replacement.details["githubRunID"] = last.details["githubRunID"]
        #expect(AuditTrace(events: [last, replacement], gaps: []).summary.outcome == "completed")
        replacement.id = nil
        replacement.eventID = UUID().uuidString
        replacement.details["githubRunID"] = "310"
        replacement.details["previousDispatchID"] = newer.id.uuidString
        replacement.details["attempt"] = nil
        audit.record(replacement)
        replacement.eventID = UUID().uuidString
        replacement.details["githubRunID"] = nil
        replacement.details["attempt"] = "1"
        audit.record(replacement)
        let scoped = try await trace(.init(githubRunID: "310", githubAttempt: 1))
        #expect(scoped.events.filter { $0.event == "dispatch.jobStarted" }.count == 2)
        #expect(scoped.coverage.gaps.isEmpty)
        #expect(!scoped.events.contains { $0.details["dispatchID"] == newer.id.uuidString })
        #expect(result.events.contains { $0.event == "dispatch.reserved" })
        #expect(try await trace(.init(githubRunID: "302", githubAttempt: 1)).events.isEmpty)
    }

    @MainActor private func nextAssignment(_ slots: [GitHubJobDispatch.Slot], in dispatch: GitHubJobDispatch,
                                           for intake: GitHubJobDispatch.Intake) async throws -> GitHubJobDispatch.Slot? {
        let (selected, choice) = AsyncStream<GitHubJobDispatch.Slot>.makeStream()
        let offers = slots.map { slot in
            Task.immediate {
                try await offer(slot, to: dispatch) { _ in choice.yield(slot) }
            }
        }
        defer { for task in offers { task.cancel() } }
        try #require(dispatch.capacity(for: intake.repository) == slots.count)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        var choices = selected.makeAsyncIterator()
        return await choices.next()
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func coordinatorAccountsForPairedBuildsWhenRankingOffers(_ native: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = HostPairingTests().managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let dispatch = native ? try #require(host.github.native[.macOS]) : host.github.dispatch
        let (intake, _) = try await publicIntake(1, at: root, runners: [9])
        defer { await intake.trace.timeline.flush() }
        dispatch.open(intake)
        let localVM = UUID()
        host.vmControls = PublicRunnerControls(installation: host.installation, pairingID: localVM)
        let busy = GitHubJobDispatch.Slot(mac: native ? host.management.hostID : localVM, number: 1)
        let idle = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        dispatch.runnerOrder = { [busy.mac, idle.mac] }
        let history = host.operations.history
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        let id = history.begin(HostRun(operation: operation, client: HostPairing(id: UUID(), name: "Client", key: Data())))
        history.record(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: "Local")), for: id)
        history.record(.operation(.output(Data(), startedOn: "Local")), for: id)
        defer { history.interrupt(id) }

        #expect(try await nextAssignment([busy, idle], in: dispatch, for: intake) == idle)
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [nil, 90, 180] as [TimeInterval?], [false, true])
    func coordinatorAccountsForOtherJobsOnTheSameMac(idleSeconds: TimeInterval?, native: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = GitHubJobDispatch(workload: native ? .macOS : nil)
        let (a, _) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        let (b, _) = try await publicIntake(2, at: root, runners: [10], setID: 2)
        defer {
            await a.trace.timeline.flush()
            await b.trace.timeline.flush()
        }
        dispatch.open(a)
        dispatch.open(b)
        let busy = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let spare = GitHubJobDispatch.Slot(mac: busy.mac, number: 2)
        let idle = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let durations = JobDurations(root: root)
        dispatch.durations = durations
        dispatch.runnerOrder = { [busy.mac, idle.mac] }
        if let idleSeconds {
            let key = JobDurations.Job.github(route: native ? .runner : .publicVM, repository: 1, workflow: "ci.yml", name: "Build")
            let end = Date.now
            durations.record([.init(job: key, mac: busy.mac, startedAt: end - 60, exitedAt: end),
                              .init(job: key, mac: idle.mac, startedAt: end - idleSeconds, exitedAt: end)])
        }
        _ = try await offer(busy, to: dispatch) { _ in }
        #expect(try await nextAssignment([spare, idle], in: dispatch, for: b) == (idleSeconds == 180 ? spare : idle))
        _ = await durations.warning()
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [true, false], [false, true])
    func coordinatorUsesOnlyIdleMacsAndRetriesFailedDelivery(measured: Bool, native: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatch = GitHubJobDispatch(workload: native ? .macOS : nil)
        let audit = AuditLog(root: root)
        dispatch.audit = audit
        defer { await #expect(throws: Never.self) { try await audit.close() } }
        let (a, transport) = try await publicIntake(1, at: root, runners: [9, 10])
        dispatch.open(a)
        let first = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 2)
        let durations = JobDurations(root: root)
        dispatch.durations = durations
        let key = JobDurations.Job.github(route: measured == native ? .runner : .publicVM, repository: 1, workflow: "ci.yml", name: "Build")
        durations.record([.init(job: key, mac: first.mac, startedAt: Date(timeIntervalSinceNow: -45), exitedAt: .now),
                          .init(job: key, mac: second.mac, startedAt: Date(timeIntervalSinceNow: -15), exitedAt: .now)])
        _ = await durations.warning()
        let disconnected = measured ? second : first
        func wait(_ slot: GitHubJobDispatch.Slot) -> Task<GitHubRunnerJob, any Error> {
            Task {
                try await offer(slot, to: dispatch) { job in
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
        let choices = try await audit.trace(.init(event: "dispatch.candidate", outcome: "selected"))
        let retry = try await audit.trace(.init(dispatchID: job.id.uuidString))
        #expect(retry.events.contains { $0.event == "dispatch.delivery" && $0.outcome == "failed" })
        #expect(AuditTrace(events: retry.events.reversed(), gaps: []).attempts.count == 2)
        #expect(choices.events.count == 2 && choices.events.allSatisfy { $0.details["rank"] == "0" })
        if measured {
            #expect(choices.events.last?.details["samples"] == "1")
            #expect(choices.events.last?.details["basis"] == "relative")
        }
        let requests = await transport.requests
        #expect(requests.suffix(3).map(\.httpMethod) == ["POST", "DELETE", "POST"])
        let data = try #require(requests[3].httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: data)["name"] == (native ? "native-\(disconnected.number)" : disconnected.name))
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
    func coordinatorReissuesPollAsSharedCapacityChanges() async throws {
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

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func coordinatorRestoresRunningSlotsAndRefreshesDemandWhenAnExitArrivesFirst(pickedUp: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1, after: [
            .init(path: "/_apis/runtime/runnerscalesets/1", body: #"{"statistics":{"totalAssignedJobs":0}}"#)
        ])
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let time = Mutex(Date())
        let dispatch = GitHubJobDispatch(now: { time.withLock { $0 } })
        try dispatch.restore(in: root)
        dispatch.open(intake)
        let job = try await dispatch.offer(slot, pinned: nil) { _ in time.withLock { $0.addTimeInterval(10) } }
        if pickedUp {
            let started = #"[{"messageType":"JobStarted","runnerId":9,"runnerRequestId":0}]"#
            try dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(started.utf8)),
                                 statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        }
        time.withLock { $0.addTimeInterval(299) }
        let restarted = GitHubJobDispatch(now: { time.withLock { $0 } })
        try restarted.restore(in: root)
        restarted.open(.init(set: intake.set, trace: intake.trace, authorize: { nil }))
        #expect(restarted.plan([], for: slot.mac).withdrawn.isEmpty)
        time.withLock { $0.addTimeInterval(1) }
        #expect(restarted.plan([], for: slot.mac).withdrawn == (pickedUp ? [] : [job.id]))
        #expect(restarted.owns(repository: 1, runner: job.runnerID, mac: slot.mac))
        #expect(restarted.capacity(for: 1) == 1)
        let spare = GitHubJobDispatch.Slot(mac: UUID(), number: 2)
        let idle = Task {
            try await restarted.offer(spare, pinned: nil) { _ in Issue.record("The previous job already has a runner") }
        }
        defer { idle.cancel() }
        try await waitUntil { restarted.capacity(for: 1) == 2 }
        let finishing = Task.immediate { try await restarted.finish(slot, id: job.id, error: nil) }
        #expect(!restarted.owns(repository: 1, runner: job.runnerID, mac: slot.mac))
        try await finishing.value
        #expect(restarted.capacity(for: 2) == 1)
        #expect(await transport.requests.suffix(2).map(\.httpMethod) == ["DELETE", "GET"])
        let empty = GitHubJobDispatch()
        try empty.restore(in: root)
        #expect(empty.capacity(for: 1) == 0)
        idle.cancel()
        _ = await idle.result
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func coordinatorKeepsTheFirstPickupDeadlineForLegacyRegistrations() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (intake, _) = try await publicIntake(1, at: root, runners: [], assigned: 1)
        let mac = UUID()
        let id = UUID()
        let saved = """
        {"running":[{"mac":"\(mac)","number":1},{"id":"\(id)","repository":1,"runner":9,"completed":false}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        try Data(saved.utf8).write(to: root.appending(path: "PublicVMRunners.json"))
        let time = Mutex(Date())
        func restart() throws -> GitHubJobDispatch {
            let coordinator = GitHubJobDispatch(now: { time.withLock { $0 } })
            try coordinator.restore(in: root)
            return coordinator
        }
        #expect(try restart().plan([], for: mac).withdrawn.isEmpty)
        #expect(try !restart().servesPrivateCache(.init(repository: 1, owner: 42, isPublic: false), on: mac))
        time.withLock { $0.addTimeInterval(240) }
        try restart().open(intake)
        time.withLock { $0.addTimeInterval(60) }
        #expect(try restart().plan([], for: mac).withdrawn == [id])
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func coordinatorRemovesTheRunnerWhenThePairingEnds() async throws {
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
    func coordinatorReportsPolicyFailureAndKeepsOtherRepositoriesOpen() async throws {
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
    func coordinatorWithdrawsOnlyTheSurplusRunnerWhenAnotherJobIsRunning() async throws {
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
        #expect(dispatch.assignment(repository: 1, runner: busy.runnerID, mac: second.mac)?.id == busy.id)
        #expect(await transport.requests.filter { $0.url?.lastPathComponent == "generatejitconfig" }.count == 2)
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func coordinatorReassignsAnUnstartedJobAfterGitHubRenewsTheAssignment(native: Bool, renewedBeforeExit: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let set = "/_apis/runtime/runnerscalesets/1"
        let (intake, transport) = try await publicIntake(1, at: root, runners: [], assigned: 2, after: [
            .init(path: set + "/generatejitconfig", body: #"{"encodedJITConfig":"one","runner":{"id":9}}"#),
            .init(path: set + "/generatejitconfig", body: #"{"encodedJITConfig":"two","runner":{"id":10}}"#),
            .init(path: "/_apis/distributedtask/pools/0/agents/9", body: ""),
            .init(path: set, body: #"{"statistics":{"totalAssignedJobs":\#(renewedBeforeExit ? 2 : 1)}}"#),
            .init(path: set + "/generatejitconfig", body: #"{"encodedJITConfig":"retry","runner":{"id":11}}"#),
            .init(path: "/_apis/distributedtask/pools/0/agents/11", body: ""),
            .init(path: set + "/generatejitconfig", body: #"{"encodedJITConfig":"replacement","runner":{"id":12}}"#),
            .init(path: "/_apis/distributedtask/pools/0/agents/12", body: ""),
            .init(path: set, body: #"{"statistics":{"totalAssignedJobs":2}}"#),
            .init(path: set + "/generatejitconfig", body: #"{"encodedJITConfig":"next","runner":{"id":13}}"#)
        ])
        let time = Mutex(Date())
        let dispatch = GitHubJobDispatch(workload: native ? .simulator : nil, now: { time.withLock { $0 } })
        dispatch.open(intake)
        let stalled = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let busy = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let spare = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let first = try await offer(stalled, to: dispatch) { _ in }
        _ = try await offer(busy, to: dispatch) { _ in }
        var receiver: UUID?
        func wait(_ slot: GitHubJobDispatch.Slot) -> Task<GitHubRunnerJob, any Error> {
            Task { try await offer(slot, to: dispatch) { _ in receiver = slot.mac } }
        }
        let sameMac = wait(.init(mac: stalled.mac, number: 2))
        defer { sameMac.cancel() }
        try await waitUntil { dispatch.capacity(for: 2) == 1 }
        let interrupted = Task {
            let candidate = GitHubJobDispatch.Slot(mac: renewedBeforeExit ? spare.mac : UUID(), number: 2)
            return try await offer(candidate, to: dispatch) { _ in
                if renewedBeforeExit && !native { throw PublicRunnerControls.Paused() }
                if renewedBeforeExit { throw CancellationError() }
                throw HostLinkError.unexpectedReply
            }
        }
        defer { interrupted.cancel() }
        try await waitUntil { dispatch.capacity(for: 2) == 2 }
        let otherMac = wait(spare)
        defer { otherMac.cancel() }
        try await waitUntil { dispatch.capacity(for: 2) == 3 }

        func receive(_ body: String, assigned: Int) throws {
            let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(body.utf8))
            try dispatch.receive(events, statistics: .init(totalAssignedJobs: assigned, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        }
        try receive(#"[{"messageType":"JobStarted","runnerId":10,"runnerRequestId":0}]"#, assigned: 2)
        time.withLock { $0.addTimeInterval(299) }
        #expect(dispatch.plan([], for: stalled.mac).withdrawn.isEmpty)
        let renewal = #"[{"messageType":"JobAssigned","runnerRequestId":0}]"#
        try receive(#"[{"messageType":"JobCompleted","runnerId":0,"runnerRequestId":0}]"#, assigned: 1)
        if renewedBeforeExit { try receive(renewal, assigned: 2) }
        time.withLock { $0.addTimeInterval(1) }
        try #require(dispatch.plan([], for: stalled.mac).withdrawn == [first.id])
        #expect(dispatch.plan([], for: busy.mac).withdrawn.isEmpty)
        #expect(dispatch.capacity(for: 2) == 3)
        try await dispatch.finish(stalled, id: first.id, error: nil)
        if !renewedBeforeExit { try receive(renewal, assigned: 2) }
        try await waitUntil { receiver != nil }
        try #require(receiver == spare.mac)
        if renewedBeforeExit && !native {
            await #expect(throws: PublicRunnerControls.Paused.self) { _ = try await interrupted.value }
        } else if renewedBeforeExit {
            await #expect(throws: CancellationError.self) { _ = try await interrupted.value }
        } else {
            await #expect(throws: HostLinkError.self) { _ = try await interrupted.value }
        }
        let job = try await otherMac.value
        #expect(job.runnerID == 12 && job.repositoryID == 1)
        #expect(dispatch.plan([], for: spare.mac).withdrawn.isEmpty)
        #expect(dispatch.capacity(for: 2) == 1)
        #expect(await transport.requests.suffix(5).map(\.httpMethod) == ["DELETE", "GET", "POST", "DELETE", "POST"])

        receiver = nil
        let last = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let remaining = wait(last)
        defer { remaining.cancel() }
        try await waitUntil { dispatch.capacity(for: 2) == 2 }
        if renewedBeforeExit { time.withLock { $0.addTimeInterval(300) } }
        try await dispatch.finish(spare, id: job.id, error: renewedBeforeExit ? nil : "Listener failed to launch")
        try await waitUntil { receiver != nil }
        #expect(receiver == last.mac)
    }

    enum ScaleSetChange: CaseIterable { case none, removed, replaced }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true], ScaleSetChange.allCases)
    func coordinatorRestoresPickupRetriesOnlyForTheOriginalScaleSet(sameMac: Bool, change: ScaleSetChange) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let jit = "/_apis/runtime/runnerscalesets/1/generatejitconfig"
        let (intake, _) = try await publicIntake(1, at: root, runners: [], assigned: 2, after: [
            .init(path: jit, body: #"{"encodedJITConfig":"one","runner":{"id":9}}"#),
            .init(path: jit, body: #"{"encodedJITConfig":"two","runner":{"id":10}}"#),
            .init(path: "/_apis/distributedtask/pools/0/agents/9", body: ""),
            .init(path: "/_apis/distributedtask/pools/0/agents/10", body: "")
        ])
        let time = Mutex(Date())
        let dispatch = GitHubJobDispatch(now: { time.withLock { $0 } })
        try dispatch.restore(in: root)
        try dispatch.updateScaleSetRegistration(for: 1, name: "coordinator")
        dispatch.open(intake)
        let mac = UUID()
        let first = GitHubJobDispatch.Slot(mac: mac, number: 1)
        let second = GitHubJobDispatch.Slot(mac: sameMac ? mac : UUID(), number: 2)
        let one = try await offer(first, to: dispatch) { _ in }
        let two = try await offer(second, to: dispatch) { _ in }
        try dispatch.restore(in: root)
        time.withLock { $0.addTimeInterval(300) }
        #expect(dispatch.plan([], for: mac).withdrawn.contains(one.id))
        #expect(dispatch.plan([], for: second.mac).withdrawn.contains(two.id))
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        try await dispatch.finish(first, id: one.id, error: nil)
        try await dispatch.finish(second, id: two.id, error: nil)
        if change == .removed { try dispatch.updateScaleSetRegistration(for: 1, name: nil) }

        let restarted = GitHubJobDispatch()
        try restarted.restore(in: root)
        try restarted.updateScaleSetRegistration(for: 1, name: "coordinator")
        let setID = change == .replaced ? 2 : 1
        let (reopened, _) = try await publicIntake(1, at: root, runners: [], setID: setID, after: [11, 12].map { id in
            .init(path: "/_apis/runtime/runnerscalesets/\(setID)/generatejitconfig", body: #"{"encodedJITConfig":"retry","runner":{"id":\#(id)}}"#)
        })
        defer {
            await intake.trace.timeline.flush()
            await reopened.trace.timeline.flush()
        }
        restarted.open(reopened)
        let other = UUID()
        restarted.runnerOrder = { [mac, second.mac, other] }
        let (selected, choice) = AsyncStream<UUID>.makeStream()
        let offers = [first, second, .init(mac: other, number: 1), .init(mac: other, number: 2)].map { slot in
            Task.immediate { try await offer(slot, to: restarted) { _ in choice.yield(slot.mac) } }
        }
        defer { for task in offers { task.cancel() } }
        try #require(restarted.capacity(for: 2) == 4)
        try restarted.receive([], statistics: .init(totalAssignedJobs: 2, totalAvailableJobs: 0), pollID: UUID(), in: reopened)
        var receivers = Set<UUID>()
        for await mac in selected.prefix(2) { receivers.insert(mac) }
        let expected = change == .none ? [other] : [mac, sameMac ? other : second.mac]
        #expect(receivers == Set(expected))
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func coordinatorReadsCurrentDemandBeforeAcknowledgingAnAssignmentWithoutStatistics() async throws {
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
    func coordinatorLeavesTheMessageUnacknowledgedWhenStatisticsAreUnavailable(status: Int) async throws {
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
    func coordinatorDispatchesTheNextJobBeforeTheCompletedGuestExits() async throws {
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
        #expect(dispatch.owns(repository: 1, runner: 9, mac: first.mac))
        #expect(!dispatch.owns(repository: 1, runner: 9, mac: second.mac))
        let waiting = Task { try await dispatch.offer(second, pinned: nil) { _ in } }
        defer { waiting.cancel() }
        try await waitUntil { dispatch.capacity(for: 1) == 2 }
        let body = #"[{"messageType":"JobCompleted","runnerId":9},{"messageType":"JobAssigned","runnerRequestId":78}]"#
        let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(body.utf8))
        try dispatch.receive(events, statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        try #require(dispatch.capacity(for: 1) == 1)
        let restarted = GitHubJobDispatch()
        try restarted.restore(in: root)
        #expect(!dispatch.owns(repository: 1, runner: 9, mac: first.mac))
        #expect(!restarted.owns(repository: 1, runner: 9, mac: first.mac))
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
    func coordinatorAcquiresOffersAndProvisionsFromTheAssignmentCount(initiallyIdle: Bool) async throws {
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
    func coordinatorLeavesTheOfferUnacknowledgedWhenAcquisitionFails() async throws {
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
    func coordinatorRetriesFailedRemovalWithoutOccupyingTheVM() async throws {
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
        try await restarted.retryRemovals(for: 1) { try await a.set.removeRunner($0) }
        #expect(await transport.requests.suffix(2).map(\.httpMethod) == ["DELETE", "DELETE"])
    }

    enum LabelChange: CaseIterable {
        case idle, busy, stalePublicOffer, staleReleaseOffer, staleXcodeOffer, staleXcodeAssignment
        case removedCustomLabel, removedCustomLabelWithAssignment
    }

    @MainActor @Test(arguments: LabelChange.allCases)
    func replacesStaleScaleSetLabelsAfterRegisteredRunnersFinish(_ change: LabelChange) async throws {
        let sets = "/_apis/runtime/runnerscalesets"
        let requiresNewQueue = change != .idle && change != .busy
        let hasActiveRunner = change == .busy || change == .staleXcodeAssignment
        let hasAssignment = change == .staleXcodeAssignment || change == .removedCustomLabelWithAssignment
        let keepSet = hasActiveRunner || hasAssignment
        let oldLabels: [String] = switch change {
        case .stalePublicOffer: [PublicRunnerStatus.label]
        case .staleReleaseOffer: [PublicRunnerStatus.label, "xcode-runnerkit-pypi", "xcode-runnerkit-release"]
        case .idle, .busy: ["old"]
        case .removedCustomLabel, .removedCustomLabelWithAssignment: ["new", "gpu"]
        default: ["ios-simulator-27.2"]
        }
        let newLabel = change == .staleReleaseOffer ? PublicRunnerStatus.label : "new"
        let labels = requiresNewQueue ? [newLabel] : oldLabels + [newLabel]
        let old = scaleSet(1, oldLabels)
        let fresh = scaleSet(2, labels)
        let assigned = hasAssignment ? 1 : 0
        let available = [.staleXcodeOffer, .stalePublicOffer, .staleReleaseOffer].contains(change) ? 1 : 0
        let registered = hasActiveRunner ? 1 : 0
        var replies: [GitHubTestTransport.Reply] = [
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[\#(old)]}"#),
        ]
        if !requiresNewQueue { replies.append(.init(path: sets + "/1", body: old)) }
        replies.append(.init(path: sets + "/1", body: #"{"statistics":{"totalAvailableJobs":\#(available),"totalAcquiredJobs":0,"totalAssignedJobs":\#(assigned),"totalRunningJobs":0,"totalRegisteredRunners":\#(registered)}}"#))
        if !keepSet {
            replies += [.init(path: sets + "/1", body: "", status: 204), .init(path: sets, body: fresh)]
        }
        let selected = keepSet ? 1 : 2
        replies.append(.init(path: sets + "/\(selected)/sessions", body: #"{"sessionId":"00000000-0000-0000-0000-000000000001","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue","statistics":{"totalAssignedJobs":\#(assigned),"totalAvailableJobs":0}}"#))
        let transport = GitHubTestTransport(replies)
        let grant = GitHubRunnerScaleSet.Grant(repository: "example/project", registrationToken: "test")
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = directory.appending(path: "session.json")
        let set = try await GitHubRunnerScaleSet.connect(grant: grant, name: "runner", labels: labels, owner: "runner",
            sessionFile: session, renewGrant: { grant }, transport: { try await transport.send($0) })
        if keepSet {
            let timeline = GitHubJobTimeline(logsDirectory: directory)
            let jobs = GitHubJobDispatch(workload: .simulator)
            let trace = GitHubJobTimeline.Context(timeline: timeline, repositoryID: 1, workload: .simulator, listener: .init(name: "runner"))
            try await set.listen(for: jobs, trace: trace, authorize: { nil })
            #expect(set.needsLabelRefresh)
            #expect(set.hasStaleRoutingLabels == requiresNewQueue)
            #expect(await transport.requests.last?.url?.lastPathComponent == "sessions")
        }
        let requests = await transport.requests
        #expect(requests.contains { $0.httpMethod == "DELETE" && $0.url?.path == sets + "/1" } == !keepSet)
        #expect(requests.contains { $0.httpMethod == "POST" && $0.url?.path == sets } == !keepSet)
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
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/Project","private":false,"visibility":"public"}"#),
        ])
        let client = await transport.client
        await #expect(throws: ProvisioningError.self) {
            if issueToken { _ = try await client.authorizeJob(in: 1, accessToken: "user") }
            else { _ = try await client.admittedRepository(1, scope: .privateRunners, accessToken: "user") }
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
        let grant = try await client.authorizeJob(in: 1, scope: .publicRunners, accessToken: "user")
        #expect(grant.registrationToken == "registration")
        #expect(grant.ownerID == 42)
        await #expect(throws: ProvisioningError.self) {
            _ = try await client.admittedRepository(1, scope: .publicRunners, accessToken: "user")
        }
        await #expect(throws: ProvisioningError.self) {
            _ = try await client.authorizeJob(in: 1, scope: .publicRunners, accessToken: "user")
        }
        #expect(await transport.requests.count == 6)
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
        let check = CacheMessage(.checkAccess, runID: 18)
        async let first = guest.request(check)
        async let second = guest.request(check)
        let grants = await (first, second)
        #expect(grants.0 != nil && grants.1 != nil)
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

    @Test func compilerBurstKeepsQueuedOutputsAndSmallWrites() async throws {
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { close(sockets[0]) }
        let host = try VMWire(sockets[0])
        let guest = try GuestCompilerCache(connection: FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true))
        let output = Data("object".utf8)
        let key = CacheKey(.object, hashing: output)
        let count = ProcessInfo.processInfo.activeProcessorCount + 2

        // Submit on the guest actor before the host can answer the first lookup.
        func enqueue(on guest: isolated GuestCompilerCache) -> [Task<Data?, Never>] {
            let reads = (0..<count).map { _ in
                Task.immediate { await guest.request(CacheMessage(.read(key), runID: 18)) }
            }
            let cancelled = Task.immediate { await guest.request(CacheMessage(.read(key), runID: 18)) }
            cancelled.cancel()
            return reads + [Task.immediate { await guest.request(CacheMessage(.stage(key, output), runID: 18)) }]
        }
        let requests = await enqueue(on: guest)
        let replies = Task {
            var received = 0
            while true {
                let request = try await host.receive(VMCacheRequest.self, timeout: .seconds(6), limit: VMWire.cacheLimit)
                guard case .exchange(let message) = request else {
                    try await host.send(VMCacheReply(nil, available: false, acceptsWrites: false))
                    return received
                }
                let reply: Data? = if case .read = message.operation { output } else { nil }
                try await host.send(VMCacheReply(reply, available: true, acceptsWrites: true))
                received += 1
            }
        }
        for (index, task) in requests.enumerated() {
            #expect(await task.value == (index < count ? output : nil))
        }
        await guest.finish()
        #expect(try await replies.value == requests.count)
    }

    @Test(arguments: [false, true])
    func groupedReadsKeepTheirTicketsAcrossCancellationAndPartialReplies(interrupted: Bool) async throws {
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { close(sockets[0]) }
        let host = try VMWire(sockets[0])
        let guest = try GuestCompilerCache(connection: FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true))
        let keys = (0...5).map { CacheKey(.object, hashing: Data([UInt8($0)])) }
        func enqueue(on guest: isolated GuestCompilerCache) -> [Task<Data?, Never>] {
            keys.enumerated().map { index, key in
                let operation: CacheOperation = index == 4 ? .stage(key, Data([4])) : .read(key)
                return Task.immediate { await guest.request(CacheMessage(operation, runID: 18)) }
            }
        }
        func receive() async throws -> VMCacheRequest {
            try await host.receive(VMCacheRequest.self, timeout: .seconds(6), limit: VMWire.cacheLimit)
        }
        func answer(_ value: Data?, additional: [Data?] = []) async throws {
            try await host.send(VMCacheReply(value, available: true, acceptsWrites: true, additionalValues: additional))
        }

        let requests = await enqueue(on: guest)
        guard case .exchange(let first) = try await receive(), case .read(keys[0]) = first.operation else {
            throw HostLinkError.unexpectedReply
        }
        try await answer(keys[0].digest)
        guard case .read(let batch, 18) = try await receive() else { throw HostLinkError.unexpectedReply }
        #expect(batch == Array(keys[1...3]))
        requests[2].cancel()
        #expect(await requests[2].value == nil)
        try await answer(keys[1].digest, additional: interrupted ? [keys[2].digest] : [])
        // The first caller gets its result before a later transfer can block or fail.
        #expect(await requests[1].value == keys[1].digest)
        guard case .next(let skipped) = try await receive() else { throw HostLinkError.unexpectedReply }
        #expect(skipped == (interrupted ? 0 : 1))
        if interrupted {
            shutdown(host.fd, SHUT_RDWR)
            for (index, task) in requests.enumerated() {
                #expect(await task.value == (index < 2 ? keys[index].digest : nil))
            }
            return
        }
        try await answer(keys[3].digest)
        guard case .exchange(let write) = try await receive(), case .stage(keys[4], _) = write.operation else {
            throw HostLinkError.unexpectedReply
        }
        try await answer(nil)
        guard case .exchange(let following) = try await receive(), case .read(keys[5]) = following.operation else {
            throw HostLinkError.unexpectedReply
        }
        // The last caller can leave while the host is sending its result.
        // Finish must drain that frame before submitting the preceding write.
        requests[5].cancel()
        #expect(await requests[5].value == nil)
        async let finish: Void = guest.finish()
        try await answer(keys[5].digest)
        guard case .finish = try await receive() else { throw HostLinkError.unexpectedReply }
        try await answer(nil)
        await finish
        for (index, task) in requests.enumerated() {
            #expect(await task.value == ([0, 1, 3].contains(index) ? keys[index].digest : nil))
        }
    }

    @available(macOS 27, *)
    @Test func groupedCompilerRepliesPreserveOrderAndFitTheCacheFrame() async throws {
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { for fd in sockets { close(fd) } }
        let host = try VMWire(sockets[0])
        let guest = try VMWire(sockets[1])
        let keys = (0...3).map { CacheKey(.object, hashing: Data([UInt8($0)])) }
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let session = CompilerJobSession(client: CompilerSession(read: { key in
            if key == keys[0] { for await _ in waiting {} }
            if key == keys[1] { release.finish(); return nil }
            if key == keys[3] { return Data(repeating: 0, count: CacheKey.maxBytes) }
            return key.digest
        }, submit: nil))
        async let serving: Void = VMImage.serveCompiler(session, on: host)
        defer { shutdown(guest.fd, SHUT_RDWR) }
        try await guest.send(VMCacheRequest.read(keys, runID: 18))
        let result = try await guest.receive(VMCacheReply.self, timeout: .seconds(6), limit: VMWire.cacheLimit)
        #expect(result.value == keys[0].digest)
        #expect(result.additionalValues == [nil, keys[2].digest])
        #expect(result.available && !result.acceptsWrites)
        try await guest.send(VMCacheRequest.next(skipping: 0))
        let last = try await guest.receive(VMCacheReply.self, timeout: .seconds(6), limit: VMWire.cacheLimit)
        #expect(last.value?.count == CacheKey.maxBytes)
        try await guest.send(VMCacheRequest.finish)
        _ = try await guest.receive(VMCacheReply.self, timeout: .seconds(6))
        await serving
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
        (VMReport(usage: .init(hits: 3, cacheableTasks: 5), exitStatus: 0), nil),
        (VMReport(exitStatus: 4), "The guest Actions listener ended with status 4."),
        (VMReport(), "The guest Actions listener failed."),
        ({
            var report = VMReport(error: "Connection lost")
            report.lostGuestReport = true
            return report
        }(), "The guest Actions listener could not start. Connection lost"),
        (VMReport(error: "Proxy unavailable"), "The guest Actions listener could not start. Proxy unavailable")
    ])
    func onlyTheSingleJobConfigurationCrossesTheGuestSocket(report: VMReport, expectedError: String?) async throws {
        let activities = RunActivityCounter()
        let job = GitHubRunnerJob(id: UUID(), repositoryID: 1, repository: "example/project", runnerID: 9, jit: "one-job", policy: nil, swiftBatchCount: 8)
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
            guard case .run("one-job", let access, 8, nil) = job else { throw HostLinkError.unexpectedReply }
            if report.error == nil || report.lostGuestReport == true {
                var forwarded = VMReport()
                forwarded.forwarded = true
                try await guest.send(forwarded)
                #expect(try await guest.receive(Bool.self, timeout: .seconds(5)))
            }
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
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let coordinator = UUID()
        let audit = RunnerAudit(job: job, slot: 1, coordinator: coordinator, installation: installation, settings: nil)
        var retired = false
        var measured: CompilationCacheUsage?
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
                }, measured: { measured = $0 }, audit: audit, launched: {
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
        if report.exitStatus == 0 { audit.cleanupFailed = true }
        if report.lostGuestReport == true { audit.workerObserved() }
        audit.ended(failed: expectedError != nil || audit.cleanupFailed, withdrawn: false, cancelled: false)
        audit.cleanedUp()
        let observations = try installation.auditQueue.delivery(for: coordinator).reports
        let result = try #require(observations.first { $0.name == "runner.listenerExit" })
        #expect(result.source == .vm && result.operation == job.id)
        #expect(observations.contains { $0.name == "runner.launched" } == (report.error == nil || report.lostGuestReport == true))
        #expect(result.details["guestStatus"] == report.exitStatus.map(String.init))
        if report.exitStatus == 0 {
            #expect(result.reason == "workerNotObserved")
            #expect(observations.contains { $0.name == "runner.cleanup" && $0.outcome == "failed" })
        }
        if report.lostGuestReport == true {
            #expect(result.reason == "guestStatusMissing")
            #expect(result.details["executionMS"] == nil)
        }
        else if report.error != nil { #expect(result.reason == "startupFailed") }
        if report.exitStatus == nil && report.error == nil { #expect(result.outcome == "unknown") }
        #expect(measured == report.usage)
        #expect(retired)
        #expect(activities.started == 1 && activities.active == 0)
    }

    @MainActor @Test func signingRelayEndsAnAbandonedChallengeBeforeTheNextProduct() async throws {
        var channel: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &channel) == 0)
        defer { for fd in channel { close(fd) } }
        let supervisor = try VMWire(channel[0])
        let worker = try VMWire(channel[1])
        for abandoned in [true, false] {
            var sockets: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
            defer { for fd in sockets { close(fd) } }
            let guest = try VMWire(sockets[0])
            let relay = try VMWire(sockets[1])
            async let service: Void = VMListener.relaySigning(from: relay, to: worker) {}
            try await guest.send(SigningFrame())
            _ = try await supervisor.receive(SigningFrame.self, timeout: .seconds(2))
            if abandoned {
                try await supervisor.send(SigningFrame(challenge: "challenge"))
                _ = try await guest.receive(SigningFrame.self, timeout: .seconds(2))
                shutdown(guest.fd, SHUT_RDWR)
                let cancelled = try await supervisor.receive(SigningFrame.self, timeout: .seconds(2))
                #expect(cancelled.done == true)
            }
            let submission = UUID()
            let certificate = String(repeating: "A", count: 40)
            try await supervisor.send(SigningFrame(done: true, submissionID: submission, certificateSHA1: certificate))
            if !abandoned {
                let response = try await guest.receive(SigningFrame.self, timeout: .seconds(2))
                #expect(response.done == true)
                #expect(response.submissionID == submission)
                #expect(response.certificateSHA1 == certificate)
            }
            try await service
        }
    }

    @MainActor @Test func signingBridgeAnswersRetriesWhenTheCoordinatorIsUnavailable() async throws {
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { for fd in sockets { close(fd) } }
        let supervisor = try VMWire(sockets[0])
        let worker = try VMWire(sockets[1])
        let job = ReleaseSigning(repository: 12, runner: 27, publicVM: true)
        async let service: Void = job.serve(supervisor, coordinator: nil, settings: nil)
        for _ in 0..<2 {
            try await worker.send(SigningFrame())
            let reply = try await worker.receive(SigningFrame.self, timeout: .seconds(2))
            #expect(reply.done == true && reply.error != nil)
        }
        shutdown(worker.fd, SHUT_RDWR)
        await service
    }

    @Test func keyDispatchBindsTheReceiptToTheFirstAttemptAndProtectedCommit() async throws {
        let repo = GitHubRepository(id: 12, fullName: "owner/repo", isPrivate: true, visibility: "private")
        let user = SigningUser(id: 2, login: "alice", type: "User")
        var grant = KeyGrant(.read, repository: repo)
        grant.user = user
        let id = UUID()
        let transport = GitHubTestTransport([
            .init(path: "/repositories/12", body: #"{"id":12,"owner":{"id":42},"full_name":"owner/repo","default_branch":"main","private":false,"visibility":"public"}"#),
            .init(path: "/repositories/12", body: #"{"id":12,"owner":{"id":42},"full_name":"owner/repo","default_branch":"main","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/12/branches/main", body: #"{"name":"main","protected":true,"commit":{"sha":"abc"}}"#),
            .init(path: "/repositories/12/actions/workflows/testflight-read.yml/dispatches", body: #"{"workflow_run_id":8}"#),
            .init(path: "/repositories/12", body: #"{"id":12,"owner":{"id":42},"full_name":"owner/repo","default_branch":"main","visibility":"private"}"#),
            .init(path: "/repositories/12/actions/runs/8", body: """
            {"id":8,"run_attempt":1,"status":"in_progress","head_sha":"abc","head_repository":{"id":12},
             "actor":{"id":2,"login":"alice","type":"User"},"triggering_actor":{"id":2,"login":"alice","type":"User"},
             "path":".github/workflows/testflight-read.yml@main","event":"workflow_dispatch"}
            """),
            .init(path: "/repositories/12/actions/runs/8/attempts/1/jobs", body: #"{"jobs":[{"runner_id":27,"status":"in_progress"}]}"#)
        ])
        let client = await transport.client
        await #expect(throws: HostSettingsError.self) {
            try await client.dispatch(grant, owner: 42, requestID: id, accessToken: "test")
        }
        #expect(await transport.requests.map(\.httpMethod) == ["GET"])
        let receipt = try await client.dispatch(grant, owner: 42, requestID: id, accessToken: "test")
        let post = try #require(await transport.requests.last)
        #expect(post.httpMethod == "POST")
        let body = try JSONSerialization.jsonObject(with: #require(post.httpBody)) as? [String: Any]
        #expect(body?["inputs"] as? [String: String] == ["request_id": id.uuidString])
        func check(run: Int = 8, attempt: Int = 1, sha: String = "abc", environment: String = "testflight-read") async throws {
            let claims = try JSONDecoder().decode(ReleaseClaims.self, from: Data("""
            {"iss":"github","aud":"guest","nbf":100,"exp":200,"repository":"owner/repo","repository_id":"12",
             "repository_owner_id":"42","repository_visibility":"private","actor_id":"2","run_id":"\(run)","run_attempt":"\(attempt)",
             "event_name":"workflow_dispatch","ref":"refs/heads/main","runner_environment":"self-hosted","environment":"\(environment)",
             "workflow_ref":"owner/repo/.github/workflows/testflight-read.yml@refs/heads/main","workflow_sha":"\(sha)","sha":"\(sha)"}
            """.utf8))
            try await client.checkSigningRun(claims, repository: repo, owner: 42, runner: 27,
                policy: AutomaticSigning(teamID: "", users: [user]), accessToken: "test", grant: grant, expected: receipt)
        }
        await #expect(throws: HostSettingsError.self) { try await check(run: 9) }
        await #expect(throws: HostSettingsError.self) { try await check(attempt: 2) }
        await #expect(throws: HostSettingsError.self) { try await check(sha: "different") }
        await #expect(throws: HostSettingsError.self) { try await check(environment: "testflight-upload") }
        try await check()
        let cancellation = GitHubTestTransport([
            .init(path: "/repositories/12/actions/runs/8", body: #"{"run_attempt":1,"status":"waiting"}"#),
            .init(path: "/repositories/12/actions/runs/8/cancel", body: "", status: 202),
            .init(path: "/repositories/12/actions/runs/8", body: #"{"run_attempt":2,"status":"in_progress"}"#)
        ])
        let api = await cancellation.client
        try await api.cancelAuthorization(receipt, repository: repo.id, accessToken: "test")
        try await api.cancelAuthorization(receipt, repository: repo.id, accessToken: "test")
        #expect(await cancellation.requests.map(\.httpMethod) == ["GET", "POST", "GET"])
    }

    @Test func signingChecksBothAccountsAndTheCurrentJobAttempt() async throws {
        let repo = GitHubRepository(id: 12, fullName: "owner/repo", isPrivate: false, visibility: "public")
        let actor = SigningUser(id: 2, login: "alice", type: "User")
        let rerun = SigningUser(id: 3, login: "bob", type: "User")
        let claims = try JSONDecoder().decode(ReleaseClaims.self, from: Data("""
        {"iss":"github","aud":"guest","nbf":100,"exp":200,"repository":"owner/repo","repository_id":"12",
         "repository_owner_id":"42","repository_visibility":"public","actor_id":"2","run_id":"8","run_attempt":"2",
         "event_name":"workflow_dispatch","ref":"refs/heads/main","runner_environment":"self-hosted","environment":"release-signing",
         "workflow_ref":"owner/repo/.github/workflows/release.yml@refs/heads/main","workflow_sha":"abc","sha":"abc"}
        """.utf8))
        func check(_ users: [SigningUser], attempt: Int = 2, runner: Int = 27) async throws {
            let transport = GitHubTestTransport([
                .init(path: "/repositories/12", body: """
                {"id":12,"owner":{"id":42},"full_name":"owner/repo","default_branch":"main","visibility":"public"}
                """),
                .init(path: "/repositories/12/actions/runs/8", body: """
                {"id":8,"run_attempt":\(attempt),"status":"in_progress","head_sha":"abc","head_repository":{"id":12},
                 "actor":{"id":2,"login":"renamed","type":"User"},"triggering_actor":{"id":3,"login":"bob","type":"User"},
                 "path":".github/workflows/release.yml","event":"workflow_dispatch"}
                """),
                .init(path: "/repositories/12/actions/runs/8/attempts/2/jobs",
                      body: #"{"jobs":[{"runner_id":27,"status":"in_progress"}]}"#)
            ])
            try await transport.client.checkSigningRun(claims, repository: repo, owner: 42, runner: runner,
                policy: AutomaticSigning(teamID: "TEAM", users: users), accessToken: "test") { run in
                #expect(run.id == 8 && run.attempt == 2 && run.sha == "abc")
                #expect(run.actor.login == "renamed" && run.triggeringActor.login == "bob")
            }
        }
        try await check([actor, rerun])
        await #expect(throws: HostSettingsError.self) { try await check([actor]) }
        await #expect(throws: HostSettingsError.self) { try await check([rerun]) }
        await #expect(throws: HostSettingsError.self) { try await check([actor, rerun], attempt: 3) }
        await #expect(throws: HostSettingsError.self) { try await check([actor, rerun], runner: 28) }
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
        func access(_ token: String, signing: Bool = false, using policy: VMNetworkPolicy = policy) throws -> VMEgress.Access {
            try policy.authorize(token, signing: signing, repositoryID: 12, audience: "guest", keys: keys, now: Date(timeIntervalSince1970: 150))
        }
        #expect(try access(token([:])) == .publish)
        let signing = try token(["environment": "release-signing"])
        #expect(try access(signing, signing: true) == .sign)
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("""
        {"ownerID":42,"release":{"workflow":"release.yml","branch":"main","environment":"release-signing","signingTagPrefix":"v"}}
        """.utf8).write(to: file)
        let tagged = try #require(try VMNetworkPolicy.load(at: file))
        let privatePolicy = try #require(try VMNetworkPolicy.load(at: file, isPrivate: true))
        let delivered = try JSONDecoder().decode(VMNetworkPolicy.self, from: JSONEncoder().encode(privatePolicy))
        let privateToken = try token(["repository_visibility": "private"])
        #expect(try access(privateToken, using: delivered) == .publish)
        #expect(throws: HostSettingsError.self) { try access(privateToken, using: tagged) }
        #expect(throws: HostSettingsError.self) { try access(token([:]), using: delivered) }
        func tagToken(_ ref: String, event: String = "push", environment: String? = "release-signing") throws -> String {
            var fields = ["event_name": event, "ref": ref, "workflow_ref": "owner/repo/.github/workflows/release.yml@\(ref)"]
            fields["environment"] = environment
            return try token(fields)
        }
        let tag = try tagToken("refs/tags/v1.2.3-rc.1")
        #expect(throws: HostSettingsError.self) { try access(tag, signing: true) }
        #expect(try access(tag, signing: true, using: tagged) == .sign)
        #expect(try access(signing, signing: true, using: tagged) == .sign)
        let upload = try tagToken("refs/tags/v1.2.3", environment: nil)
        #expect(throws: HostSettingsError.self) { try access(upload, using: tagged) }
        for invalid in try [tagToken("refs/heads/v1.2.3"), tagToken("refs/tags/other"),
                            tagToken("refs/tags/v1.2.3", event: "workflow_dispatch"),
                            tagToken("refs/tags/v1.2.3", environment: "preview"), upload] {
            #expect(throws: HostSettingsError.self) { try access(invalid, signing: true, using: tagged) }
        }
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
        #expect(policy.nativeServices(for: []).isEmpty)
        let validation = try JSONDecoder().decode(VMNetworkPolicy.self, from: Data("""
        {"ownerID":42,"jobs":{"allow":["api.apple-cloudkit.com","cache.example.org"]}}
        """.utf8))
        #expect(validation.nativeServices(for: []) == [.notaryTickets])
        let mixed = try JSONDecoder().decode(VMNetworkPolicy.self, from: Data("""
        {"ownerID":42,"jobs":{"allow":["api.apple-cloudkit.com"]},
         "release":{"workflow":"release.yml","branch":"main","environment":"release-signing"},
         "signing":{"allow":["ticket.example.org"],"deny":["api.apple-cloudkit.com"]}}
        """.utf8))
        #expect(mixed.nativeServices(for: []).isEmpty)
        #expect(mixed.nativeServices(for: .publish).isEmpty)
        #expect(mixed.nativeServices(for: .sign).map(\.host).contains("ticket.example.org"))
        #expect(!mixed.nativeServices(for: .sign).contains(.notaryTickets))
        let denied = try JSONDecoder().decode(VMNetworkPolicy.self, from: Data("""
        {"ownerID":42,"jobs":{"allow":["api.apple-cloudkit.com"],"deny":["api.apple-cloudkit.com"]}}
        """.utf8))
        #expect(denied.nativeServices(for: []).isEmpty)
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
        let grant = try await client.authorizeJob(in: 1, accessToken: "token")
        #expect(grant.repository == "owner/Renamed")
        #expect(grant.registrationToken == "registration")
    }

    @Test func internalVisibilityDoesNotQualifyAsPrivate() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/App","private":true,"visibility":"internal"}"#),
        ])
        let client = await transport.client
        await #expect(throws: ProvisioningError.self) {
            _ = try await client.admittedRepository(1, scope: .privateRunners, accessToken: "user")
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
