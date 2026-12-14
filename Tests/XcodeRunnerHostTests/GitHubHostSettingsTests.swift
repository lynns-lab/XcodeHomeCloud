import DistributionKit
import Foundation
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
@testable import XcodeRunnerHostApp

@MainActor @Suite(.timeLimit(.minutes(1)))
struct GitHubHostSettingsTests {
    private func waitForSignIn(_ model: GitHubHostSettings) async throws {
        try await waitUntil { !model.isConnecting }
        await model.shutDown()
    }

    @Test func hostedPackageRelayStartsWithoutRepositorySettings() async throws {
        struct RelaySettings: Decodable {
            let origin: URL
            let authorization: String
        }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let auth = GitHubAuthentication(clientID: "app", client: GitHubClient(), store: MemorySecretStore())
        let relay = GitHubPackageAccess(installation: installation, authentication: auth)
        let storage = HostInstallation.Storage(directory: root.appending(path: "Storage"))
        #expect(installation.environment(for: storage)["SWIFTPM_MIRROR_CONFIG"] == nil)
        try Data("obsolete".utf8).write(to: installation.hostRoot.appending(path: "github-package-repositories.json"))
        try await relay.start()
        do {
            let config = installation.packageGitConfiguration.deletingPathExtension().appendingPathExtension("json")
            let settings = try JSONDecoder().decode(RelaySettings.self, from: Data(contentsOf: config))
            let url = settings.origin.appending(path: "owner/Library.git/info/refs")
                .appending(queryItems: [URLQueryItem(name: "service", value: "git-upload-pack")])
            let (_, response) = try await URLSession.shared.data(from: url)
            #expect((response as? HTTPURLResponse)?.statusCode == 401)
            var push = URLRequest(url: settings.origin.appending(path: "Owner/Library.git/info/refs")
                .appending(queryItems: [URLQueryItem(name: "service", value: "git-receive-pack")]))
            push.setValue(settings.authorization, forHTTPHeaderField: "Authorization")
            let (_, refusal) = try await URLSession.shared.data(for: push)
            #expect((refusal as? HTTPURLResponse)?.statusCode == 403)
            await relay.stop()
            #expect(!FileManager.default.fileExists(atPath: config.path))
            #expect(!FileManager.default.fileExists(atPath: installation.packageGitConfiguration.path))
        } catch {
            await relay.stop()
            throw error
        }
    }

    @Test(arguments: [false, true])
    func unsuccessfulSignInKeepsTheRepositorySelection(isCancelled: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        let previous = GitHubHostConfiguration(repositories: [repository])
        try previous.save(to: record)
        let client = GitHubClient(transport: { request in
            if isCancelled { throw CancellationError() }
            let body = #"{"error":"incorrect_client_credentials","error_description":"The Client ID is incorrect."}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let model = GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: MemorySecretStore()),
            openURL: { _ in Issue.record("Authorization should fail before opening a browser."); return false }
        )
        model.signIn()
        try await waitForSignIn(model)
        #expect(try GitHubHostConfiguration.load(from: record) == previous)
        #expect(model.selectedRepositoryIDs == [repository.id])
        #expect(model.selectableRepositories == [repository])
        #expect(model.account == nil)
        #expect((model.errorMessage == nil) == isCancelled)
    }

    @Test func actionsUsesTheSavedRepositoryAndSelectedAttempt() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try GitHubHostConfiguration(repositories: [GitHubRepository(id: 1, fullName: "owner/Project")])
            .save(to: installation.hostRoot.appending(path: "github-host.json"))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let path = "/repositories/1/actions/runs"
        let jobs = path + "/42/attempts/2/jobs"
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[]}"#),
            .init(path: path, body: #"{"workflow_runs":[{"id":42,"name":"CI","run_number":7,"run_attempt":2,"head_sha":"abc123","event":"push","status":"completed","conclusion":"failure","created_at":"2026-01-01T12:00:00Z","html_url":"https://github.com/owner/Project/actions/runs/42"},{"id":41,"run_number":6,"head_sha":"abc","event":"push","status":null,"created_at":"2026-01-01T11:00:00Z","html_url":"https://github.com/owner/Project/actions/runs/41"}]}"#),
            .init(path: jobs, body: #"{"jobs":[{"id":51,"name":"Build","status":"completed","conclusion":"success"}]}"#,
                  headers: ["Link": "<next>; rel=\"next\""]),
            .init(path: jobs, body: #"{"jobs":[{"id":52,"name":"Test","status":"completed","conclusion":"failure","steps":[{"name":"Unit tests","number":1,"status":"completed","conclusion":"failure"}]}]}"#),
            .init(path: path, body: #"{"message":"Forbidden"}"#, status: 403),
            .init(path: path, body: #"{"message":"Bad credentials"}"#, status: 401)
        ])
        let client = await transport.client
        let model = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store))
        await model.restore()
        guard case .refused = await model.actions(in: 2, attempt: nil),
              case .actionRuns(let runs) = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(runs.count == 2)
        #expect(runs.last?.runAttempt == nil)
        let run = try #require(runs.first)
        let source = try #require(ActionsView.Source.selected(in: model.report).first)
        #expect(source.matches(.init(login: source.login, repository: .init(id: 1, fullName: "owner/Renamed"))))
        #expect(!source.matches(.init(login: "other", repository: source.repository)))
        let browser = RunBrowser()
        browser.actions[source.id] = runs
        let pairing = HostPairing(id: UUID(), name: "Dashboard", key: Data())
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.build)))
        let local = HostRun(operation: operation, dashboard: pairing, requestedAt: run.createdAt.addingTimeInterval(-10))
        browser.report = RunReport(runs: [local])
        let first = RunBrowser.ID.github("owner", 1, 42, 2)
        #expect(browser.items(in: [source]).map(\.id) == [first, .mac(local.id), .github("owner", 1, 41, nil)])
        let renamed = ActionsView.Source(login: source.login, repository: .init(id: 1, fullName: "owner/Renamed"))
        guard case .github(let updated) = browser.items(in: [renamed]).first else { throw HostLinkError.unexpectedReply }
        #expect(updated.source == renamed)
        browser.filter = .failed
        #expect(browser.items(in: [source]).map(\.id) == [first])
        browser.filter = .all
        browser.source = .github
        browser.search = "abc123"
        #expect(browser.items(in: [source]).map(\.id) == [first])
        #expect(browser.items(in: []).isEmpty)
        browser.source = .mac
        browser.search = "Reader"
        #expect(browser.items(in: [source]).map(\.id) == [.mac(local.id)])
        guard case .actionJobs(let result) = await model.actions(in: 1, attempt: .init(run: run.id, number: run.runAttempt)),
              case .refused(let denied) = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(result.map(\.name) == ["Build", "Test"])
        #expect(result.last?.steps?.first?.name == "Unit tests")
        #expect(denied.contains("403"))
        #expect(model.account != nil)
        guard case .refused = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(model.account == nil)
        #expect(await transport.requests.filter { $0.url?.path == jobs }.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
        #expect(await transport.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer token")
        await model.shutDown()
    }

    @Test func deviceSignInOpensGitHubAndKeepsTheRepositorySelection() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        let previous = GitHubHostConfiguration(repositories: [repository])
        try previous.save(to: record)
        let transport = GitHubTestTransport([
            .init(path: "/login/device/code", body: #"{"device_code":"device","user_code":"USER-CODE","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"token"}"#),
            .init(path: "/user", body: #"{"id":1,"login":"owner"}"#),
            .init(path: "/user/installations", body: #"{"installations":[]}"#),
        ])
        let client = await transport.client
        let authentication = GitHubAuthentication(clientID: "app", client: client, store: MemorySecretStore(), sleep: { _ in })
        var opened: [URL] = []
        let model = GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            app: GitHubApp(clientID: "app", slug: "host-app"), client: client, authentication: authentication,
            openURL: { opened.append($0); return true }
        )
        model.signIn()
        try await waitForSignIn(model)
        #expect(model.account?.login == "owner")
        #expect(model.errorMessage == nil)
        #expect(try await authentication.account()?.login == "owner")
        #expect(try GitHubHostConfiguration.load(from: record) == previous)
        #expect(model.selectedRepositoryIDs == [repository.id])
        let body = try #require(await transport.requests.first?.httpBody)
        #expect(URLComponents(string: "?" + String(decoding: body, as: UTF8.self))?.queryItems?.contains(
            URLQueryItem(name: "client_id", value: "app")
        ) == true)
        model.installApp()
        #expect(opened == [
            URL(string: "https://github.com/login/device")!,
            URL(string: "https://github.com/apps/host-app/installations/new")!,
        ])
    }

    @Test(arguments: [true, false])
    func savedRepositoryIdentitySurvivesRenameAndOldNameReuse(isStillAccessible: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let saved = GitHubRepository(id: 1, fullName: "owner/Previous")
        try GitHubHostConfiguration(repositories: [saved])
            .save(to: installation.hostRoot.appending(path: "github-host.json"))
        let directory = try installation.runnersRoot().appending(path: "existing")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"agentId":1,"agentName":"existing","gitHubUrl":"https://github.com/owner/Renamed"}"#.utf8)
            .write(to: directory.appending(path: ".runner"))
        try Data().write(to: directory.appending(path: ".xcode-runner-host"))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let accessible = isStillAccessible
            ? #"{"repositories":[{"id":1,"full_name":"owner/Renamed","private":true,"visibility":"private"},{"id":2,"full_name":"owner/Previous"}]}"#
            : #"{"repositories":[{"id":2,"full_name":"owner/Previous"}]}"#
        let listing: [GitHubTestTransport.Reply] = [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: accessible),
        ]
        let transport = GitHubTestTransport(listing + listing + (isStillAccessible ? [
            .init(path: "/repos/owner/Renamed/actions/runners", body: #"{"runners":[{"id":1,"name":"existing","status":"online","busy":false,"labels":[]}]}"#),
            .init(path: "/repos/owner/Renamed/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
        ] : []))
        let client = await transport.client
        let pool = HostExecutionPool(directory: installation.poolDirectory)
        try await pool.configure(maximumConcurrentJobs: 1)
        let model = GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
            installation: installation, pool: pool, client: client,
            authentication: GitHubAuthentication(clientID: "app", client: client, store: store)
        )
        await model.restore()
        model.storageIsReady = true
        await model.synchronize()
        let status = try #require(model.runnerStatuses.first)
        #expect(status.repository.id == saved.id)
        #expect(status.repository.fullName == (isStillAccessible ? "owner/Renamed" : saved.fullName))
        #expect(model.selectedPrivateRepository(saved.id)?.fullName == (isStillAccessible ? "owner/Renamed" : nil))
        #expect(!model.canDistribute(SigningEnvironment(id: saved.id, repository: saved.fullName)))
        #expect(status.onlineCount == (isStillAccessible ? 1 : 0))
        #expect((status.errorMessage == nil) == isStillAccessible)
        #expect(await transport.requests.allSatisfy { $0.url?.path.hasPrefix("/repos/owner/Previous/") == false })
        if isStillAccessible {
            let reply = try await model.authorizeRunner(repositoryID: status.repository.id, access: .checkConnection)
            guard case .completed = reply else { Issue.record("The selected repository cannot take jobs after being renamed."); return }
            await model.signOut(confirmedLogin: "owner")
            do {
                _ = try await model.authorizeRunner(repositoryID: status.repository.id, access: .checkConnection)
                Issue.record("A disconnected host authorized a new job.")
            } catch GitHubError.notSignedIn { }
        }
    }

    @Test func aPublicSelectionNeverBecomesNativeWhenVisibilityChanges() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        let saved = GitHubRepository(id: 1, fullName: "owner/Project", isPrivate: false, visibility: "public")
        let legacy = GitHubRepository(id: 3, fullName: "owner/Legacy", isPrivate: true)
        try GitHubHostConfiguration(repositories: [saved, legacy]).save(to: record)
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"},{"id":2,"full_name":"owner/Other","private":false,"visibility":"public"},{"id":3,"full_name":"owner/Legacy","private":true,"visibility":"private"}]}"#),
        ])
        let client = await transport.client
        let model = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store))
        await model.restore()
        try model.saveSelection([1, 2, 3])
        #expect(model.report.changedVisibility == [1])
        #expect(model.selectedPublicRepositories.map(\.id) == [2])
        #expect(try GitHubHostConfiguration.load(from: record).repositories.first == saved)
        await #expect(throws: HostSettingsError.self) { try await model.authorizeRunner(repositoryID: 1, access: .connect) }
        try model.saveSelection([2])
        try model.saveSelection([1, 2])
        #expect(model.report.changedVisibility == [])
    }

    @Test func tokenExpirationDuringProvisioningRefreshesWithoutSigningOut() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try GitHubHostConfiguration(repositories: [repository])
            .save(to: installation.hostRoot.appending(path: "github-host.json"))
        let directory = try installation.runnersRoot().appending(path: "existing")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"agentId":1,"agentName":"existing","gitHubUrl":"https://github.com/owner/Project"}"#.utf8)
            .write(to: directory.appending(path: ".runner"))
        try Data().write(to: directory.appending(path: ".xcode-runner-host"))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "expiring",
            refreshToken: "refresh", expiresAt: Date.distantFuture, refreshExpiresAt: Date.distantFuture
        )))
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}]}"#),
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}]}"#),
            .init(path: "/repos/owner/Project/actions/runners", body: #"{"message":"Bad credentials"}"#, status: 401),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"fresh","refresh_token":"new-refresh","expires_in":28800,"refresh_token_expires_in":3600}"#),
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}]}"#),
            .init(path: "/repos/owner/Project/actions/runners", body: #"{"runners":[{"id":1,"name":"existing","status":"online","busy":false,"labels":[]}]}"#),
            .init(path: "/repos/owner/Project/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
        ])
        let client = await transport.client
        let pool = HostExecutionPool(directory: installation.poolDirectory)
        try await pool.configure(maximumConcurrentJobs: 1)
        let model = GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
            installation: installation, pool: pool, client: client,
            authentication: GitHubAuthentication(clientID: "app", client: client, store: store)
        )
        await model.restore()
        model.storageIsReady = true
        await model.synchronize()
        #expect(model.account?.login == "owner")
        #expect(model.errorMessage == nil)
        #expect(model.runnerStatuses.first?.onlineCount == 1)
        let saved = try JSONDecoder().decode(GitHubCredentials.self, from: #require(store.read()))
        #expect(saved.accessToken == "fresh")
        #expect(saved.refreshToken == "new-refresh")
        #expect(await transport.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer fresh")
    }

    @Test func revocationDuringProvisioningMakesSignInAvailableAgain() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try GitHubHostConfiguration(repositories: [repository])
            .save(to: installation.hostRoot.appending(path: "github-host.json"))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "revoked",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let client = GitHubClient(transport: { request in
            let body: String
            let status: Int
            switch request.url?.path {
            case "/user/installations":
                body = #"{"installations":[{"id":10}]}"#
                status = 200
            case "/user/installations/10/repositories":
                body = #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}]}"#
                status = 200
            default:
                body = #"{"message":"Bad credentials"}"#
                status = 401
            }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        })
        let pool = HostExecutionPool(directory: installation.poolDirectory)
        try await pool.configure(maximumConcurrentJobs: 24)
        let model = GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
            installation: installation, pool: pool, client: client,
            authentication: GitHubAuthentication(clientID: "app", client: client, store: store)
        )
        await model.restore()
        #expect(model.account != nil)
        model.storageIsReady = true
        await model.synchronize()
        #expect(model.account == nil)
        #expect(model.errorMessage?.contains("Sign in") == true)
        // The statuses from the rejected run stay visible after the refresh fails.
        #expect(model.runnerStatuses.first?.errorMessage?.contains("Bad credentials") == true)
    }

    @Test(arguments: ["private", "public", "internal"])
    func nativeRunnersRetireWhenDeselectedOrNoLongerPrivate(visibility: String) async throws {
        let staysSelected = visibility != "private"
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Unlinked")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        let directory = try installation.runnersRoot().appending(path: "existing")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"agentId":7,"agentName":"existing","gitHubUrl":"https://github.com/owner/Unlinked"}"#.utf8)
            .write(to: directory.appending(path: ".runner"))
        try Data().write(to: directory.appending(path: ".xcode-runner-host"))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let listing: [GitHubTestTransport.Reply] = [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Unlinked","private":\#(visibility != "public"),"visibility":"\#(visibility)"}]}"#),
        ]
        let runners = GitHubTestTransport.Reply(
            path: "/repos/owner/Unlinked/actions/runners",
            body: #"{"runners":[{"id":7,"name":"existing","status":"online","busy":false,"labels":[]}]}"#
        )
        let transport = GitHubTestTransport(listing + listing + [
            runners, runners, .init(path: "/repos/owner/Unlinked/actions/runners/7", body: "", status: 204),
        ] + (staysSelected ? listing + listing : []))
        let client = await transport.client
        let pool = HostExecutionPool(directory: installation.poolDirectory)
        try await pool.configure(maximumConcurrentJobs: 1)
        let model = GitHubHostSettings(detectEnvironment: { _ in throw CocoaError(.fileReadNoSuchFile) },
            installation: installation, pool: pool, client: client,
            authentication: GitHubAuthentication(clientID: "app", client: client, store: store)
        )
        model.storageIsReady = true

        if !staysSelected {
            // Before the credentials are restored, removing the runners waits for sign-in.
            #expect(try await model.updateRepositorySelection([])?.contains("Sign in") == true)
            #expect(try !RunnerDirectory(url: directory).isRemoved())
            #expect(try GitHubHostConfiguration.load(from: record).unlinkedRepositories == [repository])
        }

        await model.restore()
        await model.synchronize()
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        #expect(try RunnerDirectory(url: directory).isRemoved())
        #expect(model.runnerStatuses.isEmpty)
        let saved = try GitHubHostConfiguration.load(from: record)
        #expect(saved.unlinkedRepositories.isEmpty)
        #expect(saved.repositories.map(\.id) == (staysSelected ? [repository.id] : []))
        if staysSelected {
            await model.synchronize()
            #expect(model.runnerStatuses.isEmpty)
            #expect(await transport.requests.last?.url?.path == "/user/installations/10/repositories")
            try model.saveSelection([])
            await model.synchronize()
            #expect(try GitHubHostConfiguration.load(from: record).unlinkedRepositories.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func expirationOrRevocationMakesSignInAvailableAgain(expired: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try GitHubHostConfiguration().save(to: installation.hostRoot.appending(path: "github-host.json"))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "expired",
            refreshToken: "refresh", expiresAt: expired ? Date.distantPast : Date.distantFuture,
            refreshExpiresAt: expired ? Date.distantPast : Date.distantFuture
        )))
        let client = GitHubClient(transport: { request in
            (Data(#"{"message":"Bad credentials"}"#.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        })
        let model = GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store)
        )
        await model.restore()
        #expect(model.account == nil)
        #expect(model.errorMessage != nil)
    }

    @Test func unreadableSettingsBlockSelectionUntilReload() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let unreadable = Data(#"{"repositories":["#.utf8)
        try unreadable.write(to: record)
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let listing: [GitHubTestTransport.Reply] = [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":2,"full_name":"owner/New","private":true,"visibility":"private"}]}"#),
        ]
        let transport = GitHubTestTransport(listing + [
            .init(path: "/user/installations", body: #"{"message":"Network unavailable"}"#, status: 503),
        ] + listing)
        let client = await transport.client
        let model = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store))
        await model.restore()
        let choice = try #require(model.selectableRepositories.first)
        do {
            _ = try await model.updateRepositorySelection([choice.id])
            Issue.record("Saved a new selection over unreadable GitHub settings.")
        } catch let error as HostSettingsError {
            #expect(error.message.contains("github-host.json"))
            #expect(error.message.contains("Reload"))
        }
        #expect(try Data(contentsOf: record) == unreadable)
        let message = try #require(model.report.configurationReadError)
        let settings = HostSettingsModel(installation: installation, github: model, installedXcodes: { [] })
        let pane = OverviewModel(settings: settings, scope: .privateRunners, addMac: {})
        pane.selection = [choice.id]
        #expect(!pane.canSave)
        pane.revert()
        let edits = RepositoryEdits(scope: .privateRunners, login: "owner", added: [choice.id], removed: [])
        guard case .refused(let reason) = await model.answer(.editRepositories(edits)),
              case .refused(let commandError) = await model.answer(.selectRepositoriesWithPrivateRunners([]))
        else { throw HostLinkError.unexpectedReply }
        #expect(reason == message)
        #expect(commandError == "Could not save the repository selection: \(message)")
        model.storageIsReady = true
        await model.synchronize()
        await model.reloadRepositories()
        let failed = model.report
        #expect(failed.configurationReadError == message)
        #expect(failed.errorMessage?.contains("Network unavailable") == true)
        #expect(!pane.canRetryRegistration)
        #expect(try Data(contentsOf: record) == unreadable)

        let saved = GitHubRepository(id: 1, fullName: "owner/Existing", isPrivate: true, visibility: "internal")
        let removed = GitHubRepository(id: 3, fullName: "owner/Removed")
        var expected = GitHubHostConfiguration(repositories: [saved], viewOnly: [saved.id], unlinkedRepositories: [removed])
        try expected.save(to: record)
        guard case .github(let report) = await model.answer(.reloadRepositories) else { throw HostLinkError.unexpectedReply }
        #expect(report.configurationReadError == nil)
        #expect(report.errorMessage == nil)
        #expect(report.savedRepositoryIDs == [saved.id])
        #expect(model.selectedRepositoryIDs == [saved.id])
        #expect(report.updating([choice.id], from: failed) == [saved.id])
        pane.selection = [choice.id]
        #expect(pane.canSave)
        try model.saveSelection(edits.applying(to: report))
        expected.repositories.append(choice)
        #expect(try GitHubHostConfiguration.load(from: record) == expected)
    }

    @Test(arguments: [true, false])
    func reloadReadsSettingsWhileSignedOut(initiallyUnreadable: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let repository = GitHubRepository(id: 1, fullName: "owner/Existing")
        let saved = GitHubHostConfiguration(repositories: [repository])
        let unreadable = Data("invalid".utf8)
        if initiallyUnreadable {
            try unreadable.write(to: record)
        } else {
            try saved.save(to: record)
        }
        let client = await GitHubTestTransport([]).client
        let model = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: MemorySecretStore()))
        await model.restore()
        if !initiallyUnreadable {
            #expect(model.savedRepositoryIDs == [repository.id])
            try unreadable.write(to: record)
            await model.reloadRepositories()
        }
        #expect(model.report.configurationReadError != nil)
        #expect(model.savedRepositoryIDs.isEmpty)
        #expect(throws: HostSettingsError.self) { try model.saveSelection([]) }
        #expect(try Data(contentsOf: record) == unreadable)

        try saved.save(to: record)
        #expect(throws: HostSettingsError.self) { try model.saveSelection([]) }
        await model.reloadRepositories()
        #expect(model.report.configurationReadError == nil)
        #expect(model.errorMessage == nil)
        #expect(model.account == nil)
        #expect(model.selectableRepositories == [repository])
        #expect(model.selectedRepositoryIDs == [repository.id])
    }

    @Test func selectionSurvivesRestartAndRemainsEditableWhenGitHubIsUnavailable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        try Data(#"{"clientID":"previous-app","appSlug":"previous-host","repositories":[{"id":1,"full_name":"owner/Project"}]}"#.utf8)
            .write(to: record)
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let client = GitHubClient(transport: { request in
            (Data(#"{"message":"Network unavailable"}"#.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        })
        let model = GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store)
        )
        await model.restore()
        #expect(model.account?.login == "owner")
        #expect(model.errorMessage?.contains("Network unavailable") == true)
        #expect(model.selectableRepositories == [repository])
        #expect(model.selectedRepositoryIDs == [repository.id])
        model.selectedRepositoryIDs = []
        try model.saveSelection(model.selectedRepositoryIDs)
        #expect(try GitHubHostConfiguration.load(from: record).repositories.isEmpty)
    }

    @Test func applyingLocalLimitPreservesRegistrationSelectionWhileSignedOut() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        let model = HostSettingsModel(installation: installation)
        model.github.storageIsReady = true
        await model.refreshPoolStatus()
        model.runnerDraft.pool.capacityInput = "24"
        await model.applyPoolConfiguration()
        #expect(model.runnerDraft.errors[.pool] == nil)
        #expect(model.poolStatus?.configuration.maximumConcurrentJobs == 24)
        #expect(model.github.errorMessage?.contains("Sign in") == true)
        #expect(try GitHubHostConfiguration.load(from: record).repositories == [repository])
    }
}
