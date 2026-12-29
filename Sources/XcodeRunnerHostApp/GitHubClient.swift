import DistributionKit
import Foundation
import ParameterStoreKit
import Subprocess
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerVM

extension KeyGrant {
    func matchesJob(_ claims: ReleaseClaims) -> Bool {
        let workflowRef = "\(repository.fullName)/.github/workflows/\(workflow)@\(claims.ref)"
        return user.map { String($0.id) } == claims.actor_id
            && claims.environment?.utf8.elementsEqual(environment.utf8) == true
            && claims.ref.utf8.elementsEqual("refs/heads/\(branch)".utf8)
            && claims.workflow_ref.utf8.elementsEqual(workflowRef.utf8)
    }
}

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
        case .missingRunnerDownload:
            "The official runner release has no macOS ARM64 archive with a SHA-256 checksum."
        }
    }
}

struct GitHubClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    let transport: Transport
    private let logTransport: Transport
    private let session: URLSession?

    /// One account's background pages. Authorization uses the normal transport directly.
    actor QueueQuota {
        struct Pause: Error { let until: Date }

        private(set) var resumeAfter = Date.distantPast
        private var reading = false
        private var admissions: [CheckedContinuation<Void, Never>] = []
        private var pages: [CheckedContinuation<Void, Never>] = []
        private var accountDelay: TimeInterval = 0
        private var secondaryDelays: [Int: TimeInterval] = [:]
        private let now: @Sendable () -> Date

        init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

        func check() throws {
            guard now() >= resumeAfter else { throw Pause(until: resumeAfter) }
        }

        func read(_ request: URLRequest, repository: Int, compilerAdmission: Bool = false,
                  transport: Transport) async throws -> (Data, HTTPURLResponse) {
            // Initial cache lookups share a five-second deadline. Let the active page
            // finish, but don't wait for an entire dashboard refresh before admitting a build.
            if reading {
                try Task.checkCancellation()
                await withCheckedContinuation { waiter in
                    if compilerAdmission { admissions.append(waiter) }
                    else { pages.append(waiter) }
                }
            } else {
                reading = true
            }
            defer {
                if !admissions.isEmpty { admissions.removeFirst().resume() }
                else if !pages.isEmpty { pages.removeFirst().resume() }
                else { reading = false }
            }
            try Task.checkCancellation()
            try check()
            let (data, rawResponse) = try await transport(request)
            guard let response = rawResponse as? HTTPURLResponse else { throw GitHubError.invalidResponse }
            try observe(response, data: data, repository: repository)
            return (data, response)
        }

        func observe(_ response: HTTPURLResponse, data: Data, repository: Int) throws {
            if accountDelay > 0, now().timeIntervalSince(resumeAfter) >= accountDelay / 2,
               (200..<300).contains(response.statusCode) || response.statusCode == 304 {
                accountDelay = 0
                secondaryDelays.removeAll()
            }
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

    // Account quota applies to the authenticated API request. Download the signed
    // archive separately, without a token or blocking the queue of status reads.
    private final class LogRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
        transport = { try await session.data(for: $0) }
        logTransport = { try await session.data(for: $0, delegate: LogRedirect()) }
    }

    init(transport: @escaping Transport) {
        session = nil
        self.transport = transport
        logTransport = transport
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

        static func successes(in jobs: [ActionJob], workflow: String?) -> [Self] {
            guard let workflow else { return [] }
            // A run path can include the ref, for example .github/workflows/build.yml@main.
            let path = workflow.replacing(/(\.ya?ml)@.*/) { $0.1 }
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
        let source = ReadSource(quota: quota, repository: repository)
        let url = Self.runListURL(in: repository).appending(queryItems: [
            .init(name: "status", value: "completed"), .init(name: "exclude_pull_requests", value: "true")
        ])
        // Read only the first page per admission, even if that misses measurements for older reruns or long-running workflows.
        return try await page(url, accessToken: accessToken, source: source, previous: previous) {
            try decoder.decode(Runs.self, from: $0).workflowRuns
        }
    }

    func completedJobs(in repository: Int, run: CompletedRun, number: Int, accessToken: String,
                       quota: QueueQuota) async throws -> [ActionJob] {
        let source = ReadSource(quota: quota, repository: repository)
        struct Jobs: Decodable { let jobs: [ActionJob] }
        let decoder = Self.actionsDecoder()
        let path = "repositories/\(repository)/actions/runs/\(run.id)/attempts/\(number)/jobs"
        var unused: [URL: Page<[ActionJob]>] = [:]
        let jobs = try await pages(path: path, accessToken: accessToken, source: source,
                                   previous: [:], saving: &unused) {
            try decoder.decode(Jobs.self, from: $0).jobs
        }
        return jobs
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

    func authorizeJob(in repositoryID: Int, publicVM: Bool = false, accessToken: String) async throws -> GitHubRunnerScaleSet.Grant {
        let entry = try await admittedRepository(repositoryID, publicVM: publicVM, accessToken: accessToken)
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
        let grant = try await authorizeJob(in: repository.id, accessToken: accessToken)
        guard grant.repository.caseInsensitiveCompare(repository.fullName) == .orderedSame else {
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

    private struct Release: Decodable {
        let tag_name: String?
        let assets: [Asset]
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: URL
            let digest: String?
            let size: Int?

            // A runner receives the archive and job defaults in one frame.
            var tooLargeForSwiftBuild: Bool { size.map { $0 >= HostLink.messageLimit } ?? false }

            enum CodingKeys: String, CodingKey {
                case name, digest, size
                case browserDownloadURL = "browser_download_url"
            }
        }
    }

    struct SwiftBuildAssets: Sendable {
        let tag: String
        let names: [String]
    }

    /// Browse and install from the same public release endpoint without sending the signed-in account’s token.
    private func swiftBuildRelease(repository: String, tag: String?) async throws -> (tag: String, assets: [Release.Asset]) {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw HostSettingsError("Enter a public GitHub repository as owner/repository.")
        }
        let releases = URL(string: "https://api.github.com/repos")!
            .appending(component: String(parts[0])).appending(component: String(parts[1])).appending(component: "releases")
        let url = tag.map { releases.appending(component: "tags").appending(component: $0) }
            ?? releases.appending(component: "latest")
        var request = apiRequest(url: url, accessToken: nil)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let release = try JSONDecoder().decode(Release.self, from: await self.request(request).0)
        guard let version = release.tag_name, !version.isEmpty, tag == nil || version == tag else {
            throw HostSettingsError("GitHub did not return the requested Swift Build release.")
        }
        return (version, release.assets)
    }

    func swiftBuildAssets(repository: String, tag: String?) async throws -> SwiftBuildAssets {
        let release = try await swiftBuildRelease(repository: repository, tag: tag)
        return SwiftBuildAssets(tag: release.tag, names: release.assets.compactMap {
            !$0.tooLargeForSwiftBuild && $0.digest?.hasPrefix("sha256:") == true ? $0.name : nil
        })
    }

    func installSwiftBuild(from source: HostJobOptions.SwiftBuildSource, tag: String?, in root: URL) async throws -> SwiftBuildRelease {
        let release = try await swiftBuildRelease(repository: source.repository, tag: tag)
        guard let asset = release.assets.first(where: { $0.name == source.asset }) else {
            throw HostSettingsError("No asset named “\(source.asset)” in \(source.repository) at \(release.tag).")
        }
        guard !asset.tooLargeForSwiftBuild else {
            throw HostSettingsError("The Swift Build asset is too large to send to runners with the job settings.")
        }
        guard let checksum = asset.digest, checksum.hasPrefix("sha256:") else {
            throw HostSettingsError("Choose a Swift Build package with a SHA-256 checksum.")
        }
        let archive = try await self.request(URLRequest(url: asset.browserDownloadURL)).0
        let selected = try SwiftBuildRelease(version: release.tag, archive: archive, expectedDigest: checksum)
        try await selected.install(archive, in: root)
        return selected
    }

    func runnerDownload(accessToken: String) async throws -> GitHubRunnerDownload {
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

    struct AuthorizationRun: Sendable, Equatable {
        let id: Int64
        let sha: String
    }

    func workflowBranch(repository: Int, accessToken: String) async throws -> String {
        struct Repository: Decodable { let default_branch: String }
        let repo: Repository = try await api(path: "repositories/\(repository)", accessToken: accessToken,
                                              cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        return repo.default_branch
    }

    func checkWorkflows(repository: GitHubRepository, files: [String], branch expected: String?, accessToken: String) async throws -> String {
        struct Workflow: Decodable { let path, state: String }
        struct Branch: Decodable { let protected: Bool }
        let root = "repositories/\(repository.id)"
        let fresh = URLRequest.CachePolicy.reloadIgnoringLocalAndRemoteCacheData
        let branch = try await workflowBranch(repository: repository.id, accessToken: accessToken)
        if let expected, !branch.utf8.elementsEqual(expected.utf8) {
            throw HostSettingsError("The default branch is now \(branch). Review the workflow permissions again.")
        }
        let info: Branch = try await api(path: "\(root)/branches/\(branch)", accessToken: accessToken, cachePolicy: fresh)
        guard info.protected else { throw HostSettingsError("Protect the default branch (\(branch)) on GitHub.") }
        for file in files {
            guard !file.contains("/"), file.hasSuffix(".yml") || file.hasSuffix(".yaml") else {
                throw HostSettingsError("Specify a workflow filename.")
            }
            let workflow: Workflow
            do {
                workflow = try await api(path: "\(root)/actions/workflows/\(file)", accessToken: accessToken, cachePolicy: fresh)
            } catch {
                if case GitHubError.response(401, _) = error { throw error }
                throw HostSettingsError("Could not check .github/workflows/\(file). \(error.localizedDescription)")
            }
            guard workflow.path.utf8.elementsEqual(".github/workflows/\(file)".utf8), workflow.state == "active" else {
                throw HostSettingsError("Enable .github/workflows/\(file) on GitHub.")
            }
        }
        return branch
    }

    func dispatch(_ grant: KeyGrant, owner: Int, requestID: UUID, accessToken: String) async throws -> AuthorizationRun {
        struct Repository: Decodable {
            struct Owner: Decodable { let id: Int }
            let owner: Owner
            let id: Int
            let full_name, default_branch, visibility: String
            let `private`: Bool
        }
        struct Branch: Decodable {
            struct Commit: Decodable { let sha: String }
            let name: String
            let protected: Bool
            let commit: Commit
        }
        let root = "repositories/\(grant.repository.id)"
        let fresh = URLRequest.CachePolicy.reloadIgnoringLocalAndRemoteCacheData
        let repo: Repository = try await api(path: root, accessToken: accessToken, cachePolicy: fresh)
        guard repo.id == grant.repository.id, repo.owner.id == owner, repo.full_name == grant.repository.fullName,
              repo.private == grant.repository.isPrivate, repo.visibility == grant.repository.visibility else {
            throw HostSettingsError("The repository owner, name or visibility changed. Refresh your GitHub repositories.")
        }
        guard repo.default_branch.utf8.elementsEqual(grant.branch.utf8) else {
            throw HostSettingsError("Choose the default branch for the authorization workflow.")
        }
        let branch: Branch = try await api(path: "\(root)/branches/\(grant.branch)", accessToken: accessToken, cachePolicy: fresh)
        guard branch.name.utf8.elementsEqual(grant.branch.utf8), branch.protected else {
            throw HostSettingsError("Protect the default branch before authorizing this key.")
        }
        let id = try await dispatchWorkflow(repository: grant.repository.id, file: grant.workflow, ref: grant.branch,
                                            inputs: ["request_id": requestID.uuidString], accessToken: accessToken)
        return AuthorizationRun(id: id, sha: branch.commit.sha)
    }

    func dispatchWorkflow(repository: Int, file: String, ref: String, inputs: [String: String], accessToken: String,
                          quota: QueueQuota? = nil) async throws -> Int64 {
        struct Receipt: Decodable { let workflow_run_id: Int64 }
        let url = URL(string: "https://api.github.com/")!.appending(path: "repositories/\(repository)/actions/workflows")
            .appending(component: file).appending(path: "dispatches")
        var post = apiRequest(url: url, accessToken: accessToken)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = try JSONSerialization.data(withJSONObject: ["ref": ref, "inputs": inputs])
        let source = quota.map { ReadSource(quota: $0, repository: repository) }
        let (data, _) = try await request(post, source: source)
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        return receipt.workflow_run_id
    }

    func cancelAuthorization(_ run: AuthorizationRun, repository: Int, accessToken: String) async throws {
        struct Attempt: Decodable { let run_attempt: Int; let status: String }
        let path = "repositories/\(repository)/actions/runs/\(run.id)"
        let current: Attempt = try await api(path: path, accessToken: accessToken, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        guard current.run_attempt == 1, current.status != "completed" else { return }
        let url = URL(string: "https://api.github.com/")!.appending(path: path + "/cancel")
        var post = apiRequest(url: url, accessToken: accessToken)
        post.httpMethod = "POST"
        do { _ = try await request(post) }
        catch GitHubError.response(status: 409, message: _) {
            guard try await authorizationState(run, repository: repository, accessToken: accessToken) == "completed"
            else { throw HostSettingsError("GitHub could not cancel the authorization workflow.") }
        }
    }

    func authorizationState(_ run: AuthorizationRun, repository: Int, accessToken: String) async throws -> String {
        try await workflowState(run.id, repository: repository, accessToken: accessToken).status
    }

    struct WorkflowState: Decodable {
        let status: String
        let conclusion: String?
    }

    func workflowState(_ id: Int64, repository: Int, accessToken: String, quota: QueueQuota? = nil) async throws -> WorkflowState {
        let url = URL(string: "https://api.github.com/repositories/\(repository)/actions/runs/\(id)")!
        let source = quota.map { ReadSource(quota: $0, repository: repository) }
        return try await page(url, accessToken: accessToken, source: source,
                              cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, previous: nil) {
            try JSONDecoder().decode(WorkflowState.self, from: $0)
        }.contents
    }

    func checkSigningRun(_ claims: ReleaseClaims, repository: GitHubRepository, owner: Int, runner: Int,
                         policy: AutomaticSigning, accessToken: String,
                         grant: KeyGrant? = nil, expected: AuthorizationRun? = nil,
                         verified: @MainActor @Sendable (SigningRun) -> Void = { _ in }) async throws {
        struct Repository: Decodable {
            struct Owner: Decodable { let id: Int }
            let id: Int
            let full_name, visibility, default_branch: String
            let owner: Owner
        }
        struct Run: Decodable {
            struct Source: Decodable { let id: Int }
            let id: Int64
            let run_attempt: Int
            let head_sha, status, path, event: String
            let head_repository: Source?
            let actor, triggering_actor: SigningUser
        }
        struct Job: Decodable { let runner_id: Int?; let status: String }
        struct Jobs: Decodable { let jobs: [Job] }
        struct Comparison: Decodable { let status: String }
        let denied = HostSettingsError("GitHub did not confirm an allowed release, actor and rerun actor for this job.")
        let workflow = ".github/workflows/" + (grant?.workflow ?? "release.yml")
        let reference = "\(repository.fullName)/\(workflow)@\(claims.ref)"
        guard claims.repository_id == String(repository.id), claims.repository == repository.fullName,
              claims.repository_owner_id == String(owner), claims.repository_visibility == repository.visibility,
              claims.runner_environment == "self-hosted",
              claims.job_workflow_ref?.utf8.elementsEqual(reference.utf8) != false,
              claims.sha == claims.workflow_sha,
              let runID = claims.run_id.flatMap(Int64.init), let attempt = claims.run_attempt.flatMap(Int.init) else { throw denied }
        if let grant {
            guard grant.repository == repository, grant.matchesJob(claims) else { throw denied }
            if let expected {
                guard expected.id == runID, expected.sha == claims.sha, attempt == 1, claims.event_name == "workflow_dispatch"
                else { throw denied }
            } else {
                guard grant.operation == .secret, ["workflow_dispatch", "push"].contains(claims.event_name) else { throw denied }
            }
        } else {
            guard claims.environment == "release-signing", claims.workflow_ref.utf8.elementsEqual(reference.utf8) else { throw denied }
        }
        let root = "repositories/\(repository.id)"
        let path = "\(root)/actions/runs/\(runID)"
        let fresh = URLRequest.CachePolicy.reloadIgnoringLocalAndRemoteCacheData
        let current: Repository = try await api(path: root, accessToken: accessToken, cachePolicy: fresh)
        guard current.id == repository.id, current.owner.id == owner, current.full_name == repository.fullName,
              current.visibility == repository.visibility else { throw denied }
        let run: Run = try await api(path: path, accessToken: accessToken, cachePolicy: fresh)
        let shortRef = claims.ref.split(separator: "/", maxSplits: 2).last.map(String.init)
        let paths = [workflow, workflow + "@" + claims.ref] + (shortRef.map { [workflow + "@" + $0] } ?? [])
        guard run.id == runID, run.run_attempt == attempt, run.status == "in_progress",
              paths.contains(where: { run.path.utf8.elementsEqual($0.utf8) }),
              run.head_repository?.id == repository.id, run.head_sha == claims.sha, run.event == claims.event_name,
              claims.actor_id == String(run.actor.id) else { throw denied }
        await verified(SigningRun(id: runID, attempt: attempt, sha: run.head_sha, actor: run.actor, triggeringActor: run.triggering_actor))
        guard policy.permits(actor: run.actor, triggeringActor: run.triggering_actor) else { throw denied }
        let branch = "refs/heads/" + current.default_branch
        switch run.event {
        case _ where grant?.operation == .secret: break
        case "workflow_dispatch" where claims.ref.utf8.elementsEqual(branch.utf8): break
        case "push" where claims.ref.hasPrefix("refs/tags/"):
            let comparison: Comparison = try await api(path: "\(root)/compare/\(run.head_sha)...\(branch)",
                                                       accessToken: accessToken, cachePolicy: fresh)
            guard ["ahead", "identical"].contains(comparison.status) else { throw denied }
        default: throw denied
        }
        let jobs: [Job] = try await pages(path: "\(path)/attempts/\(attempt)/jobs", accessToken: accessToken, cachePolicy: fresh) {
            try JSONDecoder().decode(Jobs.self, from: $0).jobs
        }
        guard jobs.contains(where: { $0.runner_id == runner && $0.status == "in_progress" }) else { throw denied }
    }

    func signingUser(_ login: String, accessToken: String) async throws -> SigningUser {
        let name = login.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            throw HostSettingsError("Enter a GitHub username.")
        }
        let user: SigningUser = try await api(path: "users/\(name)", accessToken: accessToken,
                                              cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        guard user.login.caseInsensitiveCompare(name) == .orderedSame else { throw GitHubError.invalidResponse }
        return user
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

    /// Device-flow tokens refresh without a client secret, so the coordinator never stores one.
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
        var compilerAdmission = false
    }

    private func pages<Element: Sendable>(
        path: String, accessToken: String, source: ReadSource? = nil,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy, decode: (Data) throws -> [Element]
    ) async throws -> [Element] {
        var unused: [URL: Page<[Element]>] = [:]
        return try await pages(path: path, accessToken: accessToken, source: source, cachePolicy: cachePolicy,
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
                                                         compilerAdmission: source.compilerAdmission, transport: transport)
        } else {
            (data, response) = try await self.request(request)
        }
        let next = response.value(forHTTPHeaderField: "Link").map { $0.contains("rel=\"next\"") }
        let etag = response.value(forHTTPHeaderField: "ETag")
        if response.statusCode == 304, let previous {
            // A 304 can update the pagination metadata or omit it entirely.
            return Page(contents: previous.contents, next: next ?? previous.next, etag: etag ?? previous.etag)
        }
        try Self.checkStatus(response, data: data)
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

    enum CompilerAccess: Equatable {
        case denied, read, pending, contribute, stage
        case review(CompilerReview)
    }

    struct CompilerPull: Decodable, Sendable {
        struct Ref: Decodable {
            struct Repository: Decodable {
                let id: Int
                let default_branch: String?
            }
            let repo: Repository?
            let ref: String
            let sha: String
        }
        let number: Int
        let base: Ref
        let head: Ref
        // References embedded in an Actions run omit these fields.
        let state: String?
        let merged_at: String?
    }

    struct CompilerRun: Decodable, Sendable {
        struct Source: Decodable { let id: Int }
        let id: Int64
        let run_attempt: Int?
        let head_branch: String?
        let head_sha: String
        let head_repository: Source?
        let event: String
        let status: String?
        let conclusion: String?
        let pull_requests: [CompilerPull]?

        func pullRequest(in repository: Int, targeting branch: String) -> Int? {
            guard let linked = pull_requests, linked.count == 1, let pull = linked.first,
                  let source = head_repository?.id, pull.head.repo?.id == source,
                  head_branch?.utf8.elementsEqual(pull.head.ref.utf8) == true, pull.head.sha == head_sha,
                  pull.base.repo?.id == repository, pull.base.ref.utf8.elementsEqual(branch.utf8) else { return nil }
            return pull.number
        }
    }

    struct CompilerPoll: Sendable {
        let pull: Page<CompilerPull>
        let attempt: Page<CompilerRun>
    }

    /// Never infer write access from a workflow's environment or a scale set's predicted workload.
    func compilerAccess(_ job: CompilerJobID, in scope: CompilerScope, token: String, quota: QueueQuota,
                        completed: Bool, branch: String? = nil) async throws -> CompilerAccess {
        try await checkCompilerRun(job.run, job: job, completed: completed, merged: nil,
                                   in: scope, token: token, quota: quota, branch: branch)
    }

    func compilerAccess(for review: CompilerReview, in scope: CompilerScope, token: String, quota: QueueQuota,
                        branch: String?, previous: CompilerPoll? = nil) async throws -> (CompilerAccess, CompilerPoll?) {
        guard branch?.utf8.elementsEqual(review.branch.utf8) != false else { return (.read, nil) }
        let base = URL(string: "https://api.github.com/")!.appending(path: "repositories/\(scope.repository)")
        let source = ReadSource(quota: quota, repository: scope.repository)
        func refresh<T: Decodable & Sendable>(_ path: String, previous: Page<T>?) async throws -> Page<T> {
            try await self.page(base.appending(path: path), accessToken: token, source: source,
                           cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, previous: previous) {
                try JSONDecoder().decode(T.self, from: $0)
            }
        }
        let page = try await refresh("pulls/\(review.number)", previous: previous?.pull)
        let pull = page.contents
        guard pull.number == review.number, pull.head.sha == review.head, pull.base.repo?.id == scope.repository,
              pull.base.ref.utf8.elementsEqual(review.branch.utf8) else { return (.read, nil) }
        if pull.state == "open" {
            guard (branch ?? pull.base.repo?.default_branch)?.utf8.elementsEqual(review.branch.utf8) == true else { return (.read, nil) }
        } else {
            guard pull.state == "closed", pull.merged_at != nil else { return (.read, nil) }
        }

        // Retain both validators until this attempt finishes. A later successful
        // rerun cannot authorize the results of an earlier failed attempt.
        let attempt: Page<CompilerRun>
        if pull.state == "open", let cached = previous?.attempt, cached.contents.status == "completed" {
            attempt = cached
        } else {
            attempt = try await refresh("actions/runs/\(review.run)/attempts/\(review.attempt)", previous: previous?.attempt)
        }
        let run = attempt.contents
        guard run.id == review.run, run.run_attempt == review.attempt else { return (.read, nil) }
        if run.status == "completed", run.conclusion != "success" { return (.read, nil) }
        let poll = CompilerPoll(pull: page, attempt: attempt)
        guard pull.state == "closed", run.status == "completed" else { return (.pending, poll) }
        let access = try await checkCompilerRun(review.run, job: nil, completed: true, merged: (pull, run),
                                               in: scope, token: token, quota: quota, branch: branch)
        return (access, access == .pending ? poll : nil)
    }

    private func checkCompilerRun(_ runID: Int64, job: CompilerJobID?, completed: Bool, merged: (pull: CompilerPull, run: CompilerRun)?,
                                  in scope: CompilerScope, token: String, quota: QueueQuota, branch: String?) async throws -> CompilerAccess {
        struct Repository: Decodable {
            struct Owner: Decodable { let id: Int }
            let id: Int
            let visibility: String
            let owner: Owner
            let default_branch: String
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
            let run_attempt: Int?
            let runner_id: Int?
            let runner_name: String?
            let conclusion: String?
            let status: String
        }
        struct Jobs: Decodable { let jobs: [Job] }
        let base = "repositories/\(scope.repository)"
        let runPath = "\(base)/actions/runs/\(runID)"
        let fresh = URLRequest.CachePolicy.reloadIgnoringLocalAndRemoteCacheData
        // An idle connection from an earlier job can spend the entire compiler
        // lookup budget waiting for a retry. Reuse connections within this check.
        let checkSession = session.map { URLSession(configuration: $0.configuration) }
        defer { checkSession?.finishTasksAndInvalidate() }
        let client = checkSession.map(GitHubClient.init(session:)) ?? self
        let source = ReadSource(quota: quota, repository: scope.repository, compilerAdmission: !completed)
        func load<T: Decodable & Sendable>(_ path: String) async throws -> T {
            let url = URL(string: "https://api.github.com/")!.appending(path: path)
            let page = try await client.page(url, accessToken: token, source: source, cachePolicy: fresh, previous: nil) {
                try JSONDecoder().decode(T.self, from: $0)
            }
            return page.contents
        }
        let run: CompilerRun
        if let merged { run = merged.run }
        else { run = try await load(runPath) }
        guard run.id == runID, ["push", "pull_request", "workflow_dispatch"].contains(run.event) else { return .denied }
        let repo: Repository = try await load(base)
        guard repo.id == scope.repository, repo.owner.id == scope.owner,
              repo.visibility == (scope.isPublic ? "public" : "private") else { return .denied }
        let target = branch ?? repo.default_branch
        if let pull = merged?.pull {
            guard run.event == "pull_request", run.head_sha == pull.head.sha, target.utf8.elementsEqual(pull.base.ref.utf8),
                  let sourceID = run.head_repository?.id, sourceID == pull.head.repo?.id,
                  run.head_branch?.utf8.elementsEqual(pull.head.ref.utf8) == true else { return .read }
            if run.pull_requests?.isEmpty == false, run.pullRequest(in: scope.repository, targeting: target) != pull.number {
                return .read
            }
            let current: Branch = try await load("\(base)/branches/\(target)")
            guard current.name.utf8.elementsEqual(target.utf8), !scope.isPublic || current.protected else { return .read }
            // GitHub REST 2026-03-10 removed merge_commit_sha from pull requests.
            // Only the merged event identifies the integrated commit after a squash or rebase.
            struct Event: Decodable {
                let event: String
                let commit_id: String?
            }
            let events: [Event] = try await client.pages(path: "\(base)/issues/\(pull.number)/events", accessToken: token,
                                                         source: source, cachePolicy: fresh) {
                try JSONDecoder().decode([Event].self, from: $0)
            }
            guard let sha = events.first(where: { $0.event == "merged" })?.commit_id else { return .pending }
            if sha != current.commit.sha {
                let comparison: Comparison = try await load("\(base)/compare/\(sha)...\(current.commit.sha)")
                guard comparison.status == "ahead" else { return .read }
            }
            return .contribute
        } else if run.event == "pull_request" {
            guard run.head_repository != nil, run.head_branch != nil else { return .read }
            if !completed {
                if run.pull_requests?.isEmpty == false, run.pullRequest(in: scope.repository, targeting: target) == nil {
                    return .read
                }
                return .stage
            }
        } else {
            guard run.event == "push", run.head_repository?.id == scope.repository,
                  run.head_branch?.utf8.elementsEqual(target.utf8) == true else { return .read }
            do {
                let branch: Branch = try await load("\(base)/branches/\(target)")
                guard branch.name.utf8.elementsEqual(target.utf8), !scope.isPublic || branch.protected else { return .read }
                // GitHub reports only a short name for a push. If a tag has the same name as
                // the branch, the coordinator cannot independently disambiguate the run.
                let tags: [Reference] = try await load("\(base)/git/matching-refs/tags/\(target)")
                guard !tags.contains(where: { $0.ref.utf8.elementsEqual("refs/tags/\(target)".utf8) }) else { return .read }
                if run.head_sha != branch.commit.sha {
                    let comparison: Comparison = try await load("\(base)/compare/\(run.head_sha)...\(branch.commit.sha)")
                    guard comparison.status == "ahead" else { return .read }
                }
            } catch {
                // Only writes depend on the branch endpoint. The repository was verified above.
                if case GitHubError.response(401, _) = error { throw error }
                guard job != nil, !completed, !Task.isCancelled else { throw error }
                return .read
            }
        }

        guard completed, let job else { return .contribute }
        // A rerun may have started since this one-job listener exited. Its runner ID is unique across attempts.
        var unused: [URL: Page<[Job]>] = [:]
        let jobs: [Job] = try await client.pages(
            path: "\(runPath)/jobs", accessToken: token,
            query: [.init(name: "filter", value: "all")], source: source, cachePolicy: fresh,
            previous: [:], saving: &unused
        ) {
            try JSONDecoder().decode(Jobs.self, from: $0).jobs
        }
        guard let match = jobs.first(where: { $0.runner_id == job.runner && $0.runner_name == job.name }) else { return .read }
        if match.status == "in_progress" { return .pending }
        guard match.status == "completed", match.conclusion == "success" else { return .read }
        guard run.event == "pull_request" else { return .contribute }
        guard let attempt = match.run_attempt else { return .read }
        // Capture GitHub's association while the PR is open. The API can clear it
        // after a merge. A commit alone does not identify a PR or its destination.
        let original: CompilerRun
        if run.run_attempt == attempt, run.pull_requests?.isEmpty == false {
            original = run
        } else {
            original = try await load("\(runPath)/attempts/\(attempt)")
        }
        guard original.status != "completed" || original.conclusion == "success",
              original.id == runID, original.run_attempt == attempt, original.event == run.event,
              original.head_sha == run.head_sha,
              let number = original.pullRequest(in: scope.repository, targeting: target) else { return .read }
        return .review(CompilerReview(run: runID, attempt: attempt, number: number, head: original.head_sha, branch: target))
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
        guard branch.name.utf8.elementsEqual(env.branch.utf8), branch.commit.sha.count == 40, branch.commit.sha.allSatisfy(\.isHexDigit) else {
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
            self.init(path: attempt.path, sha: attempt.headSha)
        }

        init?(path: String?, sha: String?) {
            guard let path, path.hasPrefix(".github/workflows/"),
                  path.hasSuffix(".yml") || path.hasSuffix(".yaml"),
                  path.dropFirst(".github/workflows/".count).unicodeScalars.allSatisfy({
                      !"/@\\?#%".unicodeScalars.contains($0) && !CharacterSet.controlCharacters.contains($0)
                  }),
                  let sha, sha.count == 40, sha.allSatisfy(\.isHexDigit) else { return nil }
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
        case unavailable = "The coordinator couldn’t read the workflow file from GitHub."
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
        let source = ReadSource(quota: quota, repository: repository)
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

    func artifactCount(in repository: Int, run: Int64, accessToken: String, quota: QueueQuota) async throws -> Int {
        struct Listing: Decodable { let totalCount: Int }
        let url = URL(string: "https://api.github.com/repositories/\(repository)/actions/runs/\(run)/artifacts?per_page=1")!
        let page = try await page(url, accessToken: accessToken, source: .init(quota: quota, repository: repository), previous: nil) {
            try Self.actionsDecoder().decode(Listing.self, from: $0)
        }
        return page.contents.totalCount
    }

    func cacheUsage(in repository: Int, run: Int64, attempt: Int?, job: Int64?, accessToken: String,
                    quota: QueueQuota) async throws -> CompilationCacheUsage? {
        let path: String
        if let job { path = "jobs/\(job)" }
        else if let attempt { path = "runs/\(run)/attempts/\(attempt)" }
        else { throw GitHubError.invalidResponse }
        let url = URL(string: "https://api.github.com/repositories/\(repository)/actions/\(path)/logs")!
        let (data, response) = try await quota.read(apiRequest(url: url, accessToken: accessToken),
                                                   repository: repository, transport: logTransport)
        guard response.statusCode == 302, let location = response.value(forHTTPHeaderField: "Location"),
              let download = URL(string: location), download.scheme == "https" else {
            try Self.checkStatus(response, data: data)
            throw GitHubError.invalidResponse
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (file, result) = try await session.download(from: download)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (result as? HTTPURLResponse)?.statusCode == 200 else { throw GitHubError.invalidResponse }
        return try await Self.cacheUsage(inLogs: file, archived: job == nil)
    }

    @concurrent static func cacheUsage(inLogs file: URL, archived: Bool = true) async throws -> CompilationCacheUsage? {
        if !archived { return try CompilationCacheNotes.read(file, githubTimestamps: true) }
        // The ZIP repeats job output in per-step subfolders. Stream only top-level
        // job transcripts, keeping credentials and other log content off the paired Mac.
        let result = try await Subprocess.run(.path("/usr/bin/tar"),
            arguments: .init(["-xOf", file.path, "--exclude", "*/*", "*.txt"]), input: .none, output: .sequence, error: .discarded
        ) { execution in
            var notes = CompilationCacheNotes(githubTimestamps: true)
            for try await buffer in execution.standardOutput {
                try Task.checkCancellation()
                notes.append(buffer.withUnsafeBytes { Data($0) })
            }
            return notes.finish()
        }
        guard result.terminationStatus.isSuccess else { throw GitHubError.invalidResponse }
        return result.closureResult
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

    func actions(in repository: Int, attempt: ActionAttempt?, accessToken: String, quota: QueueQuota,
                 previous: ActionSnapshot?) async throws -> ActionSnapshot {
        let source = ReadSource(quota: quota, repository: repository)
        let decoder = Self.actionsDecoder()
        if let attempt {
            struct Listing: Decodable { let jobs: [ActionJob] }
            let path = "repositories/\(repository)/actions/runs"
            let base = URL(string: "https://api.github.com/")!
            var lastState: Page<AttemptState>?
            var lastPages: [URL: Page<[ActionJob]>] = [:]
            if case .jobs(_, let state, let pages) = previous {
                lastState = state
                lastPages = pages
            }
            func runPath(_ number: Int?) -> String {
                path + "/\(attempt.run)" + (number.map { "/attempts/\($0)" } ?? "")
            }
            // Read the attempt first. All visible jobs can finish before GitHub creates their dependents.
            let state = try await page(base.appending(path: runPath(attempt.number)), accessToken: accessToken,
                                       source: source, previous: lastState) { try decoder.decode(AttemptState.self, from: $0) }
            // Pin a request for the latest attempt to the one we just read, even if a rerun starts mid-read.
            let jobsPath = runPath(attempt.number ?? state.contents.runAttempt) + "/jobs"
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

    private func request(_ request: URLRequest, source: ReadSource? = nil) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await transport(request)
        guard let response = response as? HTTPURLResponse else { throw GitHubError.invalidResponse }
        if let source { try await source.quota.observe(response, data: data, repository: source.repository) }
        try Self.checkStatus(response, data: data)
        return (data, response)
    }

    static func checkStatus(_ response: HTTPURLResponse, data: Data) throws {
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
