import DistributionKit
import Foundation
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// An installation of the GitHub App that the signed-in person can reach.
///
/// GitHub sends the account and the page with every installation. They are read where present, so that a listing
/// without them still lists the repositories.
struct GitHubInstallation: Decodable, Equatable, Sendable {
    struct Account: Decodable, Equatable, Sendable {
        let id: Int
        var login: String? = nil
    }

    let id: Int
    /// The person or organization that the app is installed for.
    let account: Account?
    /// The installation's page in its account's settings, where the repositories of the installation are chosen.
    let settingsPage: URL?

    enum CodingKeys: String, CodingKey {
        case id
        case account
        case settingsPage = "html_url"
    }
}

/// What the GitHub App's installations let the signed-in person reach.
struct GitHubAppAccess: Equatable, Sendable {
    var installations: [GitHubInstallation] = []
    /// The repositories of every installation, in the order of their names.
    var repositories: [GitHubRepository] = []
    var repositoryOwnerIDs: [Int: Int] = [:]
}

struct GitHubAccount: Codable, Equatable, Sendable {
    let id: Int
    let login: String
}

/// A queued job reported by the Actions REST API. Its numeric ID is not a scale-set request ID.
struct GitHubQueuedJob: Codable, Equatable, Sendable {
    let id: Int64
    let runID: Int64
    let requestedAt: Date
    let queuedAt: Date?
    let labels: [String]
    let name: String

    static func oldestFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        (lhs.requestedAt, lhs.runID, lhs.queuedAt ?? lhs.requestedAt, lhs.id)
            < (rhs.requestedAt, rhs.runID, rhs.queuedAt ?? rhs.requestedAt, rhs.id)
    }
}

struct GitHubRunnerLabel: Codable, Equatable, Sendable {
    let name: String
}

struct GitHubRunner: Decodable, Equatable, Identifiable, Sendable {
    let id: Int
    let name: String
    let status: String
    let busy: Bool
    let labels: [GitHubRunnerLabel]
}

struct GitHubRunnerDownload: Codable, Sendable {
    let filename: String
    let downloadURL: URL
    let sha256Checksum: String
}

enum GitHubError: LocalizedError {
    case invalidResponse
    case response(status: Int, message: String)
    case authorization(code: String, description: String?)
    case deviceAuthorizationExpired
    case notSignedIn
    case authenticationChanged
    case queueAccessDenied(status: Int)
    case queueReadPaused(until: Date)
    case missingRunnerDownload

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            "GitHub returned an invalid response."
        case let .response(status, message):
            "GitHub request failed (HTTP \(status)): \(message)"
        case let .authorization(code, description):
            "GitHub authorization failed: \(description ?? code)"
        case .deviceAuthorizationExpired:
            "The GitHub sign-in code expired. Sign in again."
        case .notSignedIn:
            "Sign in to GitHub to manage repository runners."
        case .authenticationChanged:
            "The GitHub account changed during this operation. Try again."
        case .queueAccessDenied:
            "GitHub denied access to workflow jobs. Check that the GitHub App installation has Actions: read."
        case .queueReadPaused(let until):
            "GitHub queue discovery paused until \(until.ISO8601Format()) to preserve API capacity for runner authorization."
        case .missingRunnerDownload:
            "The official runner release has no macOS ARM64 archive with a SHA-256 checksum."
        }
    }
}

protocol GitHubWorkflowJob: ActionProgress {
    var name: String { get }
    var runnerName: String? { get }
}

extension ActionJob: GitHubWorkflowJob {}

struct GitHubClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let transport: Transport

    /// One account's background pages. Authorization uses the normal transport directly.
    actor QueueQuota {
        struct Pause: Error { let until: Date }

        private(set) var resumeAfter = Date.distantPast
        private var tail: Task<Void, Never>?
        private var accountDelay: TimeInterval = 0
        private var secondaryDelays: [Int: TimeInterval] = [:]
        private let now: @Sendable () -> Date

        init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

        func check() throws {
            guard now() >= resumeAfter else { throw Pause(until: resumeAfter) }
        }

        // Both kinds of reads can hit a secondary limit. Only a complete queue scan confirms recovery.
        func finishedQueueRead(in repository: Int) {
            if now() >= resumeAfter {
                accountDelay = 0
                secondaryDelays[repository] = nil
            }
        }

        func read(_ request: URLRequest, repository: Int, timeline: GitHubJobTimeline?,
                  transport: @escaping Transport) async throws -> (Data, HTTPURLResponse) {
            try Task.checkCancellation()
            let previous = tail
            let page = Task {
                await previous?.value
                try Task.checkCancellation()
                try check()
                var entry = timeline.map { _ in GitHubJobTimeline.Entry(event: .queueRead, workload: "all", repositoryID: repository) }
                entry?.queueReadResult = .failed
                defer { if let entry { timeline?.record(entry) } }
                let (data, rawResponse) = try await transport(request)
                guard let response = rawResponse as? HTTPURLResponse else { throw GitHubError.invalidResponse }
                entry?.httpStatus = response.statusCode
                if response.statusCode == 304 { entry?.queueReadResult = .unchanged }
                else if (200..<300).contains(response.statusCode) { entry?.queueReadResult = .fetched }
                try observe(response, data: data, repository: repository)
                return (data, response)
            }
            tail = Task { _ = await page.result }
            return try await withTaskCancellationHandler { try await page.value } onCancel: { page.cancel() }
        }

        private func observe(_ response: HTTPURLResponse, data: Data, repository: Int) throws {
            let remaining = response.value(forHTTPHeaderField: "X-RateLimit-Remaining").flatMap(Int.init)
            let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init)
            let limit = response.value(forHTTPHeaderField: "X-RateLimit-Limit").flatMap(Int.init)
            if let remaining, let reset, remaining == 0 || limit.map({ remaining <= $0 / 10 }) == true {
                resumeAfter = max(resumeAfter, Date(timeIntervalSince1970: reset))
            }
            guard response.statusCode == 403 || response.statusCode == 429 else { return }
            let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            let message = (try? JSONDecoder().decode(Failure.self, from: data))?.message.lowercased() ?? ""
            guard remaining == 0 || retry != nil || response.statusCode == 429 || message.contains("secondary rate limit") else { return }
            if remaining == 0, resumeAfter > now() {
                if let retry { resumeAfter = max(resumeAfter, now().addingTimeInterval(retry)) }
            } else {
                let delay = max(retry ?? 60, accountDelay, secondaryDelays[repository, default: 0])
                resumeAfter = max(resumeAfter, now().addingTimeInterval(delay))
                accountDelay = min(3600, max(1, delay) * 2)
                secondaryDelays[repository] = accountDelay
            }
            throw Pause(until: resumeAfter)
        }
    }

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        transport = { try await session.data(for: $0) }
    }

    init(transport: @escaping Transport) {
        self.transport = transport
    }

    // Keep workflow metadata out of saved selections and repository environment comparisons.
    struct ListedRepository: Decodable {
        let repository: GitHubRepository
        let ownerID: Int?

        init(from decoder: any Decoder) throws {
            struct Details: Decodable { let owner: GitHubInstallation.Account? }
            repository = try GitHubRepository(from: decoder)
            ownerID = try Details(from: decoder).owner?.id
        }
    }

    func listInstallations(accessToken: String) async throws -> GitHubAppAccess {
        struct Installations: Decodable { let installations: [GitHubInstallation] }
        struct Repositories: Decodable { let repositories: [ListedRepository] }
        let installations: [GitHubInstallation] = try await pages(path: "user/installations", accessToken: accessToken) {
            try JSONDecoder().decode(Installations.self, from: $0).installations
        }
        var repositories: [Int: ListedRepository] = [:]
        for installation in installations {
            let installed: [ListedRepository] = try await pages(
                path: "user/installations/\(installation.id)/repositories", accessToken: accessToken
            ) { try JSONDecoder().decode(Repositories.self, from: $0).repositories }
            for entry in installed { repositories[entry.repository.id] = entry }
        }
        return GitHubAppAccess(
            installations: installations,
            repositories: repositories.values.map(\.repository).sorted {
                $0.fullName.localizedStandardCompare($1.fullName) == .orderedAscending
            },
            repositoryOwnerIDs: repositories.compactMapValues(\.ownerID)
        )
    }

    func listRunners(repository: GitHubRepository, accessToken: String) async throws -> [GitHubRunner] {
        struct Runners: Decodable { let runners: [GitHubRunner] }
        // The installer registers outside this session. Reusing the pre-install listing delays listeners until the next sync.
        return try await pages(path: "repos/\(repository.fullName)/actions/runners", accessToken: accessToken,
                               cachePolicy: .reloadIgnoringLocalCacheData) {
            try JSONDecoder().decode(Runners.self, from: $0).runners
        }
    }

    struct JobTiming: Sendable {
        let workflow: String
        let name: String
        let runner: String
        let startedAt: Date
        let completedAt: Date
        let ambiguous: Bool

        static func workflowPath(_ path: String) -> String {
            // A run path can include the ref, for example .github/workflows/build.yml@main.
            path.replacing(/(\.ya?ml)@.*/) { $0.1 }
        }

        static func successes(in jobs: [some GitHubWorkflowJob], workflow: String?) -> [Self] {
            guard let workflow else { return [] }
            let path = workflowPath(workflow)
            // Count every page and status. A later read can reveal a sibling of an already measured job.
            let groups = Dictionary(grouping: jobs, by: \.name)
            return jobs.compactMap { job in
                guard job.status == "completed", job.conclusion == "success",
                      let runner = job.runnerName, let start = job.startedAt, let end = job.completedAt else { return nil }
                return Self(workflow: path, name: job.name, runner: runner, startedAt: start, completedAt: end,
                            ambiguous: groups[job.name]?.count != 1)
            }
        }
    }

    struct QueueSnapshot: Sendable {
        var jobs: [GitHubQueuedJob] = []
        var workflows: [Int64: String] = [:]
        var timings: [JobTiming] = []
        fileprivate var runPages: [URL: Page<[QueueRun]>] = [:]
        fileprivate var jobPages: [URL: Page<[QueueJob]>] = [:]
    }

    fileprivate struct QueueRun: Decodable, Sendable {
        let id: Int64
        let created_at: Date
        let run_started_at: Date?
        let run_attempt: Int
        let path: String?

        private enum CodingKeys: String, CodingKey { case id, created_at, run_started_at, run_attempt, path }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(Int64.self, forKey: .id)
            created_at = try values.decode(Date.self, forKey: .created_at)
            run_started_at = try values.decodeIfPresent(Date.self, forKey: .run_started_at)
            run_attempt = try values.decode(Int.self, forKey: .run_attempt)
            path = try? values.decode(String.self, forKey: .path)
        }
    }

    fileprivate struct QueueJob: Decodable, GitHubWorkflowJob {
        let id: Int64
        let createdAt: Date?
        let status: String
        let name: String
        let labels: [String]?
        let conclusion: String?
        let runnerName: String?
        let startedAt: Date?
        let completedAt: Date?

        private enum CodingKeys: String, CodingKey {
            case id, createdAt, status, name, labels, conclusion, runnerName, startedAt, completedAt
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(Int64.self, forKey: .id)
            createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt)
            status = try values.decode(String.self, forKey: .status)
            name = try values.decode(String.self, forKey: .name)
            labels = try values.decodeIfPresent([String].self, forKey: .labels)
            // An unusable measurement must not hide queued jobs.
            conclusion = try? values.decode(String.self, forKey: .conclusion)
            runnerName = try? values.decode(String.self, forKey: .runnerName)
            startedAt = try? values.decode(Date.self, forKey: .startedAt)
            completedAt = try? values.decode(Date.self, forKey: .completedAt)
        }
    }

    private func attemptJobs(_ run: Int64, number: Int, source: ReadSource, accessToken: String,
                             previous: QueueSnapshot?, saving pages: inout [URL: Page<[QueueJob]>]) async throws -> [QueueJob] {
        struct Jobs: Decodable { let jobs: [QueueJob] }
        let decoder = Self.actionsDecoder()
        let path = "repositories/\(source.repository)/actions/runs/\(run)/attempts/\(number)/jobs"
        return try await self.pages(path: path, accessToken: accessToken, source: source,
                                    previous: previous?.jobPages ?? [:], saving: &pages) {
            try decoder.decode(Jobs.self, from: $0).jobs
        }
    }

    func queuedJobs(repositoryID: Int, accessToken: String, quota: QueueQuota,
                    previous: QueueSnapshot = .init(), timeline: GitHubJobTimeline? = nil) async throws -> QueueSnapshot {
        let source = ReadSource(quota: quota, repository: repositoryID, timeline: timeline)
        do {
            let snapshot = try await readQueue(source, accessToken: accessToken, previous: previous)
            await quota.finishedQueueRead(in: repositoryID)
            return snapshot
        } catch let pause as QueueQuota.Pause {
            throw GitHubError.queueReadPaused(until: pause.until)
        }
    }

    private func readQueue(_ source: ReadSource, accessToken: String, previous: QueueSnapshot) async throws -> QueueSnapshot {
        struct Runs: Decodable { let workflow_runs: [QueueRun] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let path = "repositories/\(source.repository)/actions/runs"
        var snapshot = QueueSnapshot()
        var runs: [Int64: QueueRun] = [:]
        // An active run can already have completed siblings, or jobs waiting on an environment or concurrency group.
        for status in ["queued", "in_progress", "pending", "waiting", "requested"] {
            do {
                let active = try await pages(path: path, accessToken: accessToken, query: [
                    URLQueryItem(name: "status", value: status), URLQueryItem(name: "exclude_pull_requests", value: "true")
                ], source: source, previous: previous.runPages, saving: &snapshot.runPages) { try decoder.decode(Runs.self, from: $0).workflow_runs }
                for run in active { runs[run.id] = run }
            } catch GitHubError.response(let code, _) where code == 403 || code == 404 {
                throw GitHubError.queueAccessDenied(status: code)
            }
        }
        snapshot.workflows = runs.compactMapValues(\.path)
        for run in runs.values {
            let jobs: [QueueJob]
            do {
                jobs = try await attemptJobs(run.id, number: run.run_attempt, source: source, accessToken: accessToken,
                                             previous: previous, saving: &snapshot.jobPages)
            } catch GitHubError.response(status: 403, message: _) {
                throw GitHubError.queueAccessDenied(status: 403)
            } catch GitHubError.response(status: 404, message: _) {
                // A run can disappear between listing it and reading its jobs.
                continue
            }
            snapshot.timings += JobTiming.successes(in: jobs, workflow: run.path)
            let requested = run.run_attempt == 1 ? run.created_at : run.run_started_at
            for job in jobs {
                guard job.status == "queued", let labels = job.labels, !labels.isEmpty else { continue }
                snapshot.jobs.append(.init(id: job.id, runID: run.id, requestedAt: requested ?? job.createdAt ?? run.created_at,
                                           queuedAt: job.createdAt, labels: labels, name: job.name))
            }
        }
        snapshot.jobs.sort(by: GitHubQueuedJob.oldestFirst)
        return snapshot
    }

    struct CompletedRun: Decodable, Sendable {
        let id: Int64
        let runAttempt: Int
        let updatedAt: Date
        let path: String
    }

    private static func runListURL(in repository: Int) -> URL {
        URL(string: "https://api.github.com/")!.appending(path: "repositories/\(repository)/actions/runs")
            .appending(queryItems: [.init(name: "per_page", value: "30")])
    }

    func completedRuns(in repository: Int, accessToken: String, quota: QueueQuota,
                       previous: Page<[CompletedRun]>?) async throws -> Page<[CompletedRun]> {
        struct Runs: Decodable { let workflowRuns: [CompletedRun] }
        let decoder = Self.actionsDecoder()
        let source = ReadSource(quota: quota, repository: repository, timeline: nil)
        let url = Self.runListURL(in: repository).appending(queryItems: [
            .init(name: "status", value: "completed"), .init(name: "exclude_pull_requests", value: "true")
        ])
        // Read only the first page per admission, even if that misses measurements for older reruns or long-running workflows.
        return try await page(url, accessToken: accessToken, source: source, previous: previous) {
            try decoder.decode(Runs.self, from: $0).workflowRuns
        }
    }

    func completedJobs(in repository: Int, run: CompletedRun, number: Int, accessToken: String,
                       quota: QueueQuota, queue: QueueSnapshot?) async throws -> [JobTiming] {
        let source = ReadSource(quota: quota, repository: repository, timeline: nil)
        // Revalidate any pages the queue already has. A completed attempt won't need another read.
        var unused: [URL: Page<[QueueJob]>] = [:]
        let jobs = try await attemptJobs(run.id, number: number, source: source, accessToken: accessToken,
                                         previous: queue, saving: &unused)
        return JobTiming.successes(in: jobs, workflow: run.path)
    }

    func removeJobScaleSet(_ name: String, in repository: GitHubRepository, accessToken: String) async throws {
        let token = try await registrationToken(path: "repositories/\(repository.id)", accessToken: accessToken)
        try await GitHubRunnerScaleSet.remove(name: name, repository: repository.fullName, registrationToken: token, transport: transport)
    }

    func removeRunner(_ id: Int, from repository: GitHubRepository, accessToken: String) async throws {
        var request = apiRequest(
            url: URL(string: "https://api.github.com/")!.appending(path: "repos/\(repository.fullName)/actions/runners/\(id)"),
            accessToken: accessToken
        )
        request.httpMethod = "DELETE"
        _ = try await self.request(request)
    }

    /// Replaces a runner's custom labels. GitHub keeps the labels that it sets itself, such as `self-hosted`.
    func setCustomLabels(
        _ labels: [String], ofRunner id: Int, in repository: GitHubRepository, accessToken: String
    ) async throws {
        var request = apiRequest(
            url: URL(string: "https://api.github.com/")!.appending(path: "repos/\(repository.fullName)/actions/runners/\(id)/labels"),
            accessToken: accessToken
        )
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["labels": labels])
        _ = try await self.request(request)
    }

    func repository(fullName: String, accessToken: String) async throws -> GitHubRepository {
        try await api(path: "repos/\(fullName)", accessToken: accessToken)
    }

    /// Admission uses the selected repository ID for visibility, fork policy, and the registration token.
    /// Names can be reused after a transfer or rename.
    func admittedRepository(_ repositoryID: Int, publicVM: Bool, accessToken: String) async throws -> ListedRepository {
        let path = "repositories/\(repositoryID)"
        let entry: ListedRepository = try await api(path: path, accessToken: accessToken, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        guard entry.repository.id == repositoryID else { throw ProvisioningError("The selected GitHub repository changed.") }
        try await RunnerAdmission.authorize(entry.repository, publicVM: publicVM) { policy in
            try await forkPolicy(path: path, policy: policy, accessToken: accessToken)
        }
        return entry
    }

    func authorizeJob(in repositoryID: Int, issueToken: Bool, publicVM: Bool = false, accessToken: String) async throws -> GitHubRunnerScaleSet.Grant? {
        let entry = try await admittedRepository(repositoryID, publicVM: publicVM, accessToken: accessToken)
        guard issueToken else { return nil }
        let token = try await registrationToken(path: "repositories/\(repositoryID)", accessToken: accessToken)
        return .init(repository: entry.repository.fullName, registrationToken: token, ownerID: entry.ownerID)
    }

    /// Reads the repository settings GitHub uses before it assigns a fork workflow to a runner.
    func requireForkApproval(for repository: GitHubRepository, accessToken: String) async throws {
        try await requireNativeRunner(for: repository, path: "repos/\(repository.fullName)", accessToken: accessToken)
    }

    private func requireNativeRunner(for repository: GitHubRepository, path: String, accessToken: String) async throws {
        try await RunnerAdmission.requireNativeRunner(for: repository) { policy in
            try await forkPolicy(path: path, policy: policy, accessToken: accessToken)
        }
    }

    private func forkPolicy(path: String, policy: String, accessToken: String) async throws -> Data {
        var request = apiRequest(url: URL(string: "https://api.github.com/")!.appending(path: path + "/actions/permissions/" + policy), accessToken: accessToken)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return try await self.request(request).0
    }

    func registrationToken(repository: GitHubRepository, accessToken: String) async throws -> String {
        guard let grant = try await authorizeJob(in: repository.id, issueToken: true, accessToken: accessToken),
              grant.repository.caseInsensitiveCompare(repository.fullName) == .orderedSame else {
            throw ProvisioningError("The repository changed during setup. Refresh the repository list and retry.")
        }
        return grant.registrationToken
    }

    private func registrationToken(path: String, accessToken: String) async throws -> String {
        struct Token: Decodable { let token: String }
        let result: Token = try await api(
            path: path + "/actions/runners/registration-token", method: "POST", accessToken: accessToken
        )
        return result.token
    }

    func runnerDownload(accessToken: String) async throws -> GitHubRunnerDownload {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: URL
            let digest: String?
            enum CodingKeys: String, CodingKey {
                case name, digest
                case browserDownloadURL = "browser_download_url"
            }
        }
        struct Release: Decodable { let assets: [Asset] }
        // This public download must not require Contents permission on an unrelated repository.
        let release: Release = try await api(path: "repos/actions/runner/releases/latest", accessToken: nil)
        guard let asset = release.assets.first(where: {
            $0.name.hasPrefix("actions-runner-osx-arm64-") && $0.name.hasSuffix(".tar.gz")
        }), let digest = asset.digest, digest.hasPrefix("sha256:") else {
            throw GitHubError.missingRunnerDownload
        }
        let checksum = String(digest.dropFirst("sha256:".count))
        guard checksum.count == 64, checksum.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw GitHubError.missingRunnerDownload
        }
        return GitHubRunnerDownload(filename: asset.name, downloadURL: asset.browserDownloadURL, sha256Checksum: checksum)
    }

    func currentAccount(accessToken: String) async throws -> GitHubAccount {
        try await api(path: "user", accessToken: accessToken)
    }

    func beginDeviceAuthorization(clientID: String) async throws -> GitHubDeviceAuthorization {
        struct Response: Decodable {
            let deviceCode: String?
            let userCode: String?
            let verificationURI: URL?
            let expiresIn: TimeInterval?
            let interval: TimeInterval?
            let error: String?
            let errorDescription: String?
            enum CodingKeys: String, CodingKey {
                case deviceCode = "device_code", userCode = "user_code", verificationURI = "verification_uri"
                case expiresIn = "expires_in", interval, error, errorDescription = "error_description"
            }
        }
        let response: Response = try await oauth(
            path: "login/device/code", values: ["client_id": clientID, "scope": "offline_access"]
        )
        if let error = response.error { throw GitHubError.authorization(code: error, description: response.errorDescription) }
        guard let deviceCode = response.deviceCode, let userCode = response.userCode,
              let verificationURI = response.verificationURI, let expiresIn = response.expiresIn,
              let interval = response.interval else { throw GitHubError.invalidResponse }
        return GitHubDeviceAuthorization(
            deviceCode: deviceCode, userCode: userCode, verificationURI: verificationURI,
            expiresAt: Date().addingTimeInterval(expiresIn), interval: interval
        )
    }

    func pollDeviceAuthorization(clientID: String, deviceCode: String) async throws -> GitHubTokenResponse {
        try await oauth(path: "login/oauth/access_token", values: [
            "client_id": clientID, "device_code": deviceCode,
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
        ])
    }

    /// Device-flow tokens refresh without a client secret, so the manager never stores one.
    func refreshToken(clientID: String, refreshToken: String) async throws -> GitHubTokenResponse {
        try await oauth(path: "login/oauth/access_token", values: [
            "client_id": clientID, "refresh_token": refreshToken, "grant_type": "refresh_token",
        ])
    }

    struct Page<Contents: Sendable>: Sendable {
        let contents: Contents
        let next: Bool
        let etag: String?
    }

    private struct ReadSource {
        let quota: QueueQuota
        let repository: Int
        let timeline: GitHubJobTimeline?
    }

    private func pages<Element: Sendable>(
        path: String, accessToken: String, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        decode: (Data) throws -> [Element]
    ) async throws -> [Element] {
        var unused: [URL: Page<[Element]>] = [:]
        return try await pages(path: path, accessToken: accessToken, source: nil, cachePolicy: cachePolicy,
                               previous: [:], saving: &unused, decode: decode)
    }

    private func pages<Element: Sendable>(
        path: String, accessToken: String, query: [URLQueryItem] = [], source: ReadSource?,
        cachePolicy: URLRequest.CachePolicy = .reloadIgnoringLocalCacheData,
        previous: [URL: Page<[Element]>], saving: inout [URL: Page<[Element]>], decode: (Data) throws -> [Element]
    ) async throws -> [Element] {
        var all: [Element] = []
        var page = 1
        while true {
            var components = URLComponents(url: URL(string: "https://api.github.com/")!.appending(path: path), resolvingAgainstBaseURL: false)!
            components.queryItems = query + [URLQueryItem(name: "per_page", value: "100"), URLQueryItem(name: "page", value: String(page))]
            let url = components.url!
            let result = try await self.page(url, accessToken: accessToken, source: source, cachePolicy: cachePolicy,
                                             previous: previous[url], decode: decode)
            if source != nil, result.etag != nil { saving[url] = result }
            all.append(contentsOf: result.contents)
            guard result.next else { return all }
            page += 1
        }
    }

    private func page<Contents: Sendable>(
        _ url: URL, accessToken: String, source: ReadSource?, cachePolicy: URLRequest.CachePolicy = .reloadIgnoringLocalCacheData,
        previous: Page<Contents>?, decode: (Data) throws -> Contents
    ) async throws -> Page<Contents> {
        var request = apiRequest(url: url, accessToken: accessToken)
        request.cachePolicy = cachePolicy
        let (data, response): (Data, HTTPURLResponse)
        if let source {
            request.setValue(previous?.etag, forHTTPHeaderField: "If-None-Match")
            (data, response) = try await source.quota.read(request, repository: source.repository,
                                                         timeline: source.timeline, transport: transport)
        } else {
            (data, response) = try await self.request(request)
        }
        let next = response.value(forHTTPHeaderField: "Link").map { $0.contains("rel=\"next\"") }
        let etag = response.value(forHTTPHeaderField: "ETag")
        if response.statusCode == 304, let previous {
            // A 304 can update the pagination metadata or omit it entirely.
            return Page(contents: previous.contents, next: next ?? previous.next, etag: etag ?? previous.etag)
        }
        try checkStatus(response, data: data)
        return Page(contents: try decode(data), next: next ?? false, etag: etag)
    }

    private func api<Result: Decodable>(
        path: String, method: String = "GET", accessToken: String?, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy
    ) async throws -> Result {
        var request = apiRequest(url: URL(string: "https://api.github.com/")!.appending(path: path), accessToken: accessToken)
        request.httpMethod = method
        request.cachePolicy = cachePolicy
        return try JSONDecoder().decode(Result.self, from: await self.request(request).0)
    }

    enum CompilerAccess { case denied, read, contribute }

    /// Never infer write access from a workflow's environment or a scale set's predicted workload.
    func compilerAccess(_ job: CompilerJobID, in scope: CompilerScope, token: String, quota: QueueQuota, completed: Bool) async throws -> CompilerAccess {
        struct Repository: Decodable {
            struct Owner: Decodable { let id: Int }
            let id: Int
            let visibility: String
            let owner: Owner
            let default_branch: String
        }
        struct Run: Decodable {
            struct Source: Decodable { let id: Int }
            let id: Int64
            let head_branch: String?
            let head_sha: String
            let head_repository: Source?
            let event: String
        }
        struct Branch: Decodable {
            struct Commit: Decodable { let sha: String }
            let name: String
            let protected: Bool
            let commit: Commit
        }
        struct Comparison: Decodable { let status: String }
        struct Reference: Decodable { let ref: String }
        struct Job: Decodable {
            let runner_id: Int?
            let runner_name: String?
            let conclusion: String?
            let status: String
        }
        struct Jobs: Decodable { let jobs: [Job] }
        let base = "repositories/\(scope.repository)"
        let runPath = "\(base)/actions/runs/\(job.run)"
        let fresh = URLRequest.CachePolicy.reloadIgnoringLocalAndRemoteCacheData
        let source = ReadSource(quota: quota, repository: scope.repository, timeline: nil)
        func load<T: Decodable & Sendable>(_ path: String) async throws -> T {
            let url = URL(string: "https://api.github.com/")!.appending(path: path)
            return try await page(url, accessToken: token, source: source, cachePolicy: fresh, previous: nil) {
                try JSONDecoder().decode(T.self, from: $0)
            }.contents
        }
        let run: Run = try await load(runPath)
        guard run.id == job.run, ["push", "pull_request"].contains(run.event) else { return .denied }
        let repo: Repository = try await load(base)
        guard repo.id == scope.repository, repo.owner.id == scope.owner,
              repo.visibility == (scope.isPublic ? "public" : "private") else { return .denied }
        guard run.event == "push", run.head_repository?.id == scope.repository,
              run.head_branch == repo.default_branch else { return .read }
        do {
            let branch: Branch = try await load("\(base)/branches/\(repo.default_branch)")
            guard branch.name == repo.default_branch, !scope.isPublic || branch.protected else { return .read }
            // GitHub reports only a short name for a push. If a tag has the same name as
            // the branch, the manager cannot independently disambiguate the run.
            let tags: [Reference] = try await load("\(base)/git/matching-refs/tags/\(repo.default_branch)")
            guard !tags.contains(where: { $0.ref == "refs/tags/\(repo.default_branch)" }) else { return .read }
            if run.head_sha != branch.commit.sha {
                let comparison: Comparison = try await load("\(base)/compare/\(run.head_sha)...\(branch.commit.sha)")
                guard comparison.status == "ahead" else { return .read }
            }
        } catch {
            // Only writes depend on the branch endpoint. The repository was verified above.
            if case GitHubError.response(401, _) = error { throw error }
            guard !completed, !Task.isCancelled else { throw error }
            return .read
        }
        if !completed { return .contribute }
        // A rerun may have started since this one-job listener exited. Its runner ID is unique across attempts.
        var unused: [URL: Page<[Job]>] = [:]
        let jobs: [Job] = try await pages(path: "\(runPath)/jobs", accessToken: token,
                                         query: [.init(name: "filter", value: "all")], source: source, cachePolicy: fresh,
                                         previous: [:], saving: &unused) {
            try JSONDecoder().decode(Jobs.self, from: $0).jobs
        }
        return jobs.contains {
            $0.runner_id == job.runner && $0.runner_name == job.name && $0.status == "completed" && $0.conclusion == "success"
        } ? .contribute : .read
    }

    func verifyPrivateRepository(id: Int, name: String, accessToken: String) async throws {
        let path = "repositories/\(id)"
        let current: GitHubRepository = try await api(path: path, accessToken: accessToken, cachePolicy: .reloadIgnoringLocalCacheData)
        guard current.allowsNativeRunner, current.id == id, current.fullName == name else {
            throw HostSettingsError("The selected repository is no longer private or its identity changed.")
        }
    }

    func releaseCommit(_ env: SigningEnvironment, accessToken: String) async throws -> String {
        struct Branch: Decodable {
            struct Commit: Decodable { let sha: String }
            let name: String
            let commit: Commit
        }
        try await verifyPrivateRepository(id: env.id, name: env.repository, accessToken: accessToken)
        let path = "repositories/\(env.id)"
        let branch: Branch = try await api(path: path + "/branches/" + env.branch, accessToken: accessToken,
                                           cachePolicy: .reloadIgnoringLocalCacheData)
        guard branch.name == env.branch, branch.commit.sha.count == 40, branch.commit.sha.allSatisfy(\.isHexDigit) else {
            throw HostSettingsError("GitHub returned a different release branch or commit.")
        }
        return branch.commit.sha
    }

    struct AttemptState: Decodable, Sendable {
        let runAttempt: Int?
        let status: String?
        let conclusion: String?
        let path: String?
        let headSha: String?
    }

    struct WorkflowFile: Hashable, Sendable {
        let path: String
        let sha: String

        init?(attempt: AttemptState) {
            guard let path = attempt.path, path.hasPrefix(".github/workflows/"),
                  path.hasSuffix(".yml") || path.hasSuffix(".yaml"),
                  path.dropFirst(".github/workflows/".count).unicodeScalars.allSatisfy({
                      !"/@\\?#%".unicodeScalars.contains($0) && !CharacterSet.controlCharacters.contains($0)
                  }),
                  let sha = attempt.headSha, sha.count == 40, sha.allSatisfy(\.isHexDigit) else { return nil }
            self.path = path
            self.sha = sha
        }
    }

    enum WorkflowFailure: String, Error {
        case accessDenied = "The GitHub App needs read access to repository contents."
        case missing = "GitHub couldn’t find the workflow file at this commit."
        case tooLarge = "The workflow file is too large to read."
        case decoding = "The workflow file couldn’t be decoded."
        case unsupported = "The workflow file uses an unsupported or invalid job definition."
        case paused = "GitHub’s rate limit paused the workflow file request."
        case unavailable = "The manager couldn’t read the workflow file from GitHub."
    }

    func workflowJobs(in repository: Int, file: WorkflowFile, accessToken: String,
                      quota: QueueQuota) async throws -> [WorkflowJobDefinition] {
        struct Contents: Decodable {
            let type: String
            let encoding: String?
            let content: String?
            let size: Int?
        }
        let url = URL(string: "https://api.github.com/")!.appending(path: "repositories/\(repository)/contents/\(file.path)")
            .appending(queryItems: [.init(name: "ref", value: file.sha)])
        let source = ReadSource(quota: quota, repository: repository, timeline: nil)
        do {
            let page = try await page(url, accessToken: accessToken, source: source, previous: nil) {
                try JSONDecoder().decode(Contents.self, from: $0)
            }
            let contents = page.contents
            guard contents.type == "file" else { throw WorkflowFailure.missing }
            guard contents.encoding != "none", (contents.size ?? 0) <= 1024 * 1024 else { throw WorkflowFailure.tooLarge }
            guard contents.encoding == "base64", let content = contents.content,
                  let bytes = Data(base64Encoded: content.filter { !$0.isNewline }), !bytes.isEmpty,
                  let workflow = String(data: bytes, encoding: .utf8) else { throw WorkflowFailure.decoding }
            return try WorkflowJobDefinitions.read(workflow)
        } catch GitHubError.response(403, _) {
            throw WorkflowFailure.accessDenied
        } catch GitHubError.response(404, _) {
            throw WorkflowFailure.missing
        } catch is DecodingError {
            throw WorkflowFailure.decoding
        } catch is WorkflowJobDefinitions.Unsupported {
            throw WorkflowFailure.unsupported
        }
    }

    enum ActionSnapshot: Sendable {
        case runs(Page<[ActionRun]>)
        case jobs([ActionJob], attempt: Page<AttemptState>, pages: [URL: Page<[ActionJob]>])
    }

    private static func actionsDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
            return try Date(value, strategy: .iso8601)
        }
        return decoder
    }

    func run(_ attempt: ActionAttempt, in repository: Int, accessToken: String, quota: QueueQuota,
             previous: Page<AttemptState>?) async throws -> Page<AttemptState> {
        let path = "repositories/\(repository)/actions/runs/\(attempt.run)" + (attempt.number.map { "/attempts/\($0)" } ?? "")
        let source = ReadSource(quota: quota, repository: repository, timeline: nil)
        return try await page(URL(string: "https://api.github.com/")!.appending(path: path),
                              accessToken: accessToken, source: source, previous: previous) {
            try Self.actionsDecoder().decode(AttemptState.self, from: $0)
        }
    }

    func actions(in repository: Int, attempt: ActionAttempt?, accessToken: String, quota: QueueQuota,
                 previous: ActionSnapshot?, previousRun: Page<AttemptState>? = nil) async throws -> ActionSnapshot {
        let source = ReadSource(quota: quota, repository: repository, timeline: nil)
        let decoder = Self.actionsDecoder()
        if let attempt {
            struct Listing: Decodable { let jobs: [ActionJob] }
            let path = "repositories/\(repository)/actions/runs"
            var lastState = previousRun
            var lastPages: [URL: Page<[ActionJob]>] = [:]
            if case .jobs(_, let state, let pages) = previous {
                lastState = state
                lastPages = pages
            }
            // Read the attempt first. All visible jobs can finish before GitHub creates their dependents.
            let state = try await run(attempt, in: repository, accessToken: accessToken, quota: quota, previous: lastState)
            // Pin a request for the latest attempt to the one we just read, even if a rerun starts mid-read.
            let number = attempt.number ?? state.contents.runAttempt
            let jobsPath = path + "/\(attempt.run)" + (number.map { "/attempts/\($0)" } ?? "") + "/jobs"
            var jobPages: [URL: Page<[ActionJob]>] = [:]
            let jobs = try await pages(path: jobsPath, accessToken: accessToken, source: source,
                                       previous: lastPages, saving: &jobPages) { try decoder.decode(Listing.self, from: $0).jobs }
            return .jobs(jobs, attempt: state, pages: jobPages)
        } else {
            struct Listing: Decodable { let workflowRuns: [ActionRun] }
            var lastPage: Page<[ActionRun]>?
            if case .runs(let runs) = previous { lastPage = runs }
            let url = Self.runListURL(in: repository)
            return .runs(try await page(url, accessToken: accessToken, source: source, previous: lastPage) {
                try decoder.decode(Listing.self, from: $0).workflowRuns
            })
        }
    }

    private func apiRequest(url: URL, accessToken: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let accessToken { request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization") }
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("XcodeHomeRunner", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func oauth<Result: Decodable>(path: String, values: [String: String]) async throws -> Result {
        var request = URLRequest(url: URL(string: "https://github.com/")!.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("XcodeHomeRunner", forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var components = URLComponents()
        components.queryItems = values.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        return try JSONDecoder().decode(Result.self, from: await self.request(request).0)
    }

    private struct Failure: Decodable { let message: String }

    private func request(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await transport(request)
        guard let response = response as? HTTPURLResponse else { throw GitHubError.invalidResponse }
        try checkStatus(response, data: data)
        return (data, response)
    }

    private func checkStatus(_ response: HTTPURLResponse, data: Data) throws {
        guard (200..<300).contains(response.statusCode) else {
            let message = (try? JSONDecoder().decode(Failure.self, from: data).message) ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            throw GitHubError.response(status: response.statusCode, message: message)
        }
    }
}

extension GitHubClient.AttemptState {
    private enum CodingKeys: String, CodingKey { case runAttempt, status, conclusion, path, headSha }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        runAttempt = try values.decodeIfPresent(Int.self, forKey: .runAttempt)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        conclusion = try values.decodeIfPresent(String.self, forKey: .conclusion)
        // Invalid workflow metadata must not prevent reading the attempt's jobs.
        path = try? values.decode(String.self, forKey: .path)
        headSha = try? values.decode(String.self, forKey: .headSha)
    }
}

struct GitHubTokenResponse: Decodable, Sendable {
    let accessToken: String?
    let refreshToken: String?
    let expiresIn: TimeInterval?
    let refreshTokenExpiresIn: TimeInterval?
    let error: String?
    let errorDescription: String?
    let interval: TimeInterval?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token", expiresIn = "expires_in"
        case refreshTokenExpiresIn = "refresh_token_expires_in", error, errorDescription = "error_description", interval
    }

    func validatedAccessToken() throws -> String {
        if let error { throw GitHubError.authorization(code: error, description: errorDescription) }
        guard let accessToken else { throw GitHubError.invalidResponse }
        return accessToken
    }
}
