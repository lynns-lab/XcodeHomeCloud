@testable import CompilerCacheKit
@testable import DistributionKit
import Foundation
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

@MainActor @Suite(.timeLimit(.minutes(1)))
struct GitHubHostSettingsTests {
    private func waitForSignIn(_ model: GitHubHostSettings) async throws {
        try await waitUntil { !model.isConnecting }
        await model.shutDown()
    }

    @Test func hostUpdateWaitsForGitHubAuthorization() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let blocked = AsyncStream<Void>.makeStream()
        defer { blocked.continuation.finish() }
        let client = GitHubClient { _ in
            for await _ in blocked.stream {}
            throw CancellationError()
        }
        let github = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory), client: client,
                                      authentication: GitHubAuthentication(clientID: "app", client: client, store: MemorySecretStore()))
        let host = try coordinator(at: root, github: github)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        github.signIn(opensBrowser: false)
        let pending = try await host.updateStatus()
        #expect(pending.pending["configuration"] == 1)
        #expect(!pending.ready)
        github.cancelConnection()
        blocked.continuation.finish()
        await github.shutDown()
        #expect(try await host.updateStatus().pending["configuration"] == 0)
    }

    @Test func hostUpdateWaitsForIncomingRunnerPreparation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { entered.continuation.finish(); release.continuation.finish() }
        let prepared = root.appending(path: "runner.tar.gz")
        let provisioner = RunnerProvisioner(installation: installation, installerURL: root.appending(path: "unused"), prepareArchive: { _ in
            entered.continuation.finish()
            for await _ in release.stream {}
            return prepared
        })
        let github = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory), provisioner: provisioner)
        let host = try coordinator(at: root, github: github)
        defer { await closeAuditLogs(host) }
        github.storageIsReady = true
        let download = GitHubRunnerDownload(filename: "runner.tar.gz", downloadURL: URL(string: "https://example.invalid/runner.tar.gz")!, sha256Checksum: "checksum")
        let request = Task { await github.answer(.prepareArchive(download)) }
        for await _ in entered.stream {}
        #expect(try await host.updateStatus().pending["configuration"] == 1)
        release.continuation.finish()
        guard case .archive(let url) = await request.value else { throw HostLinkError.unexpectedReply }
        #expect(url == prepared)
        #expect(try await host.updateStatus().pending["configuration"] == 0)
    }

    @Test func hostUpdateWaitsForPackageTransfers() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let github = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory))
        let host = try coordinator(at: root, github: github)
        defer { await closeAuditLogs(host) }
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { entered.continuation.finish(); release.continuation.finish() }
        let fetch = PackageFetch(repository: "owner/Package", operation: .refs, protocolV2: true, gzip: false)
        let transfer = Task {
            try await github.servePackage(fetch, reply: { reply in
                if case .completed = reply {
                    entered.continuation.finish()
                    for await _ in release.stream {}
                }
            }, next: { .packageEnd })
        }
        for await _ in entered.stream {}
        #expect(try await host.updateStatus().pending["packageTransfers"] == 1)
        release.continuation.finish()
        try await transfer.value
        #expect(try await host.updateStatus().pending["packageTransfers"] == 0)
    }

    enum Recovery: CaseIterable { case automatic, reload, cancelledSignIn, failedSignIn }

    @Test(arguments: Recovery.allCases)
    func credentialReadFailureBeforeStorageIsReadyCanRecover(recovery: Recovery) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let transport = GitHubTestTransport([.init(path: "/user/installations", body: #"{"installations":[]}"#)])
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let client = GitHubClient { request in
            if request.url?.path == "/login/device/code" {
                signal.finish()
                for await _ in pending {}
                try Task.checkCancellation()
                throw URLError(.notConnectedToInternet)
            }
            return try await transport.send(request)
        }
        let store = MemorySecretStore()
        let auth = GitHubAuthentication(clientID: "app", client: client, store: store)
        let github = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                                        client: client, authentication: auth)
        #expect(github.publicPlan(for: UUID()).isRestoringRepositories == true)
        try store.write(Data())
        github.startRestoring()
        await github.restore()
        #expect(github.account == nil && github.errorMessage != nil)
        #expect(github.report.hasRestored && !github.report.isBusy && github.canReloadRepositories)
        #expect(github.isRestoringRepositories)
        #expect(github.publicPlan(for: UUID()).isRestoringRepositories != true)
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "Owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        switch recovery {
        case .automatic: break
        case .reload:
            await github.reloadRepositories()
            #expect(github.account?.id == 1 && !github.isRestoringRepositories)
        case .cancelledSignIn, .failedSignIn:
            github.signIn(opensBrowser: false)
            for await _ in started {}
            #expect(github.isRestoringRepositories)
            if recovery == .cancelledSignIn {
                github.storageIsReady = true
                await github.restore()
                #expect(github.account == nil)
                github.cancelConnection()
            } else {
                release.finish()
            }
            try await waitForObservation { !github.isConnecting }
        }
        github.storageIsReady = true
        await github.restore()
        #expect(github.account?.id == 1)
        #expect(await transport.requests.count == 1)
        #expect(github.errorMessage == nil)
        #expect(!github.isRestoringRepositories)
        #expect(github.publicPlan(for: UUID()).isRestoringRepositories != true)
        await github.shutDown()
    }

    enum ListingRecovery: CaseIterable { case signIn, pairedRead, mountAfterFailedRetry }

    @Test(arguments: ListingRecovery.allCases)
    func initialRepositoryListingCanRecoverWithoutRunnerRegistrations(recovery: ListingRecovery) async throws {
        let signIn = recovery == .signIn
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let authorization: [GitHubTestTransport.Reply] = [
            .init(path: "/login/device/code", body: #"{"device_code":"device","user_code":"USER-CODE","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"token"}"#),
            .init(path: "/user", body: #"{"id":1,"login":"Owner"}"#)
        ]
        let offline = GitHubTestTransport.Reply(path: "/user/installations", body: #"{"message":"Offline"}"#, status: 503)
        let failures = recovery == .mountAfterFailedRetry ? [offline, offline] : [offline]
        let transport = GitHubTestTransport((signIn ? authorization : []) + failures + [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories",
                  body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"owner":{"id":2}}]}"#)
        ])
        let client = await transport.client
        let store = MemorySecretStore()
        if !signIn {
            try store.write(JSONEncoder().encode(GitHubCredentials(
                clientID: "app", account: GitHubAccount(id: 1, login: "Owner"), accessToken: "token",
                refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
            )))
        }
        let auth = GitHubAuthentication(clientID: "app", client: client, store: store, sleep: { _ in })
        let clock = ManualClock()
        let github = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                                        client: client, authentication: auth, queueNow: { clock.now })
        await github.restore()
        if signIn {
            github.signIn(opensBrowser: false)
            try await waitForObservation { !github.isConnecting }
        }
        #expect(github.errorMessage != nil && github.canReloadRepositories)
        #expect(github.isRestoringRepositories)
        if signIn {
            github.storageIsReady = true
            await github.restore()
        } else {
            // A paired Mac can resolve its repository while the job volume remains disconnected.
            _ = await github.answer(.read)
            _ = await github.answer(.read)
            try await waitForObservation { !github.isBusy }
            if recovery == .mountAfterFailedRetry {
                // Jobs can proceed without IDs after one shared retry. Mounting still refreshes the listing.
                #expect(!github.isRestoringRepositories && github.workflowRepository(for: "owner/Project") == nil)
                clock.advance(by: RemoteOperation.keepaliveTimeout)
                _ = await github.answer(.read)
                #expect(!github.isBusy)
                github.storageIsReady = true
                await github.restore()
            }
        }
        #expect(github.workflowRepository(for: "owner/Project")?.id == 1)
        #expect(github.errorMessage == nil && !github.isRestoringRepositories)
        await github.shutDown()
    }

    @Test func packageRelayStartsWithoutRepositorySettings() async throws {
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
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "expired",
            refreshToken: nil, expiresAt: .distantPast, refreshExpiresAt: nil
        )))
        let client = GitHubClient(transport: { request in
            if isCancelled { throw CancellationError() }
            let body = #"{"error":"incorrect_client_credentials","error_description":"The Client ID is incorrect."}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let model = GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store),
            openURL: { _ in Issue.record("Authorization should fail before opening a browser."); return false }
        )
        await model.restore()
        #expect(model.report.errorMessage?.contains("Could not load repositories") == true)
        model.signIn()
        try await waitForSignIn(model)
        #expect(try GitHubHostConfiguration.load(from: record) == previous)
        #expect(model.selectedRepositoryIDs == [repository.id])
        #expect(model.selectableRepositories == [repository])
        #expect(model.account == nil)
        #expect((model.errorMessage == nil) == isCancelled)
        #expect(model.report.errorMessage?.contains("Could not load repositories") != true)
    }

    private func actionsHost(
        at root: URL, repositoryIDs: [Int] = [1], isPrivate: Bool = true, store: MemorySecretStore = MemorySecretStore(), refreshToken: String? = nil,
        listing: String? = nil, idleJobs: IdleJobState? = nil, replies: [GitHubTestTransport.Reply], poll: GitHubClient.Transport? = nil,
        didRequest: @escaping @Sendable (URLRequest) -> Void = { _ in },
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) async throws -> (GitHubHostSettings, GitHubTestTransport) {
        let installation = HostInstallation(homeDirectory: root)
        let selected = repositoryIDs.map {
            GitHubRepository(id: $0, fullName: "owner/Project\($0)", isPrivate: isPrivate, visibility: isPrivate ? "private" : "public")
        }
        try GitHubHostConfiguration(repositories: selected, idleJobs: idleJobs).save(to: installation.hostRoot.appending(path: "github-host.json"))
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: refreshToken, expiresAt: nil, refreshExpiresAt: nil
        )))
        let listing = try listing ?? String(decoding: JSONEncoder().encode(["repositories": selected]), as: UTF8.self)
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: listing)
        ] + replies)
        let client = GitHubClient { request in
            defer { didRequest(request) }
            if request.url?.path.hasPrefix("/queue") == true, let poll { return try await poll(request) }
            return try await transport.send(request)
        }
        let model = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store, sleep: { _ in }),
            queueNow: now)
        await model.restore()
        return (model, transport)
    }

    private func coordinator(at root: URL, github: GitHubHostSettings, peers: [PairedMac] = []) throws -> HostSettingsModel {
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(peers))
        return HostSettingsModel(installation: HostInstallation(homeDirectory: root), github: github,
            management: HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false),
            managedMacs: PairedMacs(store: store, name: "Coordinator", role: .coordinator, browses: false),
            installedXcodes: { [] })
    }

    private func measuredJob(_ id: Int, name: String, runner: String, seconds: Int = 12, conclusion: String = "success") -> String {
        let end = Date.now
        let start = end.addingTimeInterval(-Double(seconds))
        return """
        {"id":\(id),"name":"\(name)","status":"completed","conclusion":"\(conclusion)","runner_name":"\(runner)",
         "started_at":"\(start.ISO8601Format())","completed_at":"\(end.ISO8601Format())"}
        """
    }

    @Test func idleJobsPanePreservesEditsAcrossRefreshAndRevertsToTheLatestSchedule() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (github, _) = try await actionsHost(at: root, replies: [])
        let host = try coordinator(at: root, github: github)
        defer { await closeAuditLogs(host) }
        let window = serviceWindow(host)
        let row = try #require(window.sidebarGroups.last?.rows.first { $0.pane.pane == .settings(.idleJobs) })
        window.select(row.pane)
        #expect(window.title == "Idle Jobs")
        let model = try #require(window.panes?.idleJobs)
        model.refresh()
        try await waitUntil { model.report != nil }
        #expect(!model.canSave)
        model.addWorkflow()
        let job = try #require(model.entries.first?.job)
        model.entries[0].job.file = "checks.yml"
        model.entries[0].labels = "  , "
        model.entries[0].inputs = #"{"configuration":"Release"}"#
        #expect(model.canSave)
        model.save()
        try await waitUntil { !model.isSaving }
        let saved = try #require(try github.idleJobs().state.schedule.workflows.first)
        #expect(saved.repository == job.repository && saved.file == "checks.yml" && saved.inputs == ["configuration": "Release"])
        #expect(saved.runsOn == nil && !model.hasEdits && model.error == nil)

        var existing = saved
        existing.runsOn = [""]
        _ = try github.idleJobs(.init(login: "owner", schedule: .init(workflows: [existing])))
        model.refresh()
        try await waitUntil { model.report?.state.schedule.workflows.first?.runsOn == [""] }
        #expect(!model.hasEdits && !model.hasConflict)
        model.schedule.startHour = 4
        _ = try github.idleJobs(.init(login: "owner", schedule: .init(startHour: 5)))
        model.refresh()
        try await waitUntil { model.report?.state.schedule.startHour == 5 }
        #expect(model.schedule.startHour == 4 && model.hasConflict && !model.canSave)
        model.schedule.startHour = 2
        #expect(model.hasEdits && model.hasConflict)
        model.revert()
        #expect(model.schedule.startHour == 5 && model.entries.isEmpty && !model.hasEdits)

        model.schedule.startHour = 6
        _ = try github.idleJobs(.init(login: "owner", schedule: .init(startHour: 7)))
        model.save()
        try await waitUntil { !model.isSaving }
        #expect(model.schedule.startHour == 6 && model.hasConflict && !model.canSave)
        #expect(try github.idleJobs().state.schedule.startHour == 7)
        model.revert()
        #expect(model.schedule.startHour == 7 && !model.hasConflict && !model.hasEdits)
    }

    @Test func idleJobsPaneCanAuthorizeAnUnchangedScheduleForANewAccount() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let listing = #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":false,"visibility":"public","owner":{"id":42}}]}"#
        let job = IdleWorkflow(repository: 1, file: "checks.yml", ref: "main", inputs: [:])
        let schedule = IdleSchedule(enabled: true, workflows: [job])
        let (github, _) = try await actionsHost(at: root, isPrivate: false, listing: listing,
                                                idleJobs: .init(schedule: schedule, accountID: 2), replies: [])
        let host = try coordinator(at: root, github: github)
        defer { await closeAuditLogs(host) }
        let pane = IdleJobsModel(coordinator: .local(host))
        pane.refresh()
        try await waitUntil { pane.report != nil }
        #expect(!pane.hasEdits && pane.canSave)
        let other = IdleJobsModel(coordinator: .local(host))
        other.refresh()
        try await waitUntil { other.canSave }
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(pane.error == nil && !pane.canSave)
        let state = try github.idleJobs().state
        #expect(state.accountID == 1 && state.schedule == schedule)
        other.schedule.quietMinutes = 0
        other.save()
        try await waitUntil { !other.isSaving }
        #expect(other.report?.requiresAuthorization == false && other.error != nil)
        #expect(other.schedule.quietMinutes == 0 && other.hasEdits && !other.hasConflict)
        let entry = try #require(pane.entries.first)
        let status = pane.report?.status
        let noon = try Date("2027-01-01T12:00:00+09:00", strategy: .iso8601)
        await github.checkIdleJobs { noon }
        pane.refresh()
        try await waitUntil { pane.report?.status != status }
        #expect(pane.entries.first?.id == entry.id)
    }

    @Test func idleJobsObserveTheWholePool() throws {
        let start = try Date("2027-01-01T02:00:00+09:00", strategy: .iso8601)
        let schedule = IdleSchedule()
        #expect(!schedule.contains(start.addingTimeInterval(-1)))
        #expect(schedule.contains(start))
        #expect(!schedule.contains(start.addingTimeInterval(6 * 3600)))
        let free = RunnerMacStatus(name: "A", slots: .init(state: .available, available: 1, active: 0, waiting: 0))
        let busy = RunnerMacStatus(name: "B", slots: .init(state: .available, available: 1, active: 1, waiting: 0))
        let queued = RunnerMacStatus(name: "C", slots: .init(state: .busy, waiting: 1))
        let vm = RunnerMacStatus(name: "D", slots: free.slots, publicVM: .init(repositoryID: 1, repository: nil, state: .startingJob))
        #expect(!free.hasIdleJobConflict())
        #expect(!busy.hasIdleJobConflict(native: 1))
        let unreadable = RunnerMacStatus(name: "E", slots: .init(state: .paused))
        for other in [busy, queued, vm, unreadable] {
            #expect(other.hasIdleJobConflict())
        }
        #expect(HostLinkRequest.github(.idleJobs(nil)).requiresAdmin)
    }

    @Test(arguments: [false, true])
    func idleJobsContinueAfterTheQuietPeriod(isPrivate: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let visibility = isPrivate ? "private" : "public"
        let listing = #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":\#(isPrivate),"visibility":"\#(visibility)","owner":{"id":42}}]}"#
        let path = "/repositories/1/actions/workflows/mutations.yml/dispatches"
        let (github, transport) = try await actionsHost(at: root, isPrivate: isPrivate, listing: listing, replies: [
            .init(path: path, body: #"{"workflow_run_id":200}"#),
            .init(path: "/repositories/1/actions/runs/200", body: #"{"status":"in_progress"}"#),
            .init(path: "/repositories/1/actions/runs/200", body: #"{"status":"completed","conclusion":"success"}"#),
            .init(path: path, body: "{}")
        ])
        let host = try coordinator(at: root, github: github)
        defer { await closeAuditLogs(host) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage())
        try await host.pool.configure(maximumConcurrentJobs: 1)
        host.hostState = .running
        let slots = await host.readRunnerSlots()
        try #require(slots.active == 0 && slots.waiting == 0)
        if isPrivate {
            #expect(github.idleQueuesReady)
            let controls = PublicRunnerControls(installation: host.installation)
            host.vmControls = controls
            #expect(!github.idleQueuesReady)
            controls.hostedCount = 0
            #expect(github.idleQueuesReady)
            host.vmControls = nil
        }
        let (intake, _) = try await publicIntake(1, at: root, runners: [], labels: [PublicRunnerStatus.label])
        github.dispatch.open(intake)
        let offer = Task { try await github.dispatch.offer(.init(mac: UUID(), number: 1), pinned: 1) { _ in } }
        defer { offer.cancel(); _ = await offer.result }
        try await waitUntil { github.dispatch.canOfferIdleWork(in: 1) }
        let jobs = ["api", "runtime"].map {
            IdleWorkflow(repository: 1, file: "mutations.yml", ref: "main", inputs: ["profile": $0],
                         runsOn: isPrivate ? [PublicRunnerStatus.label.uppercased()] : nil)
        }
        let repeated = IdleSchedule(workflows: [jobs[0], jobs[0], jobs[1]])
        let next = repeated.next(after: 1) { _ in true }
        #expect(next == 2)
        let edit = IdleJobEdit(login: "owner", schedule: IdleSchedule(enabled: true, startHour: 0, endHour: 24, workflows: jobs))
        _ = try github.idleJobs(edit)
        let start = host.audit.idleActivity.lastWork
        #expect(!github.dispatch.canOfferIdleWork(in: 1, labels: ["ios-simulator-27.3"]))
        intake.acquiredRequests([77, 78])
        let body = #"[{"messageType":"JobCompleted","runnerRequestId":77}]"#
        let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(body.utf8))
        try github.dispatch.receive(events, statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: nil, in: intake)
        #expect(github.dispatch.hasJobDemand())
        #expect(Array(intake.acquired.keys) == [78])
        try github.dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0, totalAcquiredJobs: 0),
                                    pollID: nil, in: intake)
        #expect(!github.dispatch.hasJobDemand())
        try github.dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 1), pollID: UUID(), in: intake)
        await github.checkIdleJobs { start.addingTimeInterval(600) }
        #expect(try github.idleJobs().state.active == nil)
        try github.dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        let quiet = start.addingTimeInterval(600)
        await github.checkIdleJobs { quiet.addingTimeInterval(599) }
        #expect(try github.idleJobs().state.active == nil)
        await github.checkIdleJobs { quiet.addingTimeInterval(600) }
        let record = HostInstallation(homeDirectory: root).hostRoot.appending(path: "github-host.json")
        #expect(try GitHubHostConfiguration.load(from: record).idleJobs?.active?.runID == 200)
        host.audit.record(.init(occurredAt: quiet.addingTimeInterval(610), actor: "system", source: "runner", mac: "remote",
                               category: "dispatch", event: "dispatch.jobStarted", outcome: "running", details: ["githubRunID": "200"]))
        let offered = #"[{"messageType":"JobAvailable","runnerRequestId":90,"workflowRunId":200}]"#
        try github.dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(offered.utf8)),
                                    statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 1), pollID: UUID(), in: intake, acquired: [90])
        #expect(!github.dispatch.hasJobDemand(excluding: 200))
        #expect(github.dispatch.hasJobDemand())
        try github.dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0, totalAcquiredJobs: 0),
                                    pollID: UUID(), in: intake)
        #expect(host.audit.idleActivity.lastWork == quiet)
        try await host.pool.withSlot {
            await github.checkIdleJobs { quiet.addingTimeInterval(615) }
        }
        let afterLocalBuild = await host.readRunnerSlots()
        #expect(afterLocalBuild.lastAdmission != nil)
        #expect(host.audit.idleActivity.lastWork == quiet.addingTimeInterval(615))
        #expect(try github.idleJobs().state.active?.runID == 200)
        host.audit.record(.init(occurredAt: quiet.addingTimeInterval(620), actor: "developer", source: "client", mac: "other",
                               category: "submission", event: "submission.finished", outcome: "success"))
        await github.checkIdleJobs { quiet.addingTimeInterval(630) }
        await github.checkIdleJobs { quiet.addingTimeInterval(1219) }
        #expect(try github.idleJobs().state.active == nil)
        await github.checkIdleJobs { quiet.addingTimeInterval(1220) }
        let pending = try #require(try github.idleJobs().state.active)
        #expect(pending.workflow == jobs[1])
        #expect(pending.runID == nil)
        await github.checkIdleJobs { quiet.addingTimeInterval(2000) }
        #expect(try GitHubHostConfiguration.load(from: record).idleJobs?.active == pending)
        var revised = try #require(edit.schedule)
        revised.workflows.reverse()
        let replacement = try github.idleJobs(.init(login: "owner", schedule: revised))
        #expect(replacement.state.active?.index == nil)
        #expect(throws: HostSettingsError.self) {
            _ = try github.idleJobs(.init(login: "owner", schedule: edit.schedule, original: edit.schedule))
        }
        let cleared = try github.idleJobs(.init(login: "owner", schedule: nil, acknowledge: pending.id))
        #expect(cleared.state.schedule == revised)
        #expect(cleared.state.active == nil)
        github.dispatch.close(intake)
        #expect(!github.idleQueuesReady)
        let posts = await transport.requests.filter { $0.httpMethod == "POST" }
        #expect(posts.count == 2)
        #expect(try posts.map { try JSONDecoder().decode(IdleInputs.self, from: #require($0.httpBody)).inputs["profile"] } == ["api", "runtime"])
    }

    private struct IdleInputs: Decodable { let inputs: [String: String] }

    @Test func onlyOverlappingLookupsShareTheRunCheck() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let listing = #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":false,"visibility":"public","owner":{"id":42}}]}"#
        let path = "/repositories/1"
        let run = GitHubTestTransport.Reply(path: path + "/actions/runs/8", body: #"{"id":8,"event":"pull_request","head_sha":"current"}"#)
        let (github, _) = try await actionsHost(at: root, isPrivate: false, listing: listing, replies: [
            run, .init(path: path, body: #"{"id":1,"visibility":"public","owner":{"id":42},"default_branch":"main"}"#),
            run, .init(path: path, body: #"{"id":1,"visibility":"private","owner":{"id":42},"default_branch":"main"}"#),
        ])
        let scope = CompilerScope(repository: 1, owner: 42, isPublic: true)
        let first = CompilerJobID(run: 8, runner: 11, name: "vm-1")
        let second = CompilerJobID(run: 8, runner: 12, name: "vm-2")
        let a = Task.immediate { try await github.compilerAccess(first, in: scope, completed: false) }
        let b = Task.immediate { try await github.compilerAccess(second, in: scope, completed: false) }
        a.cancel()
        await #expect(throws: CancellationError.self) { try await a.value }
        #expect(try await b.value == .read)
        #expect(try await github.compilerAccess(first, in: scope, completed: false) == .denied)
    }

    @Test func cancellingTheLastCompilerLookupStopsTheGitHubCheck() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let listing = #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":false,"visibility":"public","owner":{"id":42}}]}"#
        let (pending, release) = AsyncStream<Void>.makeStream()
        let (started, signal) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let (github, _) = try await actionsHost(at: root, isPrivate: false, listing: listing, replies: [
            .init(path: "/repositories/1/actions/runs/8", body: #"{"id":8,"event":"pull_request","head_sha":"current"}"#, beforeReply: {
                signal.finish()
                for await _ in pending {}
            })
        ])
        let scope = CompilerScope(repository: 1, owner: 42, isPublic: true)
        let task = Task { try await github.compilerAccess(.init(run: 8, runner: 11, name: "vm"), in: scope, completed: false) }
        for await _ in started {}
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aDeveloperCanReadPublishedCompilerResultsWithoutContributing() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let listing = #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":true,"visibility":"private","owner":{"id":42}}]}"#
        let (github, _) = try await actionsHost(at: root, listing: listing, replies: [])
        let host = try coordinator(at: root, github: github)
        defer { await closeAuditLogs(host) }
        let storage = try host.installation.initializeStorage(at: root.appending(component: "Storage"))
        host.storageDidBecomeAvailable(storage)
        let scope = CompilerScope(repository: 1, owner: 42, isPublic: false)
        let store = CompilerStore(storage: storage) { _ in CacheVolume(available: 30_000_000_000, total: 100_000_000_000) }
        var object = CompilerObject()
        object.blob.data = Data("output".utf8)
        let bytes = try object.serializedData()
        let key = CacheKey(.object, hashing: bytes)
        try await store.commit([key: bytes], expecting: [key], in: scope)
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await HostPairingTests().pair(client, with: host.management)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        let endpoint = try local(host.management.ports[shown.id])
        let reader = try await LocalCompilerConnection.connect("owner/project1", to: shown, at: endpoint)
        #expect(try await reader.read(key) == bytes)
        await #expect(throws: HostSettingsError.self) {
            try await LocalCompilerConnection.connect("owner/other", to: shown, at: endpoint)
        }
        let job = CompilerJobID(run: 8, runner: 11, name: "vm")
        for request in [CompilerRequest.open(repository: 1, isPublic: false, job: job), .offer(scope, []), .upload(key, .init(bytes))] {
            let reply = try await HostLink.send(.compilerCache(request), to: endpoint, key: shown.pairing.symmetricKey,
                                                identity: shown.id.uuidString)
            guard case .refused = reply else { Issue.record("The client could submit a compiler result."); return }
        }
        await host.management.shutDown()
    }

    @Test(arguments: [(false, "success"), (true, "success"), (true, "failure")])
    func aSmallCompilerUpdateReachesTheCoordinatorAfterOneJob(pending: Bool, conclusion: String) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let listing = #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":false,"visibility":"public","owner":{"id":42}}]}"#
        let path = "/repositories/1"
        let grant: [GitHubTestTransport.Reply] = [
            .init(path: path + "/actions/runs/8",
                  body: #"{"id":8,"run_attempt":1,"event":"push","head_repository":{"id":1},"head_branch":"main","head_sha":"current"}"#),
            .init(path: path, body: #"{"id":1,"visibility":"public","owner":{"id":42},"default_branch":"main"}"#),
            .init(path: path + "/branches/main", body: #"{"name":"main","protected":true,"commit":{"sha":"current"}}"#),
            .init(path: path + "/git/matching-refs/tags/main", body: "[]")
        ]
        let jobs = path + "/actions/runs/8/jobs"
        var replies = grant + grant
        if pending {
            replies.append(.init(path: jobs, body: #"{"jobs":[{"runner_id":11,"runner_name":"vm","status":"in_progress"}]}"#))
            replies += grant
        }
        let completed = GitHubTestTransport.Reply(path: jobs,
            body: #"{"jobs":[{"runner_id":11,"runner_name":"vm","status":"completed","conclusion":"\#(conclusion)"}]}"#)
        replies.append(completed)
        if !pending { replies += grant + [completed] }
        let (github, _) = try await actionsHost(at: root, isPrivate: false, listing: listing, replies: replies)
        let host = try coordinator(at: root, github: github)
        defer { await closeAuditLogs(host) }
        defer { withExtendedLifetime(host) {} }
        let cache = host.sharedCompilerCache
        cache.attach(try host.installation.initializeStorage(at: root.appending(path: "Storage"))) { _ in
            CacheVolume(available: 30_000_000_000, total: 100_000_000_000)
        }
        let job = CompilerJobID(run: 8, runner: 11, name: "vm")
        let session = try #require(await cache.open(repository: 1, isPublic: true, job: job))
        try #require(await session.acceptsWrites)
        let key = CacheKey(.action, hashing: Data("inputs".utf8))
        var output = CompilerActionResult()
        output.primary.embedded = Data("result".utf8)
        var action = CompilerActionValue()
        action.entries = ["value": try output.serializedData()]
        let value = try action.serializedData()
        _ = await session.handle(.stage(key, value))
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            await session.finish()
            if pending {
                let refresh = Duration.seconds(GitHubHostSettings.runningJobRefreshSeconds)
                try await clock.waitForTimer(after: refresh)
                #expect(try await host.updateStatus().pending["compilerCacheContributions"] == 1)
                clock.advance(by: refresh)
            }
            await cache.upload?.value
            #expect(try await host.updateStatus().pending["compilerCacheContributions"] == 0)
        }
        let reader = try #require(await cache.open(repository: 1, isPublic: true, job: nil))
        #expect(await reader.handle(.read(key)) == (conclusion == "success" ? value : nil))
        if !pending {
            let other = CacheKey(.action, hashing: Data("other".utf8))
            let scope = CompilerScope(repository: 1, owner: 42, isPublic: true)
            await #expect(throws: HostLinkError.rejected) {
                try await cache.respond(to: .offer(scope, [.init(job: job, keys: [other])]),
                                        paired: { true }, ownsRunner: { _, _ in true }, reply: { _ in }) {
                    #expect(try await host.updateStatus().pending["compilerCacheContributions"] == 1)
                    try await github.setCacheBranch("release", repository: 1, login: "owner")
                    return .compilerCache(.upload(other, CompilerPayload(value)))
                }
            }
            #expect(await reader.handle(.read(other)) == nil)
        }
    }

    @Test func dedicatedVMAndNativeJobsShareOnlyTheirRepositoryCache() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = PairedMac(pairing: HostPairing(id: UUID(), name: "VM host", key: Data(count: 32)), hostID: UUID())
        let slot = GitHubJobDispatch.Slot(mac: mac.id, number: 1)
        let listing = #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":true,"visibility":"private","owner":{"id":42}}]}"#
        let path = "/repositories/1"
        let grant: [GitHubTestTransport.Reply] = [
            .init(path: path + "/actions/runs/8", body: #"{"id":8,"run_attempt":1,"event":"push","head_repository":{"id":1},"head_branch":"main","head_sha":"current"}"#),
            .init(path: path, body: #"{"id":1,"visibility":"private","owner":{"id":42},"default_branch":"main"}"#),
            .init(path: path + "/branches/main", body: #"{"name":"main","protected":false,"commit":{"sha":"current"}}"#),
            .init(path: path + "/git/matching-refs/tags/main", body: "[]")
        ]
        let completed = GitHubTestTransport.Reply(path: path + "/actions/runs/8/jobs", body: #"""
            {"jobs":[{"runner_id":11,"runner_name":"simulator","status":"completed","conclusion":"success"},
                     {"runner_id":12,"runner_name":"\#(slot.name)","status":"completed","conclusion":"success"}]}
            """#)
        let replies = grant + grant + [completed] + grant + grant + [completed]
        let (github, _) = try await actionsHost(at: root, listing: listing, replies: replies)
        let host = try coordinator(at: root, github: github, peers: [mac])
        defer { await closeAuditLogs(host) }
        let cache = host.sharedCompilerCache
        cache.attach(try host.installation.initializeStorage(at: root.appending(path: "Storage"))) { _ in
            CacheVolume(available: 30_000_000_000, total: 100_000_000_000)
        }
        let scope = CompilerScope(repository: 1, owner: 42, isPublic: false)
        let native = try #require(await cache.open(repository: 1, isPublic: false, job: .init(run: 8, runner: 11, name: "simulator")))
        let key = CacheKey(.action, hashing: Data("simulator inputs".utf8))
        var output = CompilerActionResult()
        output.primary.embedded = Data("result".utf8)
        var action = CompilerActionValue()
        action.entries = ["value": try output.serializedData()]
        let value = try action.serializedData()
        _ = await native.handle(.stage(key, value))
        await native.finish()
        await cache.upload?.value

        let peers = host.managedMacs
        let probe = CompilerRequest.open(repository: 1, isPublic: false, job: nil)
        #expect(!peers.allowsCompilerCache(probe, from: mac.pairing))
        let (intake, _) = try await publicIntake(1, at: root, runners: [12], assigned: 1, after: [
            .init(path: "/_apis/runtime/runnerscalesets/1", body: #"{"statistics":{"totalAssignedJobs":0}}"#)
        ])
        try github.dispatch.restore(in: root)
        github.dispatch.open(.init(set: intake.set, trace: intake.trace, privateVM: true) {
            .init(ownerID: 42, policy: nil)
        })
        let assigned = try await github.dispatch.offer(slot, pinned: nil) { _ in
            let interrupted = GitHubJobDispatch()
            try interrupted.restore(in: root)
            #expect(!interrupted.servesPrivateCache(scope, on: mac.id))
        }
        let job = CompilerJobID(run: 8, runner: assigned.runnerID, name: slot.name)
        #expect(peers.allowsCompilerCache(probe, from: mac.pairing))
        #expect(!peers.allowsCompilerCache(.openClient("owner/Project1"), from: mac.pairing))
        #expect(!peers.allowsCompilerCache(.read(.init(repository: 2, owner: 42, isPublic: false), key), from: mac.pairing))
        #expect(!peers.allowsCompilerCache(.read(.init(repository: 1, owner: 43, isPublic: false), key), from: mac.pairing))
        let restored = GitHubJobDispatch()
        try restored.restore(in: root)
        #expect(restored.servesPrivateCache(scope, on: mac.id, job: job))
        #expect(!restored.servesPrivateCache(scope, on: UUID()))
        try await peers.answerPackageRequest(.compilerCache(.open(repository: 1, isPublic: false, job: job)), from: mac.pairing,
            reply: { guard case .compilerCache(.available(scope, true)) = $0 else { throw HostLinkError.unexpectedReply } },
            next: { throw CancellationError() })
        try await peers.answerPackageRequest(.compilerCache(.read(scope, key)), from: mac.pairing, reply: {
            guard case .compilerCache(.data(let payload)) = $0 else { throw HostLinkError.unexpectedReply }
            #expect(payload?.bytes == value)
        }, next: { throw CancellationError() })
        try await github.dispatch.finish(slot, id: assigned.id, error: nil)
        #expect(!peers.allowsCompilerCache(.read(scope, key), from: mac.pairing))

        let other = CacheKey(.action, hashing: Data("VM inputs".utf8))
        let offer = CompilerRequest.offer(scope, [.init(job: job, keys: [other])])
        try await peers.answerPackageRequest(.compilerCache(offer), from: mac.pairing, reply: { reply in
            switch reply {
            case .compilerCache(.missing(let keys)): #expect(keys == [other])
            case .completed: break
            default: throw HostLinkError.unexpectedReply
            }
        }, next: { .compilerCache(.upload(other, CompilerPayload(value))) })
        let reader = try #require(await cache.open(repository: 1, isPublic: false, job: nil))
        #expect(await reader.handle(.read(other)) == value)
    }

    @Test(arguments: [true, false])
    func compilerOutputsWaitForTheExactPullRequestHeadToMerge(isPrivate: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let visibility = isPrivate ? "private" : "public"
        let target = isPrivate ? "dév" : "trunk"
        let listing = #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":\#(isPrivate),"visibility":"\#(visibility)","owner":{"id":42}}]}"#
        let path = "/repositories/1"
        let refs = #"""
            "number":5,"base":{"repo":{"id":1,"default_branch":"trunk"},"sha":"initial","ref":"\#(target)"},
            "head":{"repo":{"id":9},"sha":"current","ref":"work"}
            """#
        func grant(_ attempt: Int? = nil, merged: Bool = false) -> [GitHubTestTransport.Reply] {
            let linked = merged || (!isPrivate && attempt == nil) ? "[]" : "[{\(refs)}]"
            return [.init(path: path + "/actions/runs/8" + (attempt.map { "/attempts/\($0)" } ?? ""), body: #"""
                {"id":8,"run_attempt":\#(attempt ?? (isPrivate ? 1 : 2)),"event":"pull_request","head_repository":{"id":9},
                 "head_branch":"work","head_sha":"current","pull_requests":\#(linked),"status":"completed","conclusion":"success"}
                """#),
             .init(path: path, body: #"{"id":1,"visibility":"\#(visibility)","owner":{"id":42},"default_branch":"trunk"}"#)]
        }
        let open = #"{\#(refs),"state":"open","merged_at":null}"#
        let merged = #"{\#(refs),"state":"closed","merged_at":"2026-01-01T01:00:00Z"}"#
        let pull = path + "/pulls/5"
        var replies: [GitHubTestTransport.Reply] = []
        for runner in [11, 12] {
            replies += grant() + grant()
            replies.append(.init(path: path + "/actions/runs/8/jobs", body: #"""
                {"jobs":[{"runner_id":\#(runner),"run_attempt":1,"runner_name":"runner","status":"completed","conclusion":"success"}]}
                """#))
            if !isPrivate { replies.append(try #require(grant(1).first)) }
        }
        replies += [
            .init(path: pull, body: "{}", status: 503),
            .init(path: pull, body: open, headers: ["ETag": "open"]),
            try #require(grant(1).first),
            .init(path: pull, body: "", status: 304),
            .init(path: pull, body: merged)
        ]
        let verified = grant(1, merged: true) + [
            .init(path: path + "/branches/" + target, body: #"{"name":"\#(target)","protected":true,"commit":{"sha":"later"}}"#)
        ]
        let events = path + "/issues/5/events"
        if isPrivate {
            replies += verified + [.init(path: events, body: "[]"), .init(path: pull, body: merged)]
        }
        replies += verified + [
            .init(path: events, body: #"[{"event":"referenced","commit_id":"later"}]"#, headers: ["Link": "<next>; rel=\"next\""]),
            .init(path: events, body: #"[{"event":"merged","commit_id":"accepted"}]"#),
            .init(path: path + "/compare/accepted...later", body: #"{"status":"ahead"}"#),
            .init(path: pull, body: "{}", status: isPrivate ? 403 : 404),
            .init(path: pull, body: open, headers: ["ETag": "still-open"]),
            .init(path: path + "/actions/runs/9/attempts/1", body: #"""
                {"id":9,"event":"pull_request","head_sha":"current","run_attempt":1,"status":"in_progress"}
                """#, headers: ["ETag": "active"]),
            .init(path: pull, body: "", status: 304),
            .init(path: path + "/actions/runs/9/attempts/1", body: #"""
                {"id":9,"event":"pull_request","head_sha":"current","run_attempt":1,"status":"completed","conclusion":"failure"}
                """#)
        ]
        if isPrivate { replies.append(.init(path: pull, body: open)) }
        let clock = ManualClock()
        let (github, transport) = try await actionsHost(at: root, isPrivate: isPrivate, listing: listing, replies: replies, now: { clock.now })
        let host = try coordinator(at: root, github: github)
        defer { await closeAuditLogs(host) }
        if isPrivate {
            guard case .github(let report) = await github.answer(.setCacheBranch(repository: 1, login: "owner", branch: target)) else {
                Issue.record("The selected repository did not accept the override.")
                return
            }
            #expect(report.cacheBranches?[1] == target)
        }
        let storage = try host.installation.initializeStorage(at: root.appending(path: "Storage"))
        let cache = host.sharedCompilerCache
        cache.attach(storage) { _ in CacheVolume(available: 40_000_000_000, total: 100_000_000_000) }
        let job = CompilerJobID(run: 8, runner: 11, name: "runner")
        let session = try #require(await cache.open(repository: 1, isPublic: !isPrivate, job: job))
        try #require(await session.acceptsWrites)
        let key = CacheKey(.action, hashing: Data("inputs".utf8))
        var output = CompilerActionResult()
        output.primary.embedded = Data("result".utf8)
        var action = CompilerActionValue()
        action.entries = ["value": try output.serializedData()]
        let value = try action.serializedData()
        _ = await session.handle(.stage(key, value))
        await session.finish()
        await cache.upload?.value

        let second = try #require(await cache.open(repository: 1, isPublic: !isPrivate,
                                                    job: CompilerJobID(run: 8, runner: 12, name: "runner")))
        var object = CompilerObject()
        object.blob.data = Data("unused output".utf8)
        let bytes = try object.serializedData()
        let unused = CacheKey(.object, hashing: bytes)
        action.entries = ["value": unused.digest]
        _ = await second.handle(.stage(unused, bytes))
        _ = await second.handle(.stage(key, try action.serializedData()))
        let fresh = CacheKey(.action, hashing: Data("fresh".utf8))
        _ = await second.handle(.stage(fresh, value))
        await second.finish()
        await cache.upload?.value

        cache.attach(storage) { _ in CacheVolume(available: 40_000_000_000, total: 100_000_000_000) }
        let reader = try #require(await cache.open(repository: 1, isPublic: !isPrivate, job: nil))
        await cache.publishMergedReviews()
        let requests = await transport.requests.count
        await cache.publishMergedReviews()
        #expect(await transport.requests.count == requests)
        clock.advance(by: .seconds(60))
        await cache.publishMergedReviews()
        #expect(await reader.handle(.read(key)) == nil)
        await cache.publishMergedReviews()
        #expect(await reader.handle(.read(key)) == nil)
        #expect(await transport.requests.last?.value(forHTTPHeaderField: "If-None-Match") == "open")
        await cache.publishMergedReviews()
        if isPrivate {
            #expect(await reader.handle(.read(key)) == nil)
            let pending = await transport.requests.count
            await cache.publishMergedReviews()
            #expect(await transport.requests.count == pending)
            clock.advance(by: .seconds(30))
            await cache.publishMergedReviews()
        }
        #expect(await reader.handle(.read(key)) == value)
        #expect(await reader.handle(.read(fresh)) == value)
        #expect(await reader.handle(.read(unused)) == nil)
        let scope = CompilerScope(repository: 1, owner: 42, isPublic: !isPrivate)
        let store = CompilerStore(storage: storage) { _ in CacheVolume(available: 40_000_000_000, total: 100_000_000_000) }
        #expect(try await store.reviews(in: scope).isEmpty)
        let candidate = CompilerReview(run: 9, attempt: 1, number: 5, head: "current", branch: target)
        let other = CacheKey(.action, hashing: Data("other".utf8))
        try await store.commit([other: value], expecting: [other], in: scope, review: candidate)
        await cache.publishMergedReviews()
        #expect(try await store.reviews(in: scope).isEmpty)
        #expect(await reader.handle(.read(other)) == nil)
        try await store.commit([other: value], expecting: [other], in: scope, review: candidate)
        await cache.publishMergedReviews()
        #expect(try await store.reviews(in: scope) == [candidate])
        let waiting = await transport.requests.count
        await cache.publishMergedReviews()
        #expect(await transport.requests.count == waiting)
        clock.advance(by: .seconds(30))
        await cache.publishMergedReviews()
        #expect(await transport.requests.suffix(2).map { $0.value(forHTTPHeaderField: "If-None-Match") } == ["still-open", "active"])
        #expect(try await store.reviews(in: scope).isEmpty)
        #expect(await reader.handle(.read(other)) == nil)
        if isPrivate {
            await #expect(throws: HostSettingsError.self) {
                try await github.setCacheBranch("release//candidate", repository: 1, login: "owner")
            }
            #expect(github.report.cacheBranches?[1] == target)
            let authorized = github.compilerAuthorization(for: 1)
            #expect(authorized())
            try await github.setCacheBranch(nil, repository: 1, login: "owner")
            #expect(!authorized())
            #expect(github.report.cacheBranches?[1] == nil)
            #expect(try await github.compilerAccess(for: candidate, in: scope) == .read)
        }
    }

    @Test func actionsRecordSuccessfulJobsOncePerMac() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = PairedMac(pairing: HostPairing(id: UUID(), name: "Peer", key: Data()), hostID: UUID())
        let path = "/repositories/1/actions/runs"
        let attempt = path + "/42/attempts/2"
        let run = #"{"id":42,"run_attempt":2,"created_at":"2026-01-01T01:00:00Z","path":".github/workflows/ci.yml@main","status":"in_progress"}"#
        let local = "local-ci-0123456789abcdef"
        let first = [
            measuredJob(1, name: "iOS 27 / iPhone", runner: local),
            measuredJob(2, name: "macOS", runner: "peer", seconds: 25),
            measuredJob(3, name: "Duplicate", runner: local),
            measuredJob(4, name: "Failure", runner: local, conclusion: "failure"),
            measuredJob(5, name: "Cancelled", runner: local, conclusion: "cancelled"),
            measuredJob(6, name: "Skipped", runner: local, conclusion: "skipped"),
            measuredJob(7, name: "Unknown", runner: "local-ci-1111111111111111"),
            measuredJob(8, name: "Other repo", runner: "other"),
            #"{"id":9,"name":"Running","status":"in_progress","runner_name":"peer"}"#
        ]
        let listings = [GitHubTestTransport.Reply(path: attempt, body: run)]
        func replies(_ second: String) -> [GitHubTestTransport.Reply] {
            listings + [
                .init(path: attempt + "/jobs", body: #"{"jobs":[\#(first.joined(separator: ","))]}"#, headers: ["Link": "<next>; rel=\"next\""]),
                .init(path: attempt + "/jobs", body: #"{"jobs":[\#(second)]}"#)
            ]
        }
        let queued = #"{"id":10,"name":"Next","status":"queued","labels":["macOS"]}"#
        let dependent = #"{"id":11,"name":"Duplicate","status":"waiting"}"#
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: replies(queued) + replies(queued + "," + dependent), now: { now })
        let host = try coordinator(at: root, github: model, peers: [peer])
        defer { await closeAuditLogs(host) }
        func row(_ name: String, repository: Int = 1) -> RunnerSettingsRow {
            .init(directory: root.appending(path: "local"), name: "bootstrap", state: .listening,
                  configurationError: nil, jobName: name, jobRepositoryID: repository)
        }
        host.runners = [row("peer")]
        host.managedMacs.settings(of: peer.id)?.show(HostSettingsReport(host))
        host.runners = [row(local), row("other", repository: 2)]
        for count in [10, 11] {
            guard case .actionJobs(let jobs, _, _, _, _, _) = await model.actions(in: 1, attempt: .init(run: 42, number: 2))
            else { throw HostLinkError.unexpectedReply }
            #expect(jobs.count == count)
            now = now.advanced(by: .seconds(90))
        }
        #expect(await transport.requests.filter { $0.url?.path == attempt + "/jobs" }.count == 4)
        await host.operations.history.flush()
        let file = host.installation.hostRoot.appending(path: "JobDurations.json")
        let samples = try JSONDecoder().decode([JobDurations.Sample].self, from: Data(contentsOf: file))
        #expect(samples.count == 2)
        let restored = JobDurations(root: host.installation.hostRoot)
        let phone = JobDurations.Job.github(route: .runner, repository: 1, workflow: ".github/workflows/ci.yml", name: "iOS 27 / iPhone")
        let mac = JobDurations.Job.github(route: .runner, repository: 1, workflow: ".github/workflows/ci.yml", name: "macOS")
        #expect(restored.estimates(for: phone).seconds == [host.management.hostID: 12])
        #expect(restored.estimates(for: mac).seconds == [peer.id: 25])
    }

    private func admissionReplies(isPublic: Bool, repositoryID: Int = 1) -> [GitHubTestTransport.Reply] {
        let path = "/repositories/\(repositoryID)"
        return isPublic ? [
            .init(path: path, body: #"{"id":\#(repositoryID),"full_name":"owner/Project\#(repositoryID)","private":false,"visibility":"public"}"#),
            .init(path: path + "/actions/permissions/fork-pr-contributor-approval", body: #"{"approval_policy":"all_external_contributors"}"#)
        ] : [
            .init(path: path, body: #"{"id":\#(repositoryID),"full_name":"owner/Project\#(repositoryID)","private":true,"visibility":"private"}"#),
            .init(path: path + "/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#)
        ]
    }

    @Test(arguments: [false, true])
    func admissionReadsFinishedRunsWithoutWaiting(publicVM: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let admission = admissionReplies(isPublic: publicVM)
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let peer = PairedMac(pairing: HostPairing(id: UUID(), name: "Peer", key: Data()), hostID: UUID())
        let runner = publicVM ? PublicRunnerStatus.listenerName(pairing: peer.id, slot: 2) : "listener"
        let job = measuredJob(1, name: "Build", runner: runner)
        let second = measuredJob(2, name: "Test", runner: PublicRunnerStatus.listenerName(pairing: peer.id, slot: 1))
        let unknown = measuredJob(3, name: "Other", runner: PublicRunnerStatus.listenerName(pairing: UUID(), slot: 1))
        let run = #"{"id":42,"run_attempt":1,"status":"completed","conclusion":"failure","path":".github/workflows/ci.yml","updated_at":"\#(Date.now.ISO8601Format())"}"#
        let (model, transport) = try await actionsHost(at: root, isPrivate: !publicVM, replies: admission + [
            .init(path: path, body: "{}", status: 500, beforeReply: {
                for await _ in pending { break }
            })
        ] + admission + admission + [
            .init(path: path, body: #"{"workflow_runs":[\#(run)]}"#, headers: ["ETag": "runs", "Link": "<next>; rel=\"next\""]),
            .init(path: path + "/42/attempts/1/jobs", body: #"{"jobs":[\#(job),\#(second),\#(unknown)]}"#)
        ] + admission + [
            .init(path: path, body: "", status: 304, headers: [
                "X-RateLimit-Remaining": "500", "X-RateLimit-Limit": "5000",
                "X-RateLimit-Reset": String(Int(Date.now.timeIntervalSince1970) + 600)
            ])
        ] + admission)
        let host = try coordinator(at: root, github: model, peers: [peer])
        defer { await closeAuditLogs(host) }
        host.runners = [.init(directory: root, name: "bootstrap", state: .listening, configurationError: nil,
                              jobName: "listener", jobRepositoryID: 1)]
        func accept() async throws {
            if publicVM {
                _ = try await model.admitVMJob(1, scope: .publicRunners, ownerID: nil)
            } else {
                try await model.acceptNativeJob(1)
            }
        }
        try await accept()
        let blocked = try #require(model.completionTasks[1])
        try await waitUntil { await transport.requests.last?.url?.path == path }
        try await accept()
        #expect(model.completionTasks[1] == blocked)
        release.yield(())
        await blocked.value
        // Retry the failed listing, revalidate it, then keep the remaining quota for admission.
        for count in [2, 3, 3] {
            try await accept()
            await model.completionTasks[1]?.value
            #expect(await transport.requests.filter { $0.url?.path == path }.count == count)
        }
        let requests = await transport.requests.filter { $0.url?.path == path }
        #expect(requests.allSatisfy { $0.url?.query()?.contains("status=completed") == true })
        #expect(requests.allSatisfy { $0.url?.query()?.contains("per_page=30") == true })
        #expect(requests.last?.value(forHTTPHeaderField: "If-None-Match") == "runs")
        await host.operations.history.flush()
        let file = host.installation.hostRoot.appending(path: "JobDurations.json")
        let samples = try JSONDecoder().decode([JobDurations.Sample].self, from: Data(contentsOf: file))
        #expect(samples.count == 2)
        let build = JobDurations.Job.github(route: publicVM ? .publicVM : .runner, repository: 1,
                                            workflow: ".github/workflows/ci.yml", name: "Build")
        let test = JobDurations.Job.github(route: .publicVM, repository: 1, workflow: ".github/workflows/ci.yml", name: "Test")
        #expect(samples.first { $0.job == build }?.mac == (publicVM ? peer.id : host.management.hostID))
        #expect(samples.first { $0.job == test }?.mac == peer.id)
    }

    @Test func admissionsRetryOnlyUnreadAttemptsAndIncludeReruns() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let admission = admissionReplies(isPublic: false)
        let now = Date.now
        func run(_ id: Int, attempt: Int = 1) -> String {
            let updated = now.addingTimeInterval(Double(id - 42)).ISO8601Format()
            return #"{"id":\#(id),"run_attempt":\#(attempt),"path":".github/workflows/ci.yml","updated_at":"\#(updated)"}"#
        }
        func page(_ runs: String...) -> GitHubTestTransport.Reply {
            .init(path: path, body: #"{"workflow_runs":[\#(runs.joined(separator: ","))]}"#)
        }
        let build = measuredJob(1, name: "Build", runner: "listener", seconds: 10)
        let rerun = measuredJob(2, name: "Build", runner: "listener", seconds: 30)
        let test = measuredJob(3, name: "Test", runner: "listener")
        let last = path + "/41/attempts/1/jobs"
        let first: [GitHubTestTransport.Reply] = [page(run(42, attempt: 5), run(41))] + (2...5).reversed().map {
            .init(path: path + "/42/attempts/\($0)/jobs", body: #"{"jobs":[]}"#)
        } + [
            .init(path: path + "/42/attempts/1/jobs", body: #"{"jobs":[\#(build)]}"#),
            .init(path: last, body: "{}", status: 500)
        ]
        // Run 42 leaves the completed list while its next attempt is active.
        let retry: [GitHubTestTransport.Reply] = [
            page(run(41)), .init(path: last, body: #"{"jobs":[]}"#, headers: ["Link": "<next>; rel=\"next\""]),
            .init(path: last, body: #"{"jobs":[\#(test)]}"#)
        ]
        let next: [GitHubTestTransport.Reply] = [
            page(run(42, attempt: 6), run(41)),
            .init(path: path + "/42/attempts/6/jobs", body: #"{"jobs":[\#(rerun)]}"#)
        ]
        let (model, _) = try await actionsHost(at: root, replies: admission + first + admission + retry + admission + next)
        let host = try coordinator(at: root, github: model)
        defer { await closeAuditLogs(host) }
        host.runners = [.init(directory: root, name: "bootstrap", state: .listening, configurationError: nil,
                              jobName: "listener", jobRepositoryID: 1)]
        let durations = host.operations.history.durations
        let buildKey = JobDurations.Job.github(route: .runner, repository: 1, workflow: ".github/workflows/ci.yml", name: "Build")
        let testKey = JobDurations.Job.github(route: .runner, repository: 1, workflow: ".github/workflows/ci.yml", name: "Test")
        for seconds in [10.0, 10.0, 20.0] {
            try await model.acceptNativeJob(1)
            await model.completionTasks[1]?.value
            #expect(durations.estimates(for: buildKey).seconds[host.management.hostID] == seconds)
        }
        #expect(durations.estimates(for: testKey).seconds[host.management.hostID] == 12)
        await host.operations.history.flush()
    }

    private func vmScaleSetLookup(in repositoryID: Int, isPrivate: Bool = false) -> [GitHubTestTransport.Reply] {
        admissionReplies(isPublic: !isPrivate, repositoryID: repositoryID) + [
            .init(path: "/repositories/\(repositoryID)/actions/runners/registration-token", body: #"{"token":"host-only"}"#),
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: "/_apis/runtime/runnerscalesets", body: #"{"value":[]}"#)
        ]
    }

    private func vmSession(_ session: UUID, assigned: Int, repositoryID: Int = 1, isPrivate: Bool = false) -> [GitHubTestTransport.Reply] {
        let sets = "/_apis/runtime/runnerscalesets"
        return vmScaleSetLookup(in: repositoryID, isPrivate: isPrivate) + [
            .init(path: sets, body: #"{"id":73,"labels":[]}"#),
            .init(path: sets + "/73/sessions",
                  body: #"{"sessionId":"\#(session)","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue","statistics":{"totalAssignedJobs":\#(assigned)}}"#)
        ]
    }

    @Test func coordinatorNamesSeparateThreeWorkloadsAndPublicVMs() {
        let id = UUID()
        let names = RunnerWorkload.allCases.map { PublicRunnerStatus.scaleSetName(coordinator: id, workload: $0) }
        #expect(Set(names + [PublicRunnerStatus.scaleSetName(coordinator: id)]).count == 4)
        #expect(names.allSatisfy { $0.count <= 64 && $0.hasSuffix(id.uuidString.lowercased()) })
    }

    @Test func nativeListenerRetainsCommonLabelsAcrossDisconnectAndRestart() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = UUID()
        let sets = "/_apis/runtime/runnerscalesets"
        let (model, transport) = try await actionsHost(at: root, replies: admissionReplies(isPublic: false) + [
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration"}"#),
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[]}"#),
            .init(path: sets, body: #"{"id":73,"labels":[]}"#),
            .init(path: sets + "/73/sessions",
                  body: #"{"sessionId":"\#(session)","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"queue","statistics":{"totalAssignedJobs":0}}"#),
            .init(path: "/queue", body: "", status: 202, beforeReply: { try? await Task.sleep(for: .seconds(90)) }),
            .init(path: sets + "/73/sessions/" + session.uuidString, body: "")
        ])
        let peer = PairedMac(pairing: HostPairing(id: UUID(), name: "Asleep", key: Data()), hostID: UUID())
        let host = try coordinator(at: root, github: model, peers: [peer])
        defer { await closeAuditLogs(host) }
        let jobs = try #require(model.native[.simulator])
        try jobs.restore(in: host.installation.hostRoot)
        let service = UUID()
        let local = host.management.hostID
        let labels: Set<String> = ["xcode-27.3", "ios-simulator-27"]
        _ = try await model.nativePlan(.init(service: service, labels: [.simulator: [1: labels.union(["ios-simulator-27.1", PublicRunnerStatus.label])]]), from: local)
        _ = try await model.nativePlan(.init(service: UUID(), labels: [.simulator: [1: labels.union(["ios-simulator-27.2", PublicRunnerStatus.label])]]), from: peer.id)
        let restarted = GitHubJobDispatch(workload: .simulator)
        let listener = Task { await model.listen(for: restarted, timeline: GitHubJobTimeline(logsDirectory: root)) }
        defer { listener.cancel() }
        try await waitUntil { await transport.requests.last?.url?.path == "/queue" }
        let requests = await transport.requests
        let body = try #require(requests.first { $0.url?.path == sets && $0.httpMethod == "POST" }?.httpBody)
        let definition = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(definition["name"] as? String == PublicRunnerStatus.scaleSetName(coordinator: local, workload: .simulator))
        let sent = try #require(definition["labels"] as? [[String: String]])
        #expect(Set(sent.compactMap { $0["name"] }) == labels.union([RunnerWorkload.simulator.rawValue]))
        #expect(requests.last?.value(forHTTPHeaderField: "X-ScaleSetMaxCapacity") == "0")
        listener.cancel()
        await listener.value
        try restarted.updateLabels([:], for: peer.id)
        #expect(restarted.commonLabels(for: 1, on: [local, peer.id])?.contains("ios-simulator-27.1") == true)
        restarted.unpair(local)
        #expect(restarted.commonLabels(for: 1, on: [local, peer.id]) == nil)
    }

    @Test(arguments: [false, true])
    func nativeListenerDrainsJobsBeforeAddingLabels(initiallyAvailable: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sets = "/_apis/runtime/runnerscalesets"
        let old = #"{"id":1,"labels":[{"name":"macOS","type":"System"},{"name":"xcode-runnerkit-macos","type":"System"}]}"#
        let session = UUID()
        let next = UUID()
        let available = initiallyAvailable ? 1 : 0
        let assigned = 1 - available
        let counts = #"{"totalAssignedJobs":\#(assigned),"totalAvailableJobs":\#(available),"totalAcquiredJobs":0,"totalRunningJobs":0,"totalRegisteredRunners":0}"#
        let empty = #"{"totalAssignedJobs":0,"totalAvailableJobs":0,"totalAcquiredJobs":0,"totalRunningJobs":0,"totalRegisteredRunners":0}"#
        let admission = admissionReplies(isPublic: false)
        let lookup = admission + [
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration"}"#),
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[\#(old)]}"#),
            .init(path: sets + "/1", body: old)
        ]
        let close = sets + "/1/sessions/" + session.uuidString
        let jit = sets + "/1/generatejitconfig"
        var replies = lookup + [
            .init(path: sets + "/1", body: #"{"statistics":\#(counts)}"#),
            .init(path: sets + "/1/sessions", body: #"{"sessionId":"\#(session)","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"old","statistics":\#(counts)}"#)
        ]
        var messages: [GitHubTestTransport.Reply] = []
        if initiallyAvailable {
            messages += [
                .init(path: "/queue", body: #"{"messageId":1,"statistics":\#(counts),"body":"[{\"messageType\":\"JobAvailable\",\"runnerRequestId\":77}]"}"#),
                .init(path: "/queue/1", body: ""),
                .init(path: "/queue", body: #"{"messageId":2,"statistics":{"totalAssignedJobs":1,"totalAvailableJobs":0}}"#),
                .init(path: "/queue/2", body: "")
            ]
            replies.append(.init(path: sets + "/1/acquirejobs", body: #"{"value":[77]}"#))
        }
        let (running, complete) = AsyncStream<Void>.makeStream()
        defer { complete.finish() }
        messages += [
            .init(path: "/queue", body: #"{"messageId":3,"statistics":\#(empty),"body":"[{\"messageType\":\"JobCompleted\",\"runnerId\":9}]"}"#,
                  beforeReply: { for await _ in running { break } }),
            .init(path: "/queue/3", body: "")
        ]
        let queue = GitHubTestTransport(messages)
        replies += admission + [
            .init(path: jit, body: #"{"encodedJITConfig":"one-job","runner":{"id":9}}"#),
            .init(path: "/_apis/distributedtask/pools/0/agents/9", body: ""),
            .init(path: close, body: "")
        ]
        replies += lookup + [
            .init(path: sets + "/1", body: #"{"statistics":\#(empty)}"#),
            .init(path: sets + "/1", body: "", status: 204),
            .init(path: sets, body: #"{"id":2,"labels":[{"name":"macOS","type":"System"},{"name":"xcode-runnerkit-macos","type":"System"},{"name":"gpu","type":"System"}]}"#),
            .init(path: sets + "/2/sessions", body: #"{"sessionId":"\#(next)","messageQueueUrl":"https://example.com/queue","messageQueueAccessToken":"new","statistics":\#(empty)}"#),
            .init(path: sets + "/2/sessions/" + next.uuidString, body: "")
        ]
        let (events, observed) = AsyncStream<String>.makeStream()
        var paths = events.makeAsyncIterator()
        let (model, transport) = try await actionsHost(at: root, replies: replies, poll: { request in
            if request.url?.query?.contains("lastMessageId=3") == true || request.value(forHTTPHeaderField: "Authorization") == "Bearer new" {
                try await Task.sleep(for: .seconds(90))
                throw URLError(.timedOut)
            }
            return try await queue.send(request)
        }, didRequest: { request in
            if let path = request.url?.path, [jit, close, "/queue/3", sets + "/2/sessions"].contains(path) {
                observed.yield(path)
            }
        })
        let management = HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false)
        model.management = management
        let jobs = try #require(model.native[.macOS])
        let slot = GitHubJobDispatch.Slot(mac: management.hostID, number: 0)
        let offer = NativeOffer(service: UUID(), workload: .macOS, number: 0, repositories: [1])
        _ = try await model.nativePlan(.init(service: offer.service, labels: [.macOS: [1: ["macos", "gpu"]]]), from: slot.mac)
        async let waiting = jobs.offer(slot, pinned: nil, native: offer, prepare: { _ in
            .init(name: "runner", workFolder: "_work")
        }) { _ in }
        try await waitForObservation { jobs.capacity(for: 1) == 1 }
        let clock = ManualClock()
        let listener = Task {
            await HostLink.$clock.withValue(clock) {
                await model.listen(for: jobs, timeline: GitHubJobTimeline(logsDirectory: root))
            }
        }
        defer { listener.cancel() }
        try #require(await paths.next() == jit)
        let job = try await waiting
        #expect(job.runnerID == 9)
        complete.finish()
        try #require(await paths.next() == "/queue/3")
        #expect(await queue.requests.first?.value(forHTTPHeaderField: "X-ScaleSetMaxCapacity") == "1")
        #expect(jobs.plan([], for: slot.mac).listening == [1])
        try await jobs.finish(slot, id: job.id, error: nil)
        try #require(await paths.next() == close)
        try await clock.waitForTimer(after: PairedMacs.settingsInterval)
        clock.advance(by: PairedMacs.settingsInterval)
        try #require(await paths.next() == sets + "/2/sessions")
        listener.cancel()
        await listener.value
        let requests = await transport.requests
        #expect(requests.filter { $0.url?.path == sets + "/1" }.map(\.httpMethod) == ["PATCH", "GET", "PATCH", "GET", "DELETE"])
        let body = try #require(requests.first { $0.url?.path == sets && $0.httpMethod == "POST" }?.httpBody)
        let definition = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let labels = try #require(definition["labels"] as? [[String: String]])
        #expect(Set(labels.compactMap { $0["name"] }) == ["macos", "gpu", RunnerWorkload.macOS.rawValue])
    }

    @Test func nativeListenerErrorReachesHostStatusWithoutLocalRunnerFolders() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = PairedMac(pairing: HostPairing(id: UUID(), name: "Runner", key: Data()), hostID: UUID())
        let (model, _) = try await actionsHost(at: root, replies: [
            .init(path: "/repositories/1", body: #"{"message":"Access denied"}"#, status: 403)
        ])
        let host = try coordinator(at: root, github: model, peers: [peer])
        defer { await closeAuditLogs(host) }
        let report = NativeReport(service: UUID(), labels: [.checks: [1: ["xcode-27.3"]]])
        _ = try await model.nativePlan(report, from: peer.id)
        let jobs = try #require(model.native[.checks])
        let listener = Task { await model.listen(for: jobs, timeline: GitHubJobTimeline(logsDirectory: root)) }
        defer { listener.cancel() }
        try await waitUntil { jobs.errors[1] != nil }
        let plan = try await model.nativePlan(report, from: peer.id)
        let error = try #require(plan.errors[.checks]?[1])
        #expect(error.contains("Access denied"))
        let data = try JSONEncoder().encode(HostControl.Status.Output(HostSettingsReport(host)))
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let errors = fields["nativeListenerErrors"] as? [String: [String: String]]
        #expect(errors == [RunnerWorkload.checks.rawValue: ["1": error]])
        listener.cancel()
        await listener.value
    }

    @Test func nativeRestartRetiresAnUnpairedRunnerBeforeItsDeselectedScaleSet() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = "/repos/owner/Project1/actions/runners/9"
        let sets = "/_apis/runtime/runnerscalesets"
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: runner, body: "", status: 204),
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"cleanup"}"#),
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[{"id":73,"labels":[]}]}"#),
            .init(path: sets + "/73", body: "", status: 204)
        ])
        let host = try coordinator(at: root, github: model)
        defer { await closeAuditLogs(host) }
        let jobs = GitHubJobDispatch(workload: .macOS)
        try jobs.restore(in: host.installation.hostRoot)
        let name = PublicRunnerStatus.scaleSetName(coordinator: host.management.hostID, workload: .macOS)
        try jobs.updateScaleSetRegistration(for: 1, name: name)
        let (intake, _) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        jobs.open(intake)
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 0)
        try jobs.updateLabels([1: []], for: slot.mac)
        let offer = NativeOffer(service: UUID(), workload: .macOS, number: 0, repositories: [1])
        _ = try await jobs.offer(slot, pinned: nil, native: offer, prepare: { _ in .init(name: "runner", workFolder: "_work") }) { _ in }
        jobs.close(intake)
        try model.saveSelection([])
        let restarted = try #require(model.native[.macOS])
        let listener = Task { await model.listen(for: restarted, timeline: GitHubJobTimeline(logsDirectory: root)) }
        defer { listener.cancel() }
        try await waitUntil { await transport.requests.count > 2 }
        let first = await transport.requests[2]
        if first.url?.path == runner { try await waitUntil { restarted.idleScaleSets.isEmpty } }
        listener.cancel()
        await listener.value
        let removed = await transport.requests.filter { $0.httpMethod == "DELETE" }
        #expect(removed.map { $0.url?.path } == [runner, sets + "/73"])
    }

    @Test func privateVMUsesItsOwnLabelAndRechecksPrivateForkPolicyAtDispatch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = UUID()
        let sets = "/_apis/runtime/runnerscalesets"
        let replies = vmSession(session, assigned: 1, isPrivate: true) + [
            .init(path: sets + "/73/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":9}}"#),
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"new/Project1","private":true,"visibility":"private","owner":{"id":43}}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/_apis/distributedtask/pools/0/agents/9", body: ""),
            .init(path: sets + "/73", body: #"{"statistics":{"totalAssignedJobs":0}}"#),
            .init(path: sets + "/73/sessions/" + session.uuidString, body: "")
        ]
        let listing = #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":true,"visibility":"private","owner":{"id":42}}]}"#
        let (model, transport) = try await actionsHost(at: root, listing: listing, replies: replies, poll: { _ in
            try await Task.sleep(for: .seconds(90))
            throw URLError(.timedOut)
        })
        let management = HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false)
        model.management = management
        let native = try model.signingRepository(1, publicVM: false)
        #expect(try model.signingRepository(1, publicVM: true) == native)
        let listener = Task { await model.listen(for: model.dispatch, timeline: GitHubJobTimeline(logsDirectory: root)) }
        defer { listener.cancel() }
        let legacy = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let old = Task {
            try await model.dispatch.offer(legacy, pinned: nil, supportsPrivateVM: false) { _ in
                Issue.record("A public-only VM received a private job.")
            }
        }
        defer { old.cancel(); _ = await old.result }
        try await waitUntil { model.publicPlan(for: legacy.mac).readySlots == [legacy.number] }
        #expect(model.idleQueuesReady)
        #expect(model.publicPlan(for: legacy.mac).listening.isEmpty)
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let job = try await model.dispatch.offer(slot, pinned: nil) { _ in }
        #expect(job.privateVM == true && job.repositoryID == 1 && job.jit == "one-job")
        #expect(model.dispatch.servesPrivateCache(.init(repository: 1, owner: 43, isPublic: false), on: slot.mac))
        #expect(!model.dispatch.servesPrivateCache(.init(repository: 1, owner: 42, isPublic: false), on: slot.mac))
        let body = try #require(await transport.requests.first { $0.url?.path == sets && $0.httpMethod == "POST" }?.httpBody)
        let definition = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let labels = try #require(definition["labels"] as? [[String: String]])
        #expect(labels.compactMap { $0["name"] } == [PublicRunnerStatus.label])
        try await model.dispatch.finish(slot, id: job.id, error: nil)
        listener.cancel()
        await listener.value
        #expect(await transport.requests.last?.httpMethod == "DELETE")
    }

    @Test func coordinatorsListenToTheSamePublicRepositoryWithDistinctNames() async throws {
        let first = try await publicListenerName()
        let second = try await publicListenerName()
        #expect(first != second)
    }

    private func publicListenerName() async throws -> String {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sets = "/_apis/runtime/runnerscalesets"
        let session = UUID()
        let (model, transport) = try await actionsHost(at: root, isPrivate: false, replies: vmSession(session, assigned: 0) + [
            .init(path: "/queue", body: "", status: 202, beforeReply: { try? await Task.sleep(for: .seconds(60)) }),
            .init(path: sets + "/73/sessions/" + session.uuidString, body: "")
        ])
        let store = MemorySecretStore()
        let management = HostManagement(store: store, name: "Coordinator", advertises: false)
        model.management = management
        let listener = Task { await model.listen(for: model.dispatch, timeline: GitHubJobTimeline(logsDirectory: root)) }
        defer { listener.cancel() }
        try await waitUntil { await transport.requests.last?.url?.path == "/queue" }
        let requests = await transport.requests
        let definitions = requests.filter { $0.url?.path == sets && $0.httpMethod == "POST" }
        #expect(definitions.count == 1)
        let body = try #require(definitions.first?.httpBody)
        let definition = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let name = try #require(definition["name"] as? String)
        #expect(name == "xhr-public-manager-\(management.hostID.uuidString.lowercased())")
        let installation = HostInstallation(homeDirectory: root)
        #expect(FileManager.default.fileExists(atPath: installation.hostRoot.appending(path: "\(name)-1.json").path))
        let labels = try #require(definition["labels"] as? [[String: String]])
        #expect(Set(labels.compactMap { $0["name"] }) == ["self-hosted", "macOS", "ARM64", PublicRunnerStatus.label])
        #expect(requests.last?.value(forHTTPHeaderField: "X-ScaleSetMaxCapacity") == "0")
        #expect(model.publicPlan(for: UUID()).listening == [1])
        listener.cancel()
        await listener.value
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        #expect(model.publicPlan(for: UUID()).listening.isEmpty)
        let restarted = HostManagement(store: store, name: "Coordinator", advertises: false)
        #expect(restarted.hostID == management.hostID)
        return name
    }

    @Test func publicRepositoriesShareAShortCoordinatorNameButKeepSeparateSessions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sets = "/_apis/runtime/runnerscalesets"
        let first = UUID()
        let second = UUID()
        let id = Int.max
        let replies = vmSession(first, assigned: 0) + vmSession(second, assigned: 0, repositoryID: id) + [
            .init(path: sets + "/73/sessions/" + second.uuidString, body: ""),
            .init(path: "/repositories/\(id)/actions/runners/registration-token", body: #"{"token":"cleanup"}"#),
            .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
            .init(path: sets, body: #"{"value":[{"id":73,"labels":[]}]}"#),
            .init(path: sets + "/73", body: "", status: 204),
            .init(path: sets + "/73/sessions/" + first.uuidString, body: "")
        ]
        let (model, transport) = try await actionsHost(at: root, repositoryIDs: [1, id], isPrivate: false, replies: replies, poll: { _ in
            try await Task.sleep(for: .seconds(90))
            throw URLError(.timedOut)
        })
        let host = try coordinator(at: root, github: model)
        defer { await closeAuditLogs(host) }
        let timeline = GitHubJobTimeline(logsDirectory: root)
        try model.saveSelection([1])
        let listener = Task { await model.listen(for: model.dispatch, timeline: timeline) }
        defer { listener.cancel() }
        try await waitUntil { model.publicPlan(for: UUID()).listening == [1] }
        try model.saveSelection([1, id])
        try await waitUntil { model.publicPlan(for: UUID()).listening == [1, id] }

        let name = "xhr-public-manager-\(host.management.hostID.uuidString.lowercased())"
        let requests = await transport.requests
        for (path, field) in [(sets, "name"), (sets + "/73/sessions", "ownerName")] {
            let posts = requests.filter { $0.url?.path == path && $0.httpMethod == "POST" }
            let names = try posts.map { request in
                let body = try #require(request.httpBody)
                let definition = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                return try #require(definition[field] as? String)
            }
            #expect(names == [name, name])
            // Both fields use the scale set name, which GitHub limits to 64 characters.
            #expect(names.allSatisfy { $0.count <= 64 })
        }
        let directory = host.installation.hostRoot
        func file(_ repository: Int) -> URL { directory.appending(path: "\(name)-\(repository).json") }
        for (repository, session) in [(1, first), (id, second)] {
            let data = try Data(contentsOf: file(repository))
            let saved = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(saved["session"] as? String == session.uuidString)
        }
        let saved = GitHubJobDispatch()
        try saved.restore(in: directory)
        #expect(saved.idleScaleSets == [1: name, id: name])
        await timeline.flush()
        let log = try Data(contentsOf: root.appending(path: "github-job-timeline.jsonl"))
        var sessions: [Int: String] = [:]
        for line in log.split(separator: 0x0a) {
            let entry = try #require(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
            guard entry["event"] as? String == "sessionOpened" else { continue }
            let details = try #require(entry["listener"] as? [String: Any])
            #expect(details["name"] as? String == name)
            sessions[try #require(entry["repositoryID"] as? Int)] = details["sessionID"] as? String
        }
        #expect(sessions == [1: first.uuidString, id: second.uuidString])

        try model.saveSelection([1])
        try await waitUntil { model.dispatch.idleScaleSets.count == 1 }
        try saved.restore(in: directory)
        #expect(saved.idleScaleSets == [1: name])
        #expect(FileManager.default.fileExists(atPath: file(1).path))
        #expect(!FileManager.default.fileExists(atPath: file(id).path))
        #expect(model.publicPlan(for: UUID()).listening == [1])
        listener.cancel()
        await listener.value
    }

    @Test(arguments: [true, false])
    func coordinatorReportsOnlyTheScaleSetErrorMessage(hasMessage: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let body = hasMessage
            ? #"{"typeName":"ArgumentException","message":"Invalid scale set name","token":"private","encodedJITConfig":"private-jit"}"#
            : #"{"token":"private","encodedJITConfig":"private-jit"}"#
        let replies = vmScaleSetLookup(in: 1) + [
            .init(path: "/_apis/runtime/runnerscalesets", body: body, status: 400)
        ]
        let (model, _) = try await actionsHost(at: root, isPrivate: false, replies: replies)
        let host = try coordinator(at: root, github: model)
        defer { await closeAuditLogs(host) }
        let listener = Task { await host.github.listen(for: host.github.dispatch, timeline: GitHubJobTimeline(logsDirectory: root)) }
        defer { listener.cancel() }
        try await waitUntil { model.publicPlan(for: UUID()).errors[1] != nil }
        let reason = hasMessage ? "Invalid scale set name" : HTTPURLResponse.localizedString(forStatusCode: 400)
        #expect(model.publicPlan(for: UUID()).errors[1] == "GitHub request failed (HTTP 400): \(reason)")
        listener.cancel()
        await listener.value
    }

    @Test func coordinatorRemovesTheDeselectedScaleSetAfterTheLastGuestAndRetriesAfterRestart() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = UUID()
        let sets = "/_apis/runtime/runnerscalesets"
        let agents = "/_apis/distributedtask/pools/0/agents"
        let close = sets + "/73/sessions/" + session.uuidString
        var replies = vmSession(session, assigned: 2)
        for id in [9, 10] {
            replies.append(.init(path: sets + "/73/generatejitconfig", body: #"{"encodedJITConfig":"one-job","runner":{"id":\#(id)}}"#))
            replies += admissionReplies(isPublic: true)
        }
        replies += [.init(path: close, body: ""), .init(path: agents + "/9", body: ""), .init(path: agents + "/10", body: "")]
        for status in [503, 204] {
            replies += [
                .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"cleanup"}"#),
                .init(path: "/actions/runner-registration", body: #"{"url":"https://example.com","token":"admin"}"#),
                .init(path: sets, body: #"{"value":[{"id":73,"labels":[]}]}"#),
                .init(path: sets + "/73", body: "", status: status)
            ]
        }
        let (model, transport) = try await actionsHost(at: root, isPrivate: false, replies: replies, poll: { _ in
            try await Task.sleep(for: .seconds(90))
            throw URLError(.timedOut)
        })
        let management = HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false)
        model.management = management
        let timeline = GitHubJobTimeline(logsDirectory: root)
        let listener = Task { await model.listen(for: model.dispatch, timeline: timeline) }
        defer { listener.cancel() }
        let first = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let a = try await model.dispatch.offer(first, pinned: nil) { _ in }
        let b = try await model.dispatch.offer(second, pinned: nil) { _ in }
        try model.saveSelection([])
        try await waitUntil { await transport.requests.last?.url?.path == close }
        try await model.dispatch.finish(first, id: a.id, error: nil)
        #expect(await transport.requests.last?.url?.path == agents + "/9")
        try await model.dispatch.finish(second, id: b.id, error: nil)
        try await waitUntil { model.publicPlan(for: second.mac).errors[1] != nil }
        listener.cancel()
        await listener.value

        let installation = HostInstallation(homeDirectory: root)
        let pending = GitHubJobDispatch()
        try pending.restore(in: installation.hostRoot)
        let name = "xhr-public-manager-\(management.hostID.uuidString.lowercased())"
        #expect(pending.idleScaleSets == [1: name])
        let restarted = Task { await model.listen(for: model.dispatch, timeline: timeline) }
        defer { restarted.cancel() }
        try await waitUntil { model.dispatch.idleScaleSets.isEmpty }
        let requests = await transport.requests
        let deletions = requests.filter { $0.httpMethod == "DELETE" }
        #expect(deletions.map { $0.url?.path } == [close, agents + "/9", agents + "/10", sets + "/73", sets + "/73"])
        let lookups = requests.filter { $0.httpMethod == "GET" && $0.url?.path == sets }
        #expect(lookups.count == 3)
        #expect(lookups.allSatisfy { $0.url?.query?.split(separator: "&").contains("name=\(name)") == true })
        restarted.cancel()
        await restarted.value
        let cleaned = GitHubJobDispatch()
        try cleaned.restore(in: installation.hostRoot)
        #expect(cleaned.idleScaleSets.isEmpty)
    }

    @Test func networkPolicyFollowsPublicJobAdmission() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = HostInstallation(homeDirectory: root).hostRoot.appending(path: "PublicVM/Network/1.json")
        let admission: [GitHubTestTransport.Reply] = [
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/Project1","private":false,"visibility":"public","owner":{"id":42}}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-contributor-approval", body: #"{"approval_policy":"all_external_contributors"}"#)
        ]
        let (model, _) = try await actionsHost(at: root, isPrivate: false, replies: Array(repeating: admission, count: 4).flatMap { $0 })
        func accepted() async throws -> VMNetworkPolicy? {
            try await model.admitVMJob(1, scope: .publicRunners, ownerID: 42).policy
        }
        #expect(try await accepted() == nil)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let request = "CONNECT cache.example.org:443 HTTP/1.1"
        try Data(#"{"ownerID":42,"jobs":{"allow":["cache.example.org"]}}"#.utf8).write(to: file)
        #expect(try await VMEgress.destination(request, policy: accepted()) == "cache.example.org")
        try Data(#"{"ownerID":42,"jobs":{"deny":["cache.example.org"]}}"#.utf8).write(to: file)
        #expect(try await VMEgress.destination(request, policy: accepted()) == nil)
        try Data(#"{"ownerID":99,"pypi":true}"#.utf8).write(to: file)
        await #expect(throws: HostSettingsError.self) { _ = try await accepted() }
    }

    @Test(arguments: [true, false])
    func completedActionRefreshesWhenTheListenerReportsAfterGitHub(reports: Bool) async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42"
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path + "/attempts/2", body: #"{"status":"completed","conclusion":"success","run_attempt":2}"#),
            .init(path: path + "/attempts/2/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"completed","runner_id":9,"conclusion":"success"}]}"#),
            .init(path: path + "/artifacts", body: #"{"total_count":0}"#),
            .init(path: path + "/attempts/2/logs", body: "expired", status: 404)
        ], now: { now })
        let slot = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let (intake, _) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        try model.dispatch.restore(in: HostInstallation(homeDirectory: root).hostRoot)
        model.dispatch.open(intake)
        let job = try await model.dispatch.offer(slot, pinned: nil) { _ in }
        let completed = #"[{"messageType":"JobCompleted","runnerId":9}]"#
        try model.dispatch.receive(JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(completed.utf8)),
                                   statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: nil, in: intake)

        let details = ActionDetails()
        await details.watch(attempt: 2) { _ in await model.actions(in: 1, attempt: .init(run: 42, number: 2)) }
        let usage = try #require(CompilationCacheUsage(hits: 4, cacheableTasks: 5))
        var checkedLogs = false
        var disconnected = false
        await details.loadSummary(for: action(42, attempt: 2, conclusion: "success"), sleep: { _ in }) { request in
            if checkedLogs && !disconnected {
                disconnected = true
                throw HostLinkError.timedOut
            }
            if disconnected { #expect(details.summary?.artifacts == 0) }
            guard case .actionSummary(let summary) = await model.actionSummary(in: 1, attempt: request) else {
                throw HostLinkError.unexpectedReply
            }
            switch summary.refresh {
            case .waitingForRunner where !reports:
                now += .seconds(20)
            case .waitingForRunner, .showingLogs:
                if !reports {
                    #expect(summary.logsUnavailable && summary.cacheDescription == "Unavailable")
                    #expect(await transport.requests.last?.url?.path == path + "/attempts/2/logs")
                    if !checkedLogs {
                        checkedLogs = true
                        now += .seconds(30)
                        return summary
                    }
                    #expect(await transport.requests.filter { $0.url?.path.hasSuffix("/logs") == true }.count == 1)
                }
                try await model.dispatch.finish(slot, id: job.id, error: nil, usage: usage)
            case nil: break
            }
            return summary
        }
        #expect(details.summary?.cache == usage)
        #expect(details.summary?.jobCaches?[1] == usage)
    }

    @Test func actionsUseRunnerMeasurementsAfterRestartWithoutDownloadingTheSameJobs() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = HostInstallation(homeDirectory: root).hostRoot
        let history = ActionCacheHistory(root: directory)
        try history.save(#require(CompilationCacheUsage(hits: 0, cacheableTasks: 1)), repository: 1, runner: 9)
        let path = "/repositories/1/actions/runs/42"
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path, body: #"{"status":"completed","conclusion":"failure"}"#),
            .init(path: path + "/jobs", body: #"""
            {"jobs":[
              {"id":1,"name":"Build","status":"completed","runner_id":9,"conclusion":"failure"},
              {"id":2,"name":"Build","status":"completed","runner_id":10,"conclusion":"success"},
              {"id":3,"name":"Skip","status":"completed","conclusion":"skipped"}
            ]}
            """#),
            .init(path: path + "/artifacts", body: #"{"total_count":1}"#),
            .init(path: "/repositories/1/actions/jobs/2/logs", body: "expired", status: 404),
            .init(path: path, body: #"{"status":"completed","conclusion":"failure"}"#),
            .init(path: path + "/jobs", body: #"""
            {"jobs":[
              {"id":1,"name":"Build","status":"completed","runner_id":9,"conclusion":"failure"},
              {"id":2,"name":"Build","status":"completed","runner_id":10,"conclusion":"success"},
              {"id":4,"name":"Retry","status":"completed","conclusion":"failure"}
            ]}
            """#),
            .init(path: path + "/artifacts", body: #"{"total_count":1}"#),
            .init(path: "/repositories/1/actions/jobs/4/logs", body: "expired", status: 404)
        ], now: { now })
        let attempt = ActionAttempt(run: 42, number: nil)
        // The paired Mac can refresh after the coordinator dropped the job listing.
        guard case .actionSummary(let partial) = await model.actionSummary(in: 1, attempt: attempt, refresh: true),
              case .actionJobs(let jobs, _, _, _, _, _) = await model.actions(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(partial.logsUnavailable)
        #expect(partial.cache == CompilationCacheUsage(hits: 0, cacheableTasks: 1))
        #expect(await transport.requests.last?.url?.path == "/repositories/1/actions/jobs/2/logs")
        let count = await transport.requests.count
        // The second listener can finish after GitHub marks the attempt complete.
        try history.save(#require(CompilationCacheUsage(hits: 8, cacheableTasks: 9)), repository: 1, runner: 10)
        guard case .actionSummary(let summary) = await model.actionSummary(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(summary.cache == CompilationCacheUsage(hits: 8, cacheableTasks: 10))
        #expect(summary.jobCaches?[1] == CompilationCacheUsage(hits: 0, cacheableTasks: 1))
        #expect(summary.jobCaches?[2] == CompilationCacheUsage(hits: 8, cacheableTasks: 9))
        #expect(summary.artifacts == 1 && !summary.logsUnavailable)
        #expect(await transport.requests.count == count)
        #expect(await ActionCacheHistory(root: directory).measurements(repository: 2, jobs: jobs).isEmpty)

        now += .seconds(31)
        guard case .actionJobs = await model.actions(in: 1, attempt: attempt),
              case .actionSummary(let rerun) = await model.actionSummary(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(rerun.logsUnavailable)
        #expect(await transport.requests.last?.url?.path == "/repositories/1/actions/jobs/4/logs")
    }

    @Test func workflowSummaryKeepsArtifactCountWhenAttemptLogsAreUnavailable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42"
        let attempt = ActionAttempt(run: 42, number: 2)
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path + "/attempts/2", body: #"{"status":"completed","conclusion":"failure","run_attempt":2}"#),
            .init(path: path + "/attempts/2/jobs", body: #"{"jobs":[]}"#),
            .init(path: path + "/artifacts", body: #"{"total_count":12}"#),
            .init(path: path + "/attempts/2/logs", body: "expired", status: 404),
            .init(path: path + "/artifacts", body: #"{"total_count":11}"#),
            .init(path: path + "/attempts/2/logs", body: "expired", status: 404),
            .init(path: path + "/artifacts", body: "access denied", status: 403)
        ], now: { now })
        guard case .refused = await model.actionSummary(in: 2, attempt: attempt) else { throw HostLinkError.unexpectedReply }
        let details = ActionDetails()
        let run = action(42, attempt: 2, conclusion: "failure")
        await details.watch(attempt: 2) { _ in await model.actions(in: 1, attempt: attempt) }
        await details.loadSummary(for: run) { requested in
            guard case .actionSummary(let summary) = await model.actionSummary(in: 1, attempt: requested) else {
                throw HostLinkError.unexpectedReply
            }
            return summary
        }
        #expect(details.summary == ActionSummary(artifacts: 12, logsUnavailable: true))
        #expect(details.failure == nil && details.jobs?.isEmpty == true)
        #expect(await transport.requests.compactMap { $0.url?.path }.suffix(2) == [path + "/artifacts", path + "/attempts/2/logs"])
        now += .seconds(31)
        guard case .actionSummary(let refreshed) = await model.actionSummary(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(refreshed.artifacts == 11)
        now += .seconds(31)
        guard case .refused = await model.actionSummary(in: 1, attempt: attempt) else { throw HostLinkError.unexpectedReply }
        guard case .refused = await model.actionSummary(in: 1, attempt: attempt) else { throw HostLinkError.unexpectedReply }
        _ = details.listChanged(from: run, to: action(42, attempt: 3))
        #expect(details.summary == nil)
    }

    @Test func actionsUsesTheSavedRepositoryAndSelectedAttempt() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let attempt = path + "/42/attempts/2"
        let jobs = attempt + "/jobs"
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path, body: #"{"workflow_runs":[{"id":42,"name":"CI","run_number":7,"run_attempt":2,"head_sha":"abc123","event":"push","status":"completed","conclusion":"failure","created_at":"2026-01-01T12:00:00Z","html_url":"https://github.com/owner/Project/actions/runs/42"},{"id":41,"run_number":6,"head_sha":"abc","event":"push","status":null,"created_at":"2026-01-01T11:00:00Z","html_url":"https://github.com/owner/Project/actions/runs/41"}]}"#),
            .init(path: attempt, body: #"{"status":"completed","conclusion":"failure"}"#),
            .init(path: jobs, body: #"{"jobs":[{"id":51,"name":"Build","status":"completed","conclusion":"success"}]}"#,
                  headers: ["Link": "<next>; rel=\"next\""]),
            .init(path: jobs, body: #"{"jobs":[{"id":52,"name":"Test","status":"completed","conclusion":"failure","steps":[{"name":"Unit tests","number":1,"status":"completed","conclusion":"failure"}]}]}"#),
            .init(path: path, body: #"{"message":"Forbidden"}"#, status: 403),
            .init(path: path, body: #"{"message":"Bad credentials"}"#, status: 401)
        ], now: { now })
        guard case .refused = await model.actions(in: 2, attempt: nil) else { throw HostLinkError.unexpectedReply }
        let settings = HostSettingsModel(installation: HostInstallation(homeDirectory: root), github: model,
            management: HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false),
            managedMacs: PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false),
            installedXcodes: { [] })
        defer { await closeAuditLogs(settings) }
        let coordinator = try #require(serviceWindow(settings).coordinator)
        let listing = try await coordinator.actions(in: 1, attempt: nil)
        guard case .actionRuns(let runs, _, _) = listing else { throw HostLinkError.unexpectedReply }
        #expect(runs.count == 2)
        #expect(runs.last?.runAttempt == nil)
        let run = try #require(runs.first)
        let source = try #require(ActionsView.Source.selected(in: model.report).first)
        #expect(source.matches(.init(login: source.login, repository: .init(id: 1, fullName: "owner/Renamed"))))
        #expect(!source.matches(.init(login: "other", repository: source.repository)))
        let browser = RunBrowser()
        let watch = Task { await browser.watchActions([source]) { _ in listing } }
        try await waitUntil { !browser.history(in: [source]).rows.isEmpty }
        watch.cancel()
        await watch.value
        let pairing = HostPairing(id: UUID(), name: "Client", key: Data())
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.build)))
        let local = HostRun(operation: operation, client: pairing, requestedAt: run.createdAt.addingTimeInterval(-10))
        browser.show(RunReport(runs: [local]), selectionAtRequest: browser.selection)
        let failed = RunBrowser.ID.github(source.id, 42)
        #expect(browser.history(in: [source]).rows.map(\.id) == [.mac(local.id), failed, .github(source.id, 41)])
        let renamed = ActionsView.Source(login: source.login, repository: .init(id: 1, fullName: "owner/Renamed"))
        guard case .github(let updated) = browser.history(in: [renamed]).rows.first(where: { $0.id == failed }) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(updated.source == renamed)
        browser.filter = .failed
        #expect(browser.history(in: [source]).rows.map(\.id) == [failed])
        browser.filter = .all
        browser.source = .github
        browser.search = "abc123"
        #expect(browser.history(in: [source]).rows.map(\.id) == [failed])
        #expect(browser.history(in: []).rows.isEmpty)
        browser.source = .mac
        browser.search = "Reader"
        #expect(browser.history(in: [source]).rows.map(\.id) == [.mac(local.id)])
        now = now.advanced(by: .seconds(30))
        let selected = ActionAttempt(run: run.id, number: run.runAttempt)
        let detail = try await coordinator.actions(in: 1, attempt: selected)
        guard case .actionJobs(let result, "completed", "failure", nil, let readAt?, _) = detail else { throw HostLinkError.unexpectedReply }
        #expect(result.map(\.name) == ["Build", "Test"])
        #expect(result.last?.steps?.first?.name == "Unit tests")
        #expect(updated.status.state == .failed)
        now = now.advanced(by: .seconds(31))
        let reopened = await model.actions(in: 1, attempt: selected)
        guard case .actionJobs(let cached, "completed", "failure", nil, readAt, _) = reopened else { throw HostLinkError.unexpectedReply }
        #expect(cached.map(\.id) == result.map(\.id))
        #expect(await transport.requests.filter { $0.url?.path.hasPrefix(attempt) == true }.count == 3)
        guard case .refused(let denied) = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(denied.contains("403"))
        #expect(model.account != nil)
        guard case .refused(let signIn) = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(signIn == GitHubError.notSignedIn.localizedDescription)
        #expect(model.account == nil)
        #expect(await transport.requests.filter { $0.url?.path == jobs }.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
        #expect(await transport.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer token")
        await model.shutDown()
    }

    @Test func actionDurationsUseGitHubTimesAndAdvanceOnlyWhileRunning() {
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let end = start.addingTimeInterval(72.5)
        let job = ActionJob(id: 1, name: "Build", status: "completed", conclusion: "failure", htmlUrl: nil, steps: nil,
                            startedAt: start, completedAt: end)
        #expect(job.duration(at: .distantPast) == .seconds(72.5))
        #expect(job.duration(at: .distantFuture) == .seconds(72.5))
        let step = ActionJob.Step(name: "Compile", number: 1, status: "in_progress", conclusion: nil, startedAt: start)
        #expect(step.duration(at: start) == .zero)
        #expect(step.duration(at: end) == .seconds(72.5))
        #expect(step.duration(at: start.addingTimeInterval(-1)) == nil)
        #expect(step.duration(at: start.addingTimeInterval(5 * 24 * 60 * 60 + 1)) == nil)
    }

    @Test func actionDurationsOmitUnstartedSkippedAndIncompleteTimes() {
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let end = start.addingTimeInterval(10)
        func duration(_ status: String, _ conclusion: String?, from: Date?, to: Date?) -> Duration? {
            ActionJob.Step(name: "Compile", number: 1, status: status, conclusion: conclusion,
                           startedAt: from, completedAt: to).duration(at: end)
        }
        #expect(duration("queued", nil, from: start, to: nil) == nil)
        #expect(duration("in_progress", nil, from: nil, to: nil) == nil)
        #expect(duration("completed", "skipped", from: start, to: end) == nil)
        #expect(duration("completed", "success", from: end, to: start) == nil)
        #expect(duration("completed", "success", from: start, to: nil) == nil)
        #expect(duration("completed", "success", from: nil, to: end) == nil)
        #expect(duration("completed", "success", from: end, to: end) == .zero)
    }

    @Test func runDurationRequiresBothTimesInOrder() {
        var run = action(7, conclusion: "failure")
        let start = run.createdAt.addingTimeInterval(30)
        run.updatedAt = start
        #expect(run.duration == nil)
        run.runStartedAt = start
        #expect(run.duration == "0s")
        run.updatedAt = start.addingTimeInterval(-1)
        #expect(run.duration == nil)
        run.updatedAt = nil
        #expect(run.duration == nil)
    }

    @Test func jobRunnersIdentifyOnlyOneKnownMac() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 1, fullName: "owner/ReaderKitExample")
        func runner(on mac: String) throws -> (ActionRunner, String) {
            let folder = RunnerProvisioner.runnerName(hostName: mac, repository: repository, slot: 1)
            let directory = RunnerDirectory(url: root.appending(path: folder))
            try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
            try JSONEncoder().encode(["agentName": folder]).write(to: directory.registrationFile)
            let job = try directory.configureJobRunner(repositoryID: repository.id, labels: [])
            let row = RunnerSettingsRow.read(directory, state: .listening)
            return (ActionRunner(name: mac, pairing: UUID(), runners: [row]), job.name)
        }
        let (mini, registration) = try runner(on: "Mac mini for native builds A")
        let studio = ActionRunner(name: "Studio", pairing: UUID(), runners: [])
        #expect(ActionRunner.mac(for: registration, in: [mini, studio]) == mini.name)
        #expect(ActionRunner.mac(for: mini.runners[0].name, in: [mini, studio]) == mini.name)
        #expect(ActionRunner.mac(for: String(registration.dropLast()), in: [mini, studio]) == nil)
        #expect(ActionRunner.mac(for: "unknown", in: [mini, studio]) == nil)
        let vm = PublicRunnerStatus.listenerName(pairing: studio.pairing, slot: 2)
        #expect(ActionRunner.mac(for: vm, in: [mini, studio]) == "Studio")
        let (other, otherRegistration) = try runner(on: "Mac mini for native builds B")
        #expect(ActionRunner.mac(for: registration, in: [mini, other]) == nil)
        #expect(ActionRunner.mac(for: otherRegistration, in: [mini, other]) == nil)
    }

    @Test func actionDetailsSelectTheFirstFailureThenARunningJobThenTheFirstJob() {
        let queued = ActionJob(id: 1, name: "Deploy", status: "queued", conclusion: nil, htmlUrl: nil, steps: nil)
        let running = ActionJob(id: 2, name: "Test", status: "in_progress", conclusion: nil, htmlUrl: nil, steps: nil)
        let timeout = ActionJob(id: 3, name: "Build", status: "completed", conclusion: "timed_out", htmlUrl: nil, steps: nil)
        let failed = ActionJob(id: 4, name: "Test", status: "completed", conclusion: "failure", htmlUrl: nil, steps: nil)
        #expect(ActionDetails.selection(in: [queued, running, timeout, failed], keeping: nil) == timeout.id)
        #expect(ActionDetails.selection(in: [queued, running], keeping: nil) == running.id)
        #expect(ActionDetails.selection(in: [queued], keeping: nil) == queued.id)
        #expect(ActionDetails.selection(in: [], keeping: running.id) == nil)
    }

    @Test func actionDetailsKeepTheSelectedJobUntilItDisappearsOrTheAttemptChanges() async {
        let details = ActionDetails()
        let build = ActionJob(id: 1, name: "Build", status: "in_progress", conclusion: nil, htmlUrl: nil, steps: nil)
        let test = ActionJob(id: 2, name: "Test", status: "queued", conclusion: nil, htmlUrl: nil, steps: nil)
        let running = ActionJob(id: 2, name: "Test", status: "in_progress", conclusion: nil, htmlUrl: nil,
                                steps: [.init(name: "Checkout", number: 1, status: "in_progress", conclusion: nil)])
        let failed = ActionJob(id: 3, name: "Test", status: "completed", conclusion: "failure", htmlUrl: nil, steps: nil)
        await details.watch(attempt: 1) { _ in .actionJobs([build, test]) }
        #expect(details.selectedJobID == build.id)
        details.selectedJobID = nil
        await details.watch(attempt: 1) { _ in .actionJobs([build, test]) }
        #expect(details.selectedJobID == nil)
        details.selectedJobID = test.id
        var listed = action(7)
        listed.updatedAt = listed.createdAt
        var updated = listed
        updated.updatedAt = listed.createdAt.addingTimeInterval(10)
        #expect(!details.listChanged(from: listed, to: updated))
        #expect(details.selectedJobID == test.id)
        await details.watch(attempt: 1) { _ in .actionJobs([running, failed, build]) }
        #expect(details.selectedJob?.id == test.id)
        #expect(details.selectedJob?.steps?.first?.name == "Checkout")
        await details.watch(attempt: 1) { _ in .actionJobs([build, failed]) }
        #expect(details.selectedJobID == failed.id)
        details.selectedJobID = build.id
        #expect(details.listChanged(from: action(7), to: action(7, attempt: 2)))
        #expect(details.selectedJobID == nil && details.jobs == nil)
        await details.watch(attempt: 2) { _ in .actionJobs([build, failed]) }
        #expect(details.selectedJobID == failed.id)
    }

    @Test func actionDetailsRefreshUntilTheAttemptFinishes() async {
        let details = ActionDetails()
        let listed = ActionStatus(status: "completed", conclusion: "success")
        let build = ActionJob(id: 1, name: "Build", status: "in_progress", conclusion: nil, htmlUrl: nil, steps: nil)
        let passed = ActionJob(id: 1, name: "Build", status: "completed", conclusion: "success", htmlUrl: nil, steps: nil)
        let start = Date.now
        var now = start
        var requests: [Date] = []
        #expect(details.status(fallback: listed).state == .succeeded)
        await details.watch(now: { now }, sleepUntil: { now = $0 }) { _ in
            requests.append(now)
            if requests.count == 1 {
                now.addTimeInterval(2)
                return .actionJobs([build], status: "in_progress", refreshAfter: 3.5, readAt: start.addingTimeInterval(-4))
            }
            #expect(details.status(fallback: listed).state == .running)
            #expect(details.jobs?.first?.status == "in_progress")
            return .actionJobs([passed], status: "completed", conclusion: "success", readAt: now)
        }
        #expect(requests == [start, start.addingTimeInterval(5.5)])
        #expect(details.status(fallback: listed).state == .succeeded)
        #expect(details.jobs?.first?.conclusion == "success")
    }

    @Test func actionDetailsFollowNewJobsWhileTheAttemptStaysInProgress() async {
        let details = ActionDetails()
        let listed = ActionStatus(status: "in_progress", conclusion: nil)
        let running = ActionJob(id: 1, name: "Build", status: "in_progress", conclusion: nil, htmlUrl: nil, steps: nil)
        let build = ActionJob(id: 1, name: "Build", status: "completed", conclusion: "success", htmlUrl: nil, steps: nil)
        let test = ActionJob(id: 2, name: "Test", status: "in_progress", conclusion: nil, htmlUrl: nil, steps: nil)
        let failed = ActionJob(id: 2, name: "Test", status: "completed", conclusion: "failure", htmlUrl: nil, steps: nil)
        let start = Date.now
        var now = start
        var requests: [TimeInterval] = []
        await details.watch(now: { now }, sleepUntil: { now = $0 }) { _ in
            requests.append(now.timeIntervalSince(start))
            #expect(details.status(fallback: listed).state == .running)
            switch requests.count {
            case 1:
                return .actionJobs([running], status: "in_progress", refreshAfter: 10, readAt: now)
            case 2, 3:
                return .actionJobs([build], status: "in_progress", refreshAfter: 10, readAt: now)
            case 4:
                #expect(details.jobs?.map(\.id) == [1])
                #expect(details.jobs?.first?.status == "completed")
                return .actionJobs([build, test], status: "in_progress", refreshAfter: 7, readAt: now)
            default:
                #expect(details.jobs?.map(\.id) == [1, 2])
                #expect(details.jobs?.last?.status == "in_progress")
                return .actionJobs([build, failed], status: "completed", conclusion: "failure", readAt: now)
            }
        }
        #expect(requests == [0, 10, 20, 30, 37])
        #expect(details.status(fallback: listed).state == .failed)
        #expect(details.jobs?.last?.conclusion == "failure")
        #expect(details.selectedJobID == build.id)
    }

    @Test func actionDetailsRetryAfterAnInitialFailure() async {
        let details = ActionDetails()
        let start = Date.now
        var now = start
        var requests: [Date] = []
        await details.watch(now: { now }, sleepUntil: { now = $0 }) { _ in
            requests.append(now)
            if requests.count == 1 { throw HostSettingsError("Unavailable") }
            #expect(details.failure == "Unavailable")
            return .actionJobs([], status: "completed", conclusion: "success")
        }
        #expect(requests == [start, start.addingTimeInterval(30)])
        #expect(details.failure == nil)
        #expect(details.jobs?.isEmpty == true)
    }

    @Test func aRunFinishingInTheListRetriesFailedDetailsImmediately() async {
        let details = ActionDetails()
        let running = action(7)
        let finished = action(7, conclusion: "success")
        let start = Date.now
        var now = start
        var requests: [Date] = []
        await details.watch(attempt: running.runAttempt, now: { now }, sleepUntil: { date in
            #expect(date == start.addingTimeInterval(30))
            now.addTimeInterval(5)
            throw CancellationError()
        }) { _ in
            requests.append(now)
            throw HostSettingsError("Unavailable")
        }
        #expect(details.failure == "Unavailable")
        if details.listChanged(from: running, to: finished) {
            await details.watch(attempt: finished.runAttempt, now: { now }, sleepUntil: { now = $0 }) { _ in
                requests.append(now)
                return .actionJobs([], status: "completed", conclusion: "success")
            }
        }
        #expect(requests == [start, start.addingTimeInterval(5)])
        #expect(details.failure == nil)
        #expect(details.status(fallback: .init(status: "in_progress", conclusion: nil)).state == .succeeded)
    }

    @Test func actionDetailsFollowARerunWithoutAnAttemptNumber() async {
        let details = ActionDetails()
        let finished = action(7, attempt: nil, conclusion: "success")
        let rerun = action(7, attempt: nil)
        await details.watch { _ in .actionJobs([], status: "completed", conclusion: "success") }
        await details.loadSummary(for: finished) { _ in ActionSummary(artifacts: 2) }
        #expect(details.summary?.artifacts == 2)
        var completedAgain = finished
        completedAgain.runStartedAt = .now
        #expect(details.listChanged(from: finished, to: completedAgain))
        #expect(details.summary == nil)
        await details.watch { _ in .actionJobs([], status: "completed", conclusion: "success") }
        await details.loadSummary(for: completedAgain) { _ in ActionSummary(artifacts: 1) }
        await details.watch { _ in .actionJobs([], status: "in_progress") }
        #expect(details.summary == nil)
        #expect(!details.listChanged(from: finished, to: action(7, attempt: nil, conclusion: "success", title: "CI")))
        if details.listChanged(from: finished, to: rerun) {
            #expect(details.jobs == nil)
            #expect(details.status(fallback: .init(status: "in_progress", conclusion: nil)).state == .running)
            await details.watch { number in
                #expect(number == nil)
                return .actionJobs([], status: "in_progress")
            }
        }
        #expect(details.status(fallback: .init(status: "completed", conclusion: "success")).state == .running)
        completedAgain.runStartedAt = completedAgain.runStartedAt?.addingTimeInterval(10)
        var reads = 0
        await details.watch(sleepUntil: { _ in }) { _ in
            reads += 1
            if reads == 1 { return .actionJobs([], status: "in_progress", refreshAfter: 10) }
            if reads == 2 {
                #expect(!details.listChanged(from: rerun, to: completedAgain))
                return .actionJobs([], status: "completed", conclusion: "failure")
            }
            return .actionJobs([], status: "completed", conclusion: "success")
        }
        #expect(reads == 3)
        #expect(details.status(fallback: .init(status: "in_progress", conclusion: nil)).state == .succeeded)
    }

    @Test(arguments: [1, 2])
    func aListChangeKeepsTheScheduledActionDetailsCheck(attempt: Int) async {
        let details = ActionDetails()
        let running = action(7)
        let updated = action(7, attempt: attempt, conclusion: attempt == 1 ? "success" : nil)
        let build = ActionJob(id: 1, name: "Build", status: "completed", conclusion: "success", htmlUrl: nil, steps: nil)
        let test = ActionJob(id: 2, name: "Test", status: "completed", conclusion: "success", htmlUrl: nil, steps: nil)
        let start = Date.now
        var now = start
        var requests: [Date] = []
        await details.watch(attempt: running.runAttempt, now: { now }, sleepUntil: { deadline in
            now.addTimeInterval(3)
            #expect(!details.listChanged(from: running, to: updated))
            now = deadline
        }) { number in
            requests.append(now)
            #expect(number == (requests.count == 1 ? 1 : attempt))
            if requests.count == 1 { return .actionJobs([build], status: "in_progress", refreshAfter: 10) }
            return .actionJobs([build, test], status: "completed", conclusion: "success")
        }
        #expect(requests == [start, start.addingTimeInterval(10)])
        #expect(details.jobs?.map(\.id) == [build.id, test.id])
    }

    @Test func aManualRefreshDuringAnAutomaticReadKeepsCheckingAfterAFailure() async {
        let details = ActionDetails()
        let reads = ActionReads()
        let start = reads.now
        let (pending, started) = AsyncStream<Void>.makeStream()
        let automatic = Task {
            await details.watch(now: { reads.now }, sleepUntil: { reads.now = $0 }) { _ in
                if reads.now == start { return .actionJobs([], status: "in_progress", refreshAfter: 10) }
                started.finish()
                await reads.sleep(until: .distantFuture)
                return .actionJobs([], status: "completed", conclusion: "failure")
            }
        }
        for await _ in pending { break }
        automatic.cancel()
        var requests: [Date] = []
        await details.watch(now: { reads.now }, sleepUntil: { reads.now = $0 }) { _ in
            requests.append(reads.now)
            if requests.count == 1 { throw HostSettingsError("Unavailable") }
            return .actionJobs([], status: "completed", conclusion: "success")
        }
        await automatic.value
        #expect(requests == [start.addingTimeInterval(10), start.addingTimeInterval(40)])
        #expect(details.status(fallback: ActionStatus(status: "in_progress", conclusion: nil)).state == .succeeded)
    }

    @Test func actionDetailsWithoutARefreshIntervalWaitForManualRefresh() async {
        let details = ActionDetails()
        let queued = ActionStatus(status: "queued", conclusion: nil)
        let job = ActionJob(id: 1, name: "Build", status: "in_progress", conclusion: nil, htmlUrl: nil, steps: nil)
        var requests = 0
        for (reply, status) in [(HostLinkReply.actionJobs([]), "queued"), (.actionJobs([job]), "in_progress"),
                                (.actionJobs([], status: "waiting"), "waiting")] {
            await details.watch(sleepUntil: { _ in
                Issue.record("The coordinator did not schedule another check.")
                throw CancellationError()
            }) { _ in
                requests += 1
                return reply
            }
            #expect(details.status(fallback: queued).status == status)
        }
        #expect(requests == 3)
    }

    @Test(arguments: ["in_progress", "waiting"])
    func actionDetailsSleepUntilTheScheduledCheckAndKeepJobsOnFailure(status: String) async {
        let details = ActionDetails()
        let job = ActionJob(id: 1, name: "Build", status: status, conclusion: nil, htmlUrl: nil, steps: nil)
        let readAt = Date.now
        let resume = readAt.addingTimeInterval(120)
        var now = readAt
        var requests: [Date] = []
        await details.watch(now: { now }, sleepUntil: { date in
            #expect(date == (requests.count == 1 ? resume : resume.addingTimeInterval(30)))
            now = date
        }) { _ in
            requests.append(now)
            switch requests.count {
            case 1: return .actionJobs([job], status: status, refreshAfter: 120, readAt: readAt)
            case 2: throw HostSettingsError("Unavailable")
            default:
                #expect(details.failure == "Unavailable")
                #expect(details.jobs?.map(\.id) == [1])
                #expect(details.selectedJobID == job.id)
                return .actionJobs([], status: "completed", conclusion: "cancelled", readAt: now)
            }
        }
        #expect(requests == [readAt, resume, resume.addingTimeInterval(30)])
        #expect(details.selectedJobID == nil)
        #expect(details.failure == nil)
    }

    @Test func anEarlierHistoryRequestKeepsTheSubmittedArchiveSelectedUntilItArrives() {
        let browser = RunBrowser()
        let beforeSubmission = browser.selection
        let plan = ArchivePlan(environment: .init(id: 1, repository: "owner/App"), commit: "abc123", number: 1, delivery: .archive)
        let archive = DistributionRun(plan: plan, operatorID: UUID())
        browser.selection = .submitted(.distribution(archive.id))
        browser.show(RunReport(runs: []), selectionAtRequest: beforeSubmission)
        let pending = browser.history(in: [])
        #expect(pending.current == nil && pending.selection == .submitted(.distribution(archive.id)))

        browser.show(RunReport(runs: [], distributions: [archive]), selectionAtRequest: browser.selection)
        let arrived = browser.history(in: [])
        #expect(arrived.current?.id == .distribution(archive.id))
        #expect(arrived.selection == .run(.distribution(archive.id)))
    }

    @Test func historyRequestedAfterSubmissionClearsAMissingArchive() {
        let browser = RunBrowser()
        browser.selection = .submitted(.distribution(UUID()))
        browser.show(RunReport(runs: []), selectionAtRequest: browser.selection)
        #expect(browser.history(in: []).selection == .none)
    }

    private func action(_ id: Int64, attempt: Int? = 1, status: String = "in_progress", conclusion: String? = nil,
                        title: String? = nil, branch: String? = nil, event: String = "pull_request") -> ActionRun {
        ActionRun(id: id, name: "CI", displayTitle: title, runNumber: Int(id), runAttempt: attempt,
                  event: event, headBranch: branch, headSha: "abcdef123456",
                  status: conclusion == nil ? status : "completed", conclusion: conclusion,
                  createdAt: Date(timeIntervalSince1970: Double(id)), htmlUrl: URL(string: "https://github.com/owner/App")!)
    }

    @Test func actionRowsShowAndSearchTheTitleWorkflowAndRef() {
        let source = ActionsView.Source(login: "owner", repository: .init(id: 1, fullName: "owner/App"))
        let run = action(7, title: "Update the reader", branch: "feature/reader")
        let item = RunBrowser.Item.github(.init(source: source, run: run))
        #expect(item.row.title == "Update the reader")
        #expect(item.row.workflow == "CI #7")
        #expect(item.row.context == "feature/reader")
        #expect(item.row.trigger == "Pull request")
        for query in ["update", "Pull request", "CI #7", "owner/App", "feature/reader", "pull_request", "abcdef123456"] {
            #expect(item.matches(query))
        }
        let fallback = RunBrowser.Item.github(.init(source: source, run: action(8)))
        #expect(fallback.row.title == "CI #8")
        #expect(fallback.row.workflow == nil)
        #expect(fallback.row.context == "abcdef1")
    }

    @Test func actionRowsShowAndSearchOnlyCompletedRunDurations() {
        let source = actionSources[0]
        func item(_ run: ActionRun) -> RunBrowser.Item { .github(.init(source: source, run: run)) }
        let start = Date(timeIntervalSince1970: 100)
        var rerun = action(7, attempt: 2, conclusion: "success")
        #expect(item(rerun).row.duration == nil)
        rerun.runStartedAt = start
        rerun.updatedAt = start.addingTimeInterval(1298)
        rerun.actor = .init(login: "author")
        let completed = item(rerun)
        #expect(rerun.duration == "21m 38s")
        #expect(completed.row.duration == rerun.duration)
        #expect(completed.row.fields(source: .github, date: completed.date).contains("Duration 21m 38s"))
        #expect(completed.matches("Duration 21m 38s"))
        #expect(!completed.matches("author"))

        for var run in [action(8), action(9, conclusion: "skipped")] {
            run.runStartedAt = start
            run.updatedAt = rerun.updatedAt
            #expect(item(run).row.duration == nil)
            #expect(!item(run).matches("Duration"))
        }
    }

    @Test func actionRunDetailsNameTheActorExceptForScheduledRuns() {
        var push = action(7, branch: "main", event: "push")
        #expect(push.origin == "Push · main")
        push.actor = .init(login: "author")
        #expect(push.origin == "Push · author · main")
        var manual = action(8, branch: "release", event: "workflow_dispatch")
        #expect(manual.origin == "Manually run · release")
        manual.actor = push.actor
        #expect(manual.origin == "Manually run · author · release")
        var scheduled = action(9, branch: "main", event: "schedule")
        scheduled.actor = push.actor
        #expect(scheduled.origin == "Scheduled · main")
        var rerun = action(10, attempt: 2, branch: "main")
        rerun.actor = push.actor
        #expect(rerun.origin == "Re-run · main")
    }

    @MainActor private final class ActionReads {
        var now = Date.now
        var requests: [Int] = []
        private var replies: [Int: AsyncStream<HostLinkReply>.Continuation] = [:]
        private var timers: [(Date, AsyncStream<Void>.Continuation)] = []

        func sleep(until date: Date) async {
            guard date > now else { return }
            let (stream, timer) = AsyncStream<Void>.makeStream()
            timers.append((date, timer))
            for await _ in stream { break }
        }

        func watch(_ browser: RunBrowser, _ sources: [ActionsView.Source]) -> Task<Void, Never> {
            Task {
                await browser.watchActions(sources, now: { self.now }, sleepUntil: sleep(until:)) { id in
                    let (stream, reply) = AsyncStream<HostLinkReply>.makeStream()
                    #expect(self.replies[id] == nil)
                    self.replies[id] = reply
                    self.requests.append(id)
                    for await result in stream {
                        if case .refused(let message) = result { throw HostSettingsError(message) }
                        return result
                    }
                    throw CancellationError()
                }
            }
        }

        func reply(_ id: Int, _ result: HostLinkReply) throws {
            let pending = replies.removeValue(forKey: id)
            let reply = try #require(pending)
            reply.yield(result)
            reply.finish()
        }

        func advance(by seconds: TimeInterval) {
            now.addTimeInterval(seconds)
            timers.removeAll { date, timer in
                guard date <= now else { return false }
                timer.finish()
                return true
            }
        }
    }

    private var actionSources: [ActionsView.Source] {
        [.init(login: "owner", repository: .init(id: 1, fullName: "owner/App")),
         .init(login: "owner", repository: .init(id: 2, fullName: "owner/Library"))]
    }

    @Test func runsInProgressComeFirstAndTheSelectedRunFollowsItsDateWhenItFinishes() async throws {
        let source = actionSources[0]
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        var mac = HostRun(operation: operation, client: client, requestedAt: Date(timeIntervalSince1970: 1))
        mac.state = .collecting
        let plan = ArchivePlan(environment: .init(id: 1, repository: "owner/App"), commit: "abc123", number: 1, delivery: .archive)
        var archive = DistributionRun(plan: plan, operatorID: client.id)
        archive.created = Date(timeIntervalSince1970: 3)
        archive.waitingReasons = []
        let browser = RunBrowser()
        browser.show(RunReport(runs: [mac], distributions: [archive]), selectionAtRequest: browser.selection)
        let latest = action(5, conclusion: "success")
        let earlier = action(2, conclusion: "failure")
        await browser.watchActions([source]) { _ in .actionRuns([latest, action(4), earlier]) }
        let selected = RunBrowser.ID.github(source.id, 4)
        let first = browser.history(in: [source])
        #expect(first.inProgress.map(\.id) == [selected, .distribution(archive.id), .mac(mac.id)])
        #expect(first.remaining.map(\.id) == [.github(source.id, 5), .github(source.id, 2)])
        #expect(first.visibleID == selected)
        browser.failure = "Mac history unavailable"
        #expect(browser.inProgressTitle(for: first.inProgress) == "In Progress")
        browser.failure = nil
        browser.selection = first.selection
        guard case .github(let running) = first.current else { throw HostLinkError.unexpectedReply }
        let details = ActionDetails()
        let job = ActionJob(id: 1, name: "Build", status: "in_progress", conclusion: nil, htmlUrl: nil, steps: nil)
        await details.watch(attempt: running.run.runAttempt) { _ in .actionJobs([job], status: "in_progress") }

        await browser.watchActions([source]) { _ in .actionRuns([latest, action(4, conclusion: "success"), earlier]) }
        let finished = browser.history(in: [source])
        #expect(finished.inProgress.map(\.id) == [.distribution(archive.id), .mac(mac.id)])
        #expect(finished.remaining.map(\.id) == [.github(source.id, 5), selected, .github(source.id, 2)])
        #expect(finished.visibleID == selected && finished.selection == .run(selected))
        #expect(finished.current?.id == first.current?.id)
        #expect(finished.current?.row.status == "Success")
        guard case .github(let current) = finished.current else { throw HostLinkError.unexpectedReply }
        #expect(details.listChanged(from: running.run, to: current.run))
        #expect(details.status(fallback: current.status).state == .succeeded)
        #expect(details.jobs?.map(\.id) == [job.id])

        browser.source = .github
        let completed = browser.history(in: [source])
        #expect(completed.inProgress.isEmpty)
        #expect(completed.rows.map(\.id) == [.github(source.id, 5), selected, .github(source.id, 2)])

        browser.source = .mac
        browser.search = "owner/App"
        let archives = browser.history(in: [source])
        #expect(archives.inProgress.map(\.id) == [.distribution(archive.id)])
        browser.failure = "Offline"
        let stale = browser.history(in: [source])
        #expect(stale.inProgress.map(\.id) == [.distribution(archive.id)])
        #expect(browser.inProgressTitle(for: stale.inProgress) == "Previously in Progress")
    }

    @Test func staggeredActionCacheExpirationsNeedOnlyOneRequestPerRepositoryPerInterval() async throws {
        let sources = (1...4).map {
            ActionsView.Source(login: "owner", repository: .init(id: $0, fullName: "owner/App\($0)"))
        }
        let browser = RunBrowser()
        let reads = ActionReads()
        let interval: TimeInterval = 30
        var cache: [Int: (readAt: Date, run: ActionRun)] = [:]
        let watch = Task {
            await browser.watchActions(sources, now: { reads.now }, sleepUntil: reads.sleep(until:)) { id in
                reads.requests.append(id)
                if let cached = cache[id] {
                    let remaining = interval - reads.now.timeIntervalSince(cached.readAt)
                    if remaining > 0 {
                        return .actionRuns([cached.run], refreshAfter: remaining, readAt: cached.readAt)
                    }
                } else {
                    // The coordinator fills the four caches one at a time.
                    reads.advance(by: 0.25)
                }
                let run = action(Int64(reads.requests.count))
                cache[id] = (reads.now, run)
                return .actionRuns([run], refreshAfter: interval, readAt: reads.now)
            }
        }
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == sources.count && !browser.loadingActions(in: sources) }
        let end = reads.now.addingTimeInterval(2 * interval)
        while let next = browser.nextActionCheck, next <= end {
            let count = reads.requests.count
            reads.advance(by: next.timeIntervalSince(reads.now))
            try await waitUntil { reads.requests.count == count + sources.count && browser.nextActionCheck != nil }
        }
        for source in sources {
            #expect(reads.requests.count { $0 == source.repository.id } == 3)
        }
    }

    @Test func actionRefreshKeepsFailuresAndFollowsTheSelectedRunAcrossAttempts() async throws {
        let sources = actionSources
        let app = sources[0], library = sources[1]
        let browser = RunBrowser()
        let reads = ActionReads()
        #expect(!browser.loadingActions(in: sources))
        let watch = reads.watch(browser, sources)
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == 2 }
        #expect(browser.loadingActions(in: sources))
        try reads.reply(1, .actionRuns([action(7)], refreshAfter: 30))
        try reads.reply(2, .actionRuns([action(6, status: "queued")], refreshAfter: 60))
        try await waitUntil { !browser.loadingActions(in: sources) }
        let first = browser.history(in: sources)
        #expect(first.visibleID == .github(app.id, 7))
        browser.selection = first.selection

        #expect(browser.nextActionCheck == reads.now.addingTimeInterval(60))
        reads.advance(by: 60)
        try await waitUntil { reads.requests.count == 4 }
        try reads.reply(1, .actionRuns([action(8), action(7, attempt: 2, conclusion: "cancelled")], refreshAfter: 90))
        try await waitUntil { browser.nextActionCheck == reads.now.addingTimeInterval(90) }
        #expect(browser.history(in: sources).rows.map(\.id) == first.rows.map(\.id))
        #expect(!browser.loadingActions(in: sources))
        try reads.reply(2, .refused("Unavailable"))
        try await waitUntil { !browser.actionErrors(in: sources).isEmpty }
        let updated = browser.history(in: sources)
        #expect(updated.rows.map(\.id) == [.github(app.id, 8), .github(library.id, 6), .github(app.id, 7)])
        guard case .github(let current) = updated.current else { throw HostLinkError.unexpectedReply }
        #expect(current.run.id == 7 && current.run.runAttempt == 2)
        #expect(browser.actionErrors(in: sources) == ["owner/Library: Unavailable"])
        #expect(browser.nextActionCheck == reads.now.addingTimeInterval(90))
        browser.filter = .active
        let filtered = browser.history(in: sources)
        #expect(filtered.inProgress.isEmpty)
        #expect(filtered.rows.map(\.id) == [.github(app.id, 8), .github(library.id, 6)])
        #expect(filtered.visibleID == nil && filtered.current?.id == first.visibleID)
        browser.filter = .failed
        #expect(browser.history(in: sources).visibleID == first.visibleID)

        reads.advance(by: 90)
        try await waitUntil { reads.requests.count == 6 }
        try reads.reply(1, .actionRuns([action(8, conclusion: "action_required"), action(5, conclusion: "stale")], refreshAfter: 60))
        try reads.reply(2, .actionRuns([], refreshAfter: 30))
        try await waitUntil { browser.actionErrors(in: sources).isEmpty }
        let expired = browser.history(in: sources)
        #expect(expired.rows.map(\.id) == [.github(app.id, 8), .github(app.id, 5)])
        #expect(expired.selection == .none && expired.current == nil)
        browser.filter = .attention
        #expect(browser.history(in: sources).rows.map(\.id) == [.github(app.id, 8)])
    }

    @Test func aSuccessfulReadReplacesTheRetryTimeEvenAfterTheBatchAppears() async throws {
        let sources = actionSources
        let browser = RunBrowser()
        let reads = ActionReads()
        let watch = reads.watch(browser, sources)
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == 2 }
        try reads.reply(1, .refused("Unavailable"))
        try await waitUntil { browser.nextActionCheck == reads.now.addingTimeInterval(30) }
        reads.advance(by: 2)
        try await waitUntil { !browser.actionErrors(in: sources).isEmpty }
        try reads.reply(2, .actionRuns([action(7)], refreshAfter: 12.5))
        try await waitUntil { !browser.loadingActions(in: sources) }
        #expect(browser.nextActionCheck == reads.now.addingTimeInterval(12.5))
        reads.advance(by: 12.5)
        try await waitUntil { reads.requests.count == 4 }
        #expect(reads.requests.suffix(2).sorted() == [1, 2])
    }

    @Test func openingRepositoryRunsMatchesOnlyThatRepositoryUntilTheSearchChanges() async {
        let app = ActionsView.Source(login: "owner", repository: .init(id: 1, fullName: "owner/App"))
        let tools = ActionsView.Source(login: "owner", repository: .init(id: 2, fullName: "owner/AppTools"))
        let sources = [tools, app]
        let browser = RunBrowser()
        await browser.watchActions(sources) { id in .actionRuns([action(id == 1 ? 7 : 8)]) }
        browser.selection = .run(.github(tools.id, 8))
        browser.showRepository(app)
        #expect(browser.search == "owner/App")
        let filtered = browser.history(in: sources)
        #expect(filtered.rows.map(\.id) == [.github(app.id, 7)])
        #expect(filtered.current?.id == .github(app.id, 7))
        let renamed = ActionsView.Source(login: "other", repository: .init(id: 1, fullName: "other/Renamed"))
        browser.reconcileRepository(in: [renamed, tools])
        #expect(browser.search == "other/Renamed")
        await browser.watchActions([renamed, tools]) { _ in .actionRuns([action(9)]) }
        #expect(browser.history(in: [renamed, tools]).visibleID == .github(renamed.id, 9))
        browser.reconcileRepository(in: [tools])
        #expect(browser.search.isEmpty)
        browser.showRepository(renamed)
        browser.search = "owner"
        browser.reconcileRepository(in: [renamed, tools])
        #expect(browser.search == "owner")
        #expect(browser.history(in: [renamed, tools]).rows.map(\.id) == [.github(tools.id, 9)])
    }

    @Test func actionListsWithoutARefreshIntervalWaitForManualRefresh() async {
        let sources = actionSources
        let browser = RunBrowser()
        await browser.watchActions(sources) { id in
            if id == 2 { throw HostSettingsError("Unavailable") }
            return .actionRuns([action(7)])
        }
        #expect(browser.nextActionCheck == nil)
        await browser.watchActions(sources) { _ in throw HostSettingsError("Unavailable") }
        #expect(browser.nextActionCheck == nil)
        #expect(browser.history(in: sources).visibleID == .github(sources[0].id, 7))
        #expect(browser.actionErrors(in: sources).count == 2)
        await browser.watchActions(sources) { id in .actionRuns(id == 1 ? [action(8)] : []) }
        #expect(browser.history(in: sources).visibleID == .github(sources[0].id, 8))
        #expect(browser.actionErrors(in: sources).isEmpty)
        #expect(browser.nextActionCheck == nil)
    }

    @Test func aLateReplyFromAnOlderCoordinatorStopsAutomaticRetries() async throws {
        let sources = actionSources
        let browser = RunBrowser()
        let reads = ActionReads()
        let watch = reads.watch(browser, sources)
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == 2 }
        try reads.reply(1, .refused("Unavailable"))
        try await waitUntil { browser.nextActionCheck != nil }
        reads.advance(by: 30)
        try await waitUntil { reads.requests.count == 3 }
        try reads.reply(2, .actionRuns([action(7)]))
        try await waitUntil { !browser.loadingActions(in: sources) }
        try reads.reply(1, .refused("Still unavailable"))
        try await waitUntil { browser.actionErrors(in: sources) == ["owner/App: Still unavailable"] }
        #expect(browser.nextActionCheck == nil)
    }

    @Test(arguments: [12.5, 120.0])
    func slowActionReadsDoNotDelayOtherResultsOrRescheduleALaterCycle(delay: TimeInterval) async throws {
        let sources = actionSources
        let browser = RunBrowser()
        let reads = ActionReads()
        let watch = reads.watch(browser, sources)
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == 2 }
        #expect(reads.requests.sorted() == [1, 2])
        reads.advance(by: 5)
        try reads.reply(1, .actionRuns([action(7)], refreshAfter: 30))
        let firstCheck = reads.now.addingTimeInterval(30)
        try await waitUntil { browser.nextActionCheck == firstCheck }
        #expect(browser.history(in: sources).rows.isEmpty)
        reads.advance(by: 2)
        try await waitUntil { !browser.history(in: sources).rows.isEmpty }
        #expect(browser.history(in: sources).visibleID == .github(sources[0].id, 7))
        #expect(browser.nextActionCheck == firstCheck)
        reads.advance(by: 28)
        try await waitUntil { reads.requests.count >= 3 }
        #expect(reads.requests.dropFirst(2) == [1])
        try reads.reply(1, .actionRuns([action(8)], refreshAfter: 60))
        try await waitUntil { browser.history(in: sources).visibleID == .github(sources[0].id, 8) }
        let secondCheck = reads.now.addingTimeInterval(60)
        reads.advance(by: 10)
        try reads.reply(2, .actionRuns([action(9)], refreshAfter: delay))
        try await waitUntil { browser.history(in: sources).rows.count == 2 }
        #expect(browser.nextActionCheck == secondCheck)
        reads.advance(by: 50)
        try await waitUntil { reads.requests.count >= 5 }
        #expect(reads.requests.suffix(2).sorted() == [1, 2])
    }

    @Test func leavingRunsPublishesRepliesReceivedDuringTheGracePeriod() async throws {
        let sources = actionSources
        let browser = RunBrowser()
        let reads = ActionReads()
        let watch = reads.watch(browser, sources)
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == 2 }
        try reads.reply(1, .actionRuns([action(7)], refreshAfter: 30))
        try await waitUntil { browser.nextActionCheck == reads.now.addingTimeInterval(30) }
        watch.cancel()
        await watch.value
        #expect(!browser.loadingActions(in: sources))
        #expect(browser.nextActionCheck == nil)
        #expect(browser.history(in: sources).visibleID == .github(sources[0].id, 7))
        #expect(browser.actionErrors(in: sources).isEmpty)
    }

    @Test func actionReadsRetryAnInitialFailureAndCheckAgainWhenAlreadyDue() async throws {
        let sources = [actionSources[0]]
        let browser = RunBrowser()
        let reads = ActionReads()
        let watch = reads.watch(browser, sources)
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == 1 }
        try reads.reply(1, .refused("Unavailable"))
        try await waitUntil { !browser.actionErrors(in: sources).isEmpty }
        #expect(browser.nextActionCheck == reads.now.addingTimeInterval(30))
        reads.advance(by: 30)
        try await waitUntil { reads.requests.count == 2 }
        try reads.reply(1, .actionRuns([action(7)], refreshAfter: 0))
        try await waitUntil { reads.requests.count == 3 }
        #expect(browser.actionErrors(in: sources).isEmpty)
        #expect(browser.history(in: sources).visibleID == .github(sources[0].id, 7))
        #expect(browser.nextActionCheck == nil)
    }

    @Test func cachedActionsRemainAvailableWhenPollingStops() async throws {
        let sources = [actionSources[0]]
        let browser = RunBrowser()
        let reads = ActionReads()
        let readAt = reads.now
        let resume = readAt.addingTimeInterval(600)
        let watch = reads.watch(browser, sources)
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == 1 }
        try reads.reply(1, .actionRuns([action(7)], refreshAfter: 600, readAt: readAt))
        try await waitUntil { !browser.loadingActions(in: sources) }

        #expect(browser.nextActionCheck == resume)
        watch.cancel()
        await watch.value
        reads.advance(by: 600)
        #expect(browser.history(in: sources).visibleID == .github(sources[0].id, 7))
        #expect(browser.nextActionCheck == nil)
        #expect(reads.requests == [1])
    }

    @Test func repeatedFailuresKeepPreviousActionsUntilRecovery() async throws {
        let sources = [actionSources[0]]
        let browser = RunBrowser()
        let reads = ActionReads()
        let readAt = reads.now
        let watch = reads.watch(browser, sources)
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == 1 }
        try reads.reply(1, .actionRuns([action(7)], refreshAfter: 30, readAt: readAt))
        try await waitUntil { !browser.loadingActions(in: sources) }

        reads.advance(by: 30)
        try await waitUntil { reads.requests.count == 2 }
        try reads.reply(1, .refused("Unavailable"))
        try await waitUntil { !browser.actionErrors(in: sources).isEmpty }

        reads.advance(by: 30)
        try await waitUntil { reads.requests.count == 3 }
        try reads.reply(1, .refused("Unavailable"))
        let retry = reads.now.addingTimeInterval(30)
        try await waitUntil { browser.nextActionCheck == retry }
        #expect(browser.history(in: sources).visibleID == .github(sources[0].id, 7))

        reads.advance(by: 30)
        try await waitUntil { reads.requests.count == 4 }
        try reads.reply(1, .actionRuns([action(8)], refreshAfter: 30, readAt: reads.now))
        try await waitUntil { browser.history(in: sources).visibleID == .github(sources[0].id, 8) }
        #expect(browser.actionErrors(in: sources).isEmpty)
    }

    @Test(arguments: [1, 10])
    func actionListsKeepCachedRunsAndScheduleTheNextCheck(repositories: Int) async throws {
        let sources = (1...repositories).map {
            ActionsView.Source(login: "owner", repository: .init(id: $0, fullName: "owner/App\($0)"))
        }
        let browser = RunBrowser()
        let reads = ActionReads()
        let readAt = reads.now.addingTimeInterval(-600)
        let resume = reads.now.addingTimeInterval(900)
        let interval: TimeInterval = repositories == 1 ? 30 : 60
        let watch = reads.watch(browser, sources)
        defer { watch.cancel() }
        try await waitUntil { reads.requests.count == repositories }
        for id in 1...repositories {
            try reads.reply(id, .actionRuns([action(7)], refreshAfter: id == 1 ? 900 : 120, readAt: id == 1 ? readAt : reads.now))
        }
        try await waitUntil { !browser.loadingActions(in: sources) }
        #expect(browser.nextActionCheck == resume)
        watch.cancel()
        await watch.value

        reads.advance(by: 60)
        let manual = reads.watch(browser, sources)
        defer { manual.cancel() }
        try await waitUntil { reads.requests.count == 2 * repositories }
        for id in 1...repositories { try reads.reply(id, .refused("Unavailable")) }
        try await waitUntil { browser.actionErrors(in: sources).count == repositories }
        let retry = reads.now.addingTimeInterval(30)
        #expect(browser.nextActionCheck == retry)
        reads.advance(by: 30)
        try await waitUntil { reads.requests.count == 3 * repositories }
        #expect(browser.history(in: sources).rows.count == repositories)
        for id in 1...repositories {
            try reads.reply(id, .actionRuns([action(8)], refreshAfter: 1, readAt: reads.now.addingTimeInterval(1 - interval)))
        }
        try await waitUntil { browser.actionErrors(in: sources).isEmpty }
        #expect(browser.history(in: sources).rows.count == repositories)
    }

    @Test(arguments: [1, 10])
    func clientsShareRunListsAndRevalidateAfterTheSelectionInterval(repositories: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let run = #"{"id":42,"run_number":7,"head_sha":"abc","event":"push","created_at":"2026-01-01T12:00:00.123Z","html_url":"https://github.com/owner/Project/actions/runs/42"}"#
        var now = ContinuousClock.now
        let interval = repositories == 1 ? 30 : 60
        let (model, transport) = try await actionsHost(at: root, repositoryIDs: Array(1...repositories), replies: [
            .init(path: path, body: #"{"workflow_runs":[\#(run)]}"#, headers: ["ETag": "\"runs\"", "Link": "<next>; rel=\"next\""]),
            .init(path: path, body: "", status: 304)
        ], now: { now })
        async let first = model.actions(in: 1, attempt: nil)
        async let second = model.actions(in: 1, attempt: nil)
        guard case .actionRuns(let runs, let delay, let readAt?) = await first,
              case .actionRuns(_, _, readAt) = await second else { throw HostLinkError.unexpectedReply }
        #expect(delay == Double(interval))
        let createdAt = try Date("2026-01-01T12:00:00.123Z", strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        #expect(runs.first?.createdAt == createdAt)
        now = now.advanced(by: .seconds(interval - 1))
        guard case .actionRuns(let cached, 1, readAt) = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(cached.map(\.id) == [42])
        #expect(await transport.requests.filter { $0.url?.path == path }.count == 1)
        now = now.advanced(by: .seconds(1))
        guard case .actionRuns(let checked, let next, let checkedAt?) = await model.actions(in: 1, attempt: nil) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(checked.map(\.id) == [42])
        #expect(next == Double(interval))
        #expect(checkedAt > readAt)
        let requests = await transport.requests.filter { $0.url?.path == path }
        #expect(requests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, "\"runs\""])
        #expect(requests.allSatisfy { $0.url?.query == "per_page=30" && $0.cachePolicy == .reloadIgnoringLocalCacheData })
    }

    @Test func jobsFollowTheAttemptEvenWhenAllVisibleJobsHaveFinished() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = "/repositories/1/actions/runs/42"
        let jobs = run + "/attempts/2/jobs"
        let attempt = ActionAttempt(run: 42, number: nil)
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: run, body: #"{"run_attempt":2,"status":"in_progress"}"#, headers: ["ETag": "\"attempt\""]),
            .init(path: jobs, body: #"{"jobs":[{"id":1,"name":"Build","status":"completed"}]}"#,
                  headers: ["ETag": "\"build\"", "Link": "<next>; rel=\"next\""]),
            .init(path: jobs, body: #"{"jobs":[]}"#, headers: ["ETag": "\"empty\""]),
            .init(path: run, body: "", status: 304),
            .init(path: jobs, body: "", status: 304),
            .init(path: jobs, body: #"{"jobs":[{"id":2,"name":"Test","status":"queued"}]}"#)
        ], now: { now })
        async let first = model.actions(in: 1, attempt: attempt)
        async let second = model.actions(in: 1, attempt: attempt)
        guard case .actionJobs(let initial, "in_progress", nil, 10, let readAt?, _) = await first,
              case .actionJobs(_, "in_progress", nil, 10, readAt, _) = await second else { throw HostLinkError.unexpectedReply }
        #expect(initial.map(\.status) == ["completed"])
        now = now.advanced(by: .seconds(10))
        guard case .actionJobs(let updated, "in_progress", nil, 10, _, _) = await model.actions(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(updated.map(\.id) == [1, 2])
        let requests = await transport.requests.filter { $0.url?.path.hasPrefix(run) == true }
        #expect(requests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, nil, nil, "\"attempt\"", "\"build\"", "\"empty\""])
    }

    private let workflowPath = "/repositories/1/contents/.github/workflows/ci.yml"

    private func workflowAttempt(_ path: String, sha: String = String(repeating: "a", count: 40),
                                 file: String = ".github/workflows/ci.yml") -> GitHubTestTransport.Reply {
        .init(path: path, body: #"{"status":"in_progress","path":"\#(file)","head_sha":"\#(sha)"}"#,
              headers: ["ETag": "attempt"])
    }

    private func workflowContents(_ yaml: String = "jobs:\n  build:\n    name: Build\n  test:\n    needs: build\n",
                                  path: String? = nil) -> GitHubTestTransport.Reply {
        let content = Data(yaml.utf8).base64EncodedString()
        return .init(path: path ?? workflowPath, body: #"{"type":"file","encoding":"base64","content":"\#(content)"}"#)
    }

    @Test func graphConnectsTheJobsInALocalWorkflowToTheDeployment() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = "/repositories/1/actions/runs/42"
        let child = "/repositories/1/contents/.github/workflows/checks.yml"
        let workflow = """
            jobs:
              build:
                name: Build
              tests:
                name: Tests
                needs: build
                uses: ./.github/workflows/checks.yml
              sign:
                name: Sign
                needs: tests
                environment: release-signing
              publish:
                name: Publish release
                needs: sign
            """
        let checks = """
            jobs:
              build:
                name: Scripts
              checks:
                name: Package
                needs: build
              lint:
                name: Lint
            """
        let jobs = """
            {"jobs":[{"id":1,"name":"Build","status":"completed"},
                     {"id":2,"name":"Tests / Scripts","status":"completed"},
                     {"id":3,"name":"Tests / Package","status":"completed"},
                     {"id":4,"name":"Tests / Lint","status":"completed"},
                     {"id":5,"name":"Sign","status":"in_progress"}]}
            """
        let now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, refreshToken: "refresh", replies: [
            workflowAttempt(run), .init(path: run + "/jobs", body: jobs),
            .init(path: workflowPath, body: "", status: 401),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"fresh"}"#),
            workflowContents(workflow), workflowContents(checks, path: child)
        ], now: { now })
        guard case .actionJobs(let list, _, _, _, _, let graph?) = await model.actions(in: 1, attempt: .init(run: 42, number: nil))
        else { throw HostLinkError.unexpectedReply }
        #expect(graph.fileName == "ci.yml")
        #expect(graph.reason == nil)
        #expect(await transport.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer fresh")
        #expect(await transport.requests.last?.url?.query == "ref=" + String(repeating: "a", count: 40))
        let layout = try #require(ActionJobLayout(graph: graph, jobs: list))
        #expect(layout.columns.map { $0.map(\.port) } == [
            [.job(1)], [.job(2), .job(4)], [.job(3)], [.job(5)], [.placeholder("publish", .notStarted)]
        ])
        #expect(layout.connected(to: .job(1)) == [.job(1), .job(2), .job(4)])
        #expect(layout.connected(to: .job(3)) == [.job(2), .job(3), .job(5)])
        #expect(layout.connected(to: .job(5)) == [.job(3), .job(4), .job(5), .placeholder("publish", .notStarted)])
        let sign = try #require(layout.columns.joined().flatMap(\.rows).first { $0.id == .job(5) })
        #expect(sign.environment == "release-signing")
        #expect(sign.needs == ["Tests / Package", "Tests / Lint"])
        #expect(layout.columns.last?.first?.rows.first?.name == "Publish release")
    }

    @Test func reopeningAPartialGraphRetriesOnlyTheMissingCalledWorkflow() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42/attempts/1"
        let attempt = ActionAttempt(run: 42, number: 1)
        let sha = String(repeating: "a", count: 40)
        let release = ".github/workflows/release.yml"
        let workflow = "jobs:\n  ci:\n    uses: ./.github/workflows/ci.yml\n  sign:\n    needs: ci\n"
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path, body: #"{"status":"completed","path":"\#(release)","head_sha":"\#(sha)"}"#),
            .init(path: path + "/jobs", body: #"{"jobs":[{"id":1,"name":"ci / Build","status":"completed"},{"id":2,"name":"sign","status":"completed"}]}"#),
            workflowContents(workflow, path: "/repositories/1/contents/" + release),
            .init(path: workflowPath, body: "", status: 503), workflowContents()
        ], now: { now })
        guard case .actionJobs(let jobs, _, _, _, let stamp?, let partial?) = await model.actions(in: 1, attempt: attempt)
        else { throw HostLinkError.unexpectedReply }
        #expect(ActionJobLayout(graph: partial, jobs: jobs)?.unmatched.map(\.id) == [1])
        now = now.advanced(by: .seconds(90))
        guard case .actionJobs(_, _, _, _, stamp, let recovered?) = await model.actions(in: 1, attempt: attempt)
        else { throw HostLinkError.unexpectedReply }
        #expect(recovered.reason == nil)
        #expect(recovered.jobs.first { $0.id == "ci/build" }?.jobIDs == [1])
        #expect(await transport.requests.filter { $0.url?.path == workflowPath }.count == 2)
    }

    @Test func identicalCallerNamesLeaveTheChildUnmatched() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42"
        let caller = """
            jobs:
              first:
                name: Tests
                uses: ./.github/workflows/a.yml
              second:
                name: Tests
                uses: ./.github/workflows/b.yml
            """
        let (model, transport) = try await actionsHost(at: root, replies: [
            workflowAttempt(path),
            .init(path: path + "/jobs", body: #"{"jobs":[{"id":1,"name":"Tests / Build","status":"completed"}]}"#),
            workflowContents(caller)
        ])
        guard case .actionJobs(let jobs, _, _, _, _, let graph?) = await model.actions(in: 1, attempt: .init(run: 42, number: nil))
        else { throw HostLinkError.unexpectedReply }
        #expect(jobs.map(\.id) == [1])
        #expect(graph.jobs.map(\.jobIDs) == [nil, nil])
        #expect(await transport.requests.last?.url?.path == workflowPath)
    }

    @Test func overlappingCallerNamesResolveAfterReadingTheShorterPrefix() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42"
        let caller = """
            jobs:
              ios:
                name: Test / iOS
                uses: ./.github/workflows/checks.yml
              test:
                name: Test
                uses: ./.github/workflows/checks.yml
            """
        let jobs = #"{"jobs":[{"id":1,"name":"Test / iOS / Build","status":"completed"},{"id":2,"name":"Test / Build","status":"completed"}]}"#
        let (model, _) = try await actionsHost(at: root, replies: [
            workflowAttempt(path), .init(path: path + "/jobs", body: jobs), workflowContents(caller),
            workflowContents(path: "/repositories/1/contents/.github/workflows/checks.yml")
        ])
        guard case .actionJobs(_, _, _, _, _, let graph?) = await model.actions(in: 1, attempt: .init(run: 42, number: nil))
        else { throw HostLinkError.unexpectedReply }
        #expect(graph.jobs.first { $0.id == "ios/build" }?.jobIDs == [1])
        #expect(graph.jobs.first { $0.id == "test/build" }?.jobIDs == [2])
    }

    @Test func refreshingALiveGraphKeepsAllCalledWorkflowsInTheCache() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = "/repositories/1/actions/runs/42"
        let calls = 1...32
        let workflow = "jobs:\n" + calls.map { "  test\($0):\n    uses: ./.github/workflows/test\($0).yml\n" }.joined()
        let files = calls.map { workflowContents(path: "/repositories/1/contents/.github/workflows/test\($0).yml") }
        let rows = calls.map { #"{"id":\#($0),"name":"test\#($0) / Build","status":"in_progress"}"# }
        let jobs = GitHubTestTransport.Reply(path: run + "/jobs", body: #"{"jobs":[\#(rows.joined(separator: ","))]}"#)
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            workflowAttempt(run), jobs, workflowContents(workflow)
        ] + files + [workflowAttempt(run), jobs], now: { now })
        for _ in 0..<2 {
            guard case .actionJobs(_, _, _, _, _, let graph?) = await model.actions(in: 1, attempt: .init(run: 42, number: nil))
            else { throw HostLinkError.unexpectedReply }
            #expect(graph.reason == nil)
            now = now.advanced(by: .seconds(10))
        }
        #expect(await transport.requests.filter { $0.url?.path.contains("/contents/") == true }.count == 1 + calls.count)
    }

    @Test func clientsReadOneWorkflowPerCommitAndMatchTheLatestJobs() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = "/repositories/1/actions/runs/42"
        let next = "/repositories/1/actions/runs/43"
        let latest = ActionAttempt(run: 42, number: nil)
        let build = #"{"id":1,"name":"Build","status":"completed"}"#
        let both = #"{"jobs":[\#(build),{"id":2,"name":"test","status":"queued"}]}"#
        let other = String(repeating: "b", count: 40)
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            workflowAttempt(run),
            .init(path: run + "/jobs", body: #"{"jobs":[\#(build)]}"#),
            workflowContents(),
            .init(path: run, body: "", status: 304),
            .init(path: run + "/jobs", body: both),
            workflowAttempt(run + "/attempts/2"),
            .init(path: run + "/attempts/2/jobs", body: #"{"jobs":[{"id":3,"name":"test","status":"queued"}]}"#),
            workflowAttempt(next, sha: other),
            .init(path: next + "/jobs", body: both),
            workflowContents()
        ], now: { now })
        async let first = model.actions(in: 1, attempt: latest)
        async let second = model.actions(in: 1, attempt: latest)
        guard case .actionJobs(_, "in_progress", nil, 10, let readAt?, let initial?) = await first,
              case .actionJobs(_, _, _, 10, readAt, initial) = await second else { throw HostLinkError.unexpectedReply }
        #expect(initial.jobs.map(\.jobIDs) == [[1], []])
        now = now.advanced(by: .seconds(10))
        guard case .actionJobs(_, _, _, 10, _, let updated?) = await model.actions(in: 1, attempt: latest),
              case .actionJobs(_, _, _, 10, _, let rerun?) = await model.actions(in: 1, attempt: .init(run: 42, number: 2)),
              case .actionJobs(_, _, _, 10, _, updated) = await model.actions(in: 1, attempt: .init(run: 43, number: nil)) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(updated.jobs.map(\.jobIDs) == [[1], [2]])
        #expect(updated.jobs.last?.needs == ["build"])
        #expect(rerun.jobs.map(\.jobIDs) == [[], [3]])
        let requests = await transport.requests.filter { $0.url?.path == workflowPath }
        #expect(requests.map { $0.url?.query } == ["ref=" + String(repeating: "a", count: 40), "ref=" + other])
    }

    @Test func workflowReadRetriesWithTheRefreshedTokenAndCachesTheDefinitions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42"
        let other = "/repositories/1/actions/runs/43"
        let attempt = ActionAttempt(run: 42, number: nil)
        let jobs = GitHubTestTransport.Reply(path: path + "/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"completed"}]}"#)
        let refresh = "/login/oauth/access_token"
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, refreshToken: "refresh", replies: [
            workflowAttempt(path), jobs,
            .init(path: workflowPath, body: "", status: 401),
            .init(path: refresh, body: #"{"access_token":"fresh"}"#, beforeReply: {
                for await _ in pending { break }
            }),
            workflowAttempt(other),
            .init(path: other + "/jobs", body: #"{"jobs":[{"id":2,"name":"test","status":"queued"}]}"#),
            workflowContents(),
            workflowAttempt(path), jobs
        ], now: { now })
        let first = Task { await model.actions(in: 1, attempt: attempt) }
        try await waitUntil { await transport.requests.last?.url?.path == refresh }
        let second = Task { await model.actions(in: 1, attempt: .init(run: 43, number: nil)) }
        try await waitUntil { await transport.requests.last?.url?.path == other + "/jobs" }
        release.yield(())
        guard case .actionJobs(_, _, _, 10, _, let graph?) = await first.value,
              case .actionJobs(_, _, _, 10, _, let shared?) = await second.value else { throw HostLinkError.unexpectedReply }
        #expect(graph.jobs.map(\.jobIDs) == [[1], []])
        #expect(graph.jobs.last?.needs == ["build"])
        #expect(graph.reason == nil)
        #expect(shared.jobs.map(\.jobIDs) == [[], [2]])
        now = now.advanced(by: .seconds(90))
        guard case .actionJobs(_, _, _, 10, _, graph) = await model.actions(in: 1, attempt: attempt)
        else { throw HostLinkError.unexpectedReply }
        let requests = await transport.requests
        #expect(requests.filter { $0.url?.path == refresh }.count == 1)
        let files = requests.filter { $0.url?.path == workflowPath }
        #expect(files.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer token", "Bearer fresh"])
    }

    @Test(arguments: [(403, GitHubClient.WorkflowFailure.accessDenied, 900), (404, .missing, 900), (500, .unavailable, 90)])
    func workflowFailuresKeepJobsAndWaitToRetry(status: Int, failure: GitHubClient.WorkflowFailure, interval: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42/attempts/2"
        let attempt = ActionAttempt(run: 42, number: 2)
        let jobs = GitHubTestTransport.Reply(path: path + "/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"completed"}]}"#)
        let start = ContinuousClock.now
        var now = start
        let (model, transport) = try await actionsHost(at: root, replies: [
            workflowAttempt(path), jobs,
            .init(path: workflowPath, body: #"{"message":"private text"}"#, status: status),
            workflowAttempt(path), jobs,
            workflowAttempt(path), jobs, workflowContents()
        ], now: { now })
        for elapsed in [0, interval - 10] {
            now = start.advanced(by: .seconds(elapsed))
            guard case .actionJobs(let list, "in_progress", nil, 10, _, let graph?) = await model.actions(in: 1, attempt: attempt)
            else { throw HostLinkError.unexpectedReply }
            #expect(list.map(\.name) == ["Build"])
            #expect(graph == .unavailable(failure.rawValue))
        }
        #expect(await transport.requests.filter { $0.url?.path == workflowPath }.count == 1)
        now = start.advanced(by: .seconds(interval))
        guard case .actionJobs(_, _, _, 10, _, let graph?) = await model.actions(in: 1, attempt: attempt)
        else { throw HostLinkError.unexpectedReply }
        #expect(graph.jobs.first?.jobIDs == [1])
        #expect(await transport.requests.filter { $0.url?.path == workflowPath }.count == 2)
    }

    @Test(arguments: [503, 401])
    func reopeningACompletedAttemptRetriesOnlyTheWorkflowFile(status: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42/attempts/1"
        let attempt = ActionAttempt(run: 42, number: 1)
        let sha = String(repeating: "a", count: 40)
        var now = ContinuousClock.now
        let refresh = "/login/oauth/access_token"
        let failed = GitHubTestTransport.Reply(path: workflowPath, body: "", status: status)
        let retry: [GitHubTestTransport.Reply] = status == 401 ? [
            .init(path: refresh, body: #"{"access_token":"fresh","refresh_token":"next"}"#), failed
        ] : []
        let (model, transport) = try await actionsHost(at: root, refreshToken: "refresh", replies: [
            .init(path: path, body: #"{"status":"completed","path":".github/workflows/ci.yml","head_sha":"\#(sha)"}"#),
            .init(path: path + "/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"completed"}]}"#),
            failed
        ] + retry + [workflowContents()], now: { now })
        guard case .actionJobs(let jobs, _, _, nil, let checked?, let failure?) = await model.actions(in: 1, attempt: attempt)
        else { throw HostLinkError.unexpectedReply }
        #expect(jobs.map(\.id) == [1])
        #expect(failure == .unavailable(GitHubClient.WorkflowFailure.unavailable.rawValue))
        let paths = [path, path + "/jobs", workflowPath] + retry.map(\.path)
        #expect(await transport.requests.dropFirst(2).map { $0.url?.path } == paths)
        now = now.advanced(by: .seconds(89))
        guard case .actionJobs(_, _, _, nil, checked, failure) = await model.actions(in: 1, attempt: attempt)
        else { throw HostLinkError.unexpectedReply }
        now = now.advanced(by: .seconds(1))
        guard case .actionJobs(_, _, _, nil, checked, let graph?) = await model.actions(in: 1, attempt: attempt)
        else { throw HostLinkError.unexpectedReply }
        #expect(graph.jobs.first?.jobIDs == [1])
        #expect(await transport.requests.dropFirst(2).map { $0.url?.path } == paths + [workflowPath])
    }

    @Test func invalidWorkflowMetadataDoesNotHideJobs() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42"
        let now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path, body: #"{"status":"waiting","path":false,"head_sha":12}"#),
            .init(path: path + "/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"queued"}]}"#)
        ], now: { now })
        guard case .actionJobs(let jobs, "waiting", _, 30, _, let graph?) =
            await model.actions(in: 1, attempt: .init(run: 42, number: nil)) else { throw HostLinkError.unexpectedReply }
        #expect(jobs.map(\.name) == ["Build"])
        #expect(graph.jobs.isEmpty && graph.reason != nil)
        #expect(await transport.requests.count == 4)
    }

    @Test(arguments: ["other/repo/.github/workflows/ci.yml", ".github/workflows/ci.yml@main",
                      ".github/workflows/../ci.yml", ".github/workflows/sub/ci.yaml",
                      ".github/workflows/ci.txt", ".github/workflows/%2Fremote.yml"])
    func workflowReadsStayInTheSelectedRepository(file: String) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42"
        let (model, transport) = try await actionsHost(at: root, replies: [
            workflowAttempt(path, file: file), .init(path: path + "/jobs", body: #"{"jobs":[]}"#)
        ])
        guard case .actionJobs(_, _, _, _, _, let graph?) = await model.actions(in: 1, attempt: .init(run: 42, number: nil))
        else { throw HostLinkError.unexpectedReply }
        #expect(graph.jobs.isEmpty && graph.reason != nil)
        #expect(await transport.requests.count == 4)
    }

    @Test(arguments: [false, true], [false, true])
    func workflowReadsAreDiscardedOnSignOutOrAccountChange(signOut: Bool, duringRetry: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42"
        let attempt = ActionAttempt(run: 42, number: nil)
        let account = signOut ? 1 : 2
        let jobs = GitHubTestTransport.Reply(path: path + "/jobs", body: #"{"jobs":[]}"#)
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var file = workflowContents()
        var replies = [workflowAttempt(path), jobs]
        if duringRetry {
            replies.append(.init(path: workflowPath, body: "", status: 401))
            replies.append(.init(path: "/login/oauth/access_token", body: #"{"access_token":"fresh"}"#))
            file.beforeReply = { for await _ in pending { break } }
        }
        let (model, transport) = try await actionsHost(at: root, refreshToken: "refresh", replies: replies + [
            file,
            .init(path: "/login/device/code", body: #"{"device_code":"device","user_code":"CODE","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"next"}"#),
            .init(path: "/user", body: #"{"id":\#(account),"login":"owner"}"#),
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":true,"visibility":"private"}]}"#),
            workflowAttempt(path), jobs, workflowContents()
        ])
        let read = Task { await model.actions(in: 1, attempt: attempt) }
        if duringRetry {
            try await waitUntil { await transport.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer fresh" }
        } else {
            guard case .actionJobs = await read.value else { throw HostLinkError.unexpectedReply }
        }
        if signOut {
            await model.signOut(confirmedLogin: "owner")
            guard case .refused = await model.actions(in: 1, attempt: attempt) else { throw HostLinkError.unexpectedReply }
        }
        model.signIn(opensBrowser: false)
        try await waitUntil { !model.isConnecting }
        #expect(model.account?.id == account)
        if duringRetry {
            release.yield(())
            guard case .refused = await read.value else { throw HostLinkError.unexpectedReply }
        }
        guard case .actionJobs = await model.actions(in: 1, attempt: attempt) else { throw HostLinkError.unexpectedReply }
        let requests = await transport.requests.filter { $0.url?.path == workflowPath }
        let expected = duringRetry ? ["Bearer token", "Bearer fresh", "Bearer next"] : ["Bearer token", "Bearer next"]
        #expect(requests.map { $0.value(forHTTPHeaderField: "Authorization") } == expected)
    }

    @Test func deselectionDiscardsAnInFlightWorkflowRead() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42"
        let attempt = ActionAttempt(run: 42, number: nil)
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var file = workflowContents()
        file.beforeReply = { for await _ in pending { break } }
        let jobs = GitHubTestTransport.Reply(path: path + "/jobs", body: #"{"jobs":[]}"#)
        let caller = """
            jobs:
              first:
                uses: ./.github/workflows/ci.yml
              second:
                uses: ./.github/workflows/next.yml
            """
        let children = #"{"jobs":[{"id":1,"name":"first / Build","status":"completed"},{"id":2,"name":"second / Build","status":"queued"}]}"#
        let (model, transport) = try await actionsHost(at: root, replies: [
            workflowAttempt(path, file: ".github/workflows/caller.yml"), .init(path: path + "/jobs", body: children),
            workflowContents(caller, path: "/repositories/1/contents/.github/workflows/caller.yml"), file,
            workflowAttempt(path), jobs, workflowContents()
        ])
        let read = Task { await model.actions(in: 1, attempt: attempt) }
        let expected = workflowPath
        try await waitUntil { await transport.requests.last?.url?.path == expected }
        try model.saveSelection([])
        try model.saveSelection([1])
        release.yield(())
        guard case .refused = await read.value,
              case .actionJobs(_, _, _, _, _, let graph?) = await model.actions(in: 1, attempt: attempt)
        else { throw HostLinkError.unexpectedReply }
        #expect(await !transport.requests.contains { $0.url?.path.hasSuffix("/next.yml") == true })
        #expect(graph.jobs.map(\.id) == ["build", "test"])
        #expect(await transport.requests.filter { $0.url?.path == workflowPath }.count == 2)
    }

    @Test func reopeningTheLatestCompletedAttemptChecksForARerunAfterThirtySeconds() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = "/repositories/1/actions/runs/42"
        let latest = ActionAttempt(run: 42, number: nil)
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: run, body: #"{"run_attempt":1,"status":"completed","conclusion":"success"}"#),
            .init(path: run + "/attempts/1/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"completed"}]}"#),
            .init(path: run, body: #"{"run_attempt":2,"status":"in_progress"}"#),
            .init(path: run + "/attempts/2/jobs", body: #"{"jobs":[{"id":2,"name":"Build","status":"in_progress"}]}"#)
        ], now: { now })
        guard case .actionJobs(_, "completed", "success", nil, let readAt?, _) = await model.actions(in: 1, attempt: latest) else {
            throw HostLinkError.unexpectedReply
        }
        now = now.advanced(by: .seconds(29))
        guard case .actionJobs(_, "completed", "success", nil, readAt, _) = await model.actions(in: 1, attempt: latest) else {
            throw HostLinkError.unexpectedReply
        }
        now = now.advanced(by: .seconds(1))
        guard case .actionJobs(let jobs, "in_progress", nil, 10, _, _) = await model.actions(in: 1, attempt: latest) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(jobs.map(\.id) == [2])
        #expect(await transport.requests.filter { $0.url?.path == run }.count == 2)
    }

    @Test func aCompletedAttemptSurvivesAQuotaPauseUntilTheMacBecomesManaged() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42/attempts/1"
        let attempt = ActionAttempt(run: 42, number: 1)
        let reset = Int(Date().timeIntervalSince1970) + 600
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path, body: #"{"status":"completed","conclusion":"success"}"#),
            .init(path: path + "/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"completed"}]}"#,
                  headers: ["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "500", "X-RateLimit-Reset": String(reset)])
        ], now: { now })
        guard case .actionJobs(_, "completed", "success", nil, let readAt?, _) = await model.actions(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        now = now.advanced(by: .seconds(31))
        guard case .actionJobs(let jobs, "completed", "success", nil, readAt, _) = await model.actions(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(jobs.map(\.id) == [1])

        let store = MemorySecretStore()
        let coordinator = HostPairing(id: UUID(), name: "Coordinator", key: nil)
        try store.write(JSONEncoder().encode(HostManagement.Record(hostID: UUID(), coordinator: coordinator)))
        let management = HostManagement(store: store, name: "Runner", advertises: false)
        model.management = management
        model.managementChanged()
        await management.stopManagement()
        guard case .refused(let reason) = await model.actions(in: 1, attempt: attempt) else { throw HostLinkError.unexpectedReply }
        #expect(reason.contains("rate limit"))
        #expect(await transport.requests.filter { $0.url?.path.hasPrefix(path) == true }.count == 2)
    }

    @Test func queueQuotaPausesActionsAcrossRepositoriesWithoutChangingTheLastReadTime() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let reset = Int(Date().timeIntervalSince1970) + 600
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, repositoryIDs: [1, 2], replies: [
            .init(path: path, body: #"{"workflow_runs":[]}"#),
            .init(path: "/repositories/2/actions/runs", body: #"{"workflow_runs":[]}"#,
                  headers: ["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "500", "X-RateLimit-Reset": String(reset)])
        ], now: { now })
        guard case .actionRuns(_, 30, let readAt?) = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        guard case .actionRuns = await model.actions(in: 2, attempt: nil) else { throw HostLinkError.unexpectedReply }
        for elapsed in [0, 30] {
            now = now.advanced(by: .seconds(elapsed))
            guard case .actionRuns(_, let delay?, readAt) = await model.actions(in: 1, attempt: nil) else {
                throw HostLinkError.unexpectedReply
            }
            #expect((590...600).contains(delay))
        }
        #expect(await transport.requests.filter { $0.url?.path.contains("/actions/") == true }.count == 2)
    }

    @Test func aRateLimitDuringPaginationKeepsTheWholePreviousAttempt() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42/attempts/1"
        let attempt = ActionAttempt(run: 42, number: 1)
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path, body: #"{"status":"waiting"}"#),
            .init(path: path + "/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"waiting"}]}"#),
            .init(path: path, body: #"{"status":"completed","conclusion":"failure"}"#),
            .init(path: path + "/jobs", body: #"{"jobs":[]}"#, headers: ["Link": "<next>; rel=\"next\""]),
            .init(path: path + "/jobs", body: "{}", status: 429, headers: ["Retry-After": "120"])
        ], now: { now })
        guard case .actionJobs(_, "waiting", nil, 30, let readAt?, _) = await model.actions(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        now = now.advanced(by: .seconds(30))
        guard case .actionJobs(let jobs, "waiting", nil, let delay?, readAt, _) = await model.actions(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(jobs.map(\.id) == [1])
        #expect((110...120).contains(delay))
        #expect(await transport.requests.filter { $0.url?.path.contains("/actions/") == true }.count == 5)
    }

    @Test func deniedRunListsDiscardCachedJobsOnlyForThatRepository() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let attempt = ActionAttempt(run: 42, number: 1)
        let reset = Int(Date().timeIntervalSince1970) + 600
        let (model, transport) = try await actionsHost(at: root, repositoryIDs: [1, 2], replies: [
            .init(path: "/repositories/2/actions/runs", body: #"{"workflow_runs":[]}"#),
            .init(path: path + "/42/attempts/1", body: #"{"status":"in_progress"}"#),
            .init(path: path + "/42/attempts/1/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"in_progress"}]}"#),
            .init(path: path, body: #"{"message":"Forbidden"}"#, status: 403,
                  headers: ["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "500", "X-RateLimit-Reset": String(reset)])
        ])
        guard case .actionRuns(_, _, let readAt?) = await model.actions(in: 2, attempt: nil),
              case .actionJobs(let jobs, _, _, _, _, _) = await model.actions(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(jobs.map(\.id) == [1])
        guard case .refused(let denial) = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(denial.contains("403"))
        guard case .refused(let message) = await model.actions(in: 1, attempt: attempt),
              case .actionRuns(_, _, readAt) = await model.actions(in: 2, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(message.contains("rate limit"))
        #expect(await transport.requests.filter { $0.url?.path.contains("/actions/") == true }.count == 4)
    }

    @Test func workflowConditionsDoNotUseAnotherAccountsRepositoryList() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, _) = try await actionsHost(at: root, replies: [
            .init(path: "/login/device/code", body: #"{"device_code":"device","user_code":"CODE","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"next"}"#),
            .init(path: "/user", body: #"{"id":2,"login":"other"}"#),
            .init(path: "/user/installations", body: "{}", status: 503),
            .init(path: "/user/installations", body: #"{"installations":[{"id":20}]}"#),
            .init(path: "/user/installations/20/repositories", body: #"{"repositories":[{"id":2,"full_name":"owner/Project1","owner":{"id":42}}]}"#)
        ])
        #expect(model.workflowRepository(for: "owner/Project1")?.id == 1)
        model.signIn(opensBrowser: false)
        try await waitUntil { !model.isConnecting }
        #expect(model.account?.id == 2)
        #expect(model.workflowRepository(for: "owner/Project1") == nil)
        #expect(await model.compilationCacheRepositoryID(for: "owner/Project1") == 1)
        await model.reloadRepositories()
        #expect(model.workflowRepository(for: "owner/Project1") == .init(id: 2, ownerID: 42, isPrivate: nil))
    }

    @Test func repositoryPaneRefreshesOnOpenActivationAndRefreshWithoutLosingEdits() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let listings = (2...4).flatMap { id -> [GitHubTestTransport.Reply] in
            [
                .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
                .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":\#(id),"full_name":"team/App\#(id)","private":true,"visibility":"private"}]}"#),
            ]
        }
        let (github, transport) = try await actionsHost(at: root, replies: listings + [
            .init(path: "/user/installations", body: #"{"message":"No access."}"#, status: 403),
        ])
        let settings = HostSettingsModel(installation: HostInstallation(homeDirectory: root), github: github,
            management: HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false),
            managedMacs: PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false),
            installedXcodes: { [] })
        defer { await closeAuditLogs(settings) }
        let window = serviceWindow(settings, pane: .github)
        let pane = try #require(window.panes?.repositories(.privateRunners))
        window.start()
        defer { window.stop() }
        window.becameActive()
        window.pane = .settings(.repositories(.privateRunners))
        try await waitUntil { pane.repositories.last?.id == 2 }
        pane.selection = []
        window.becameActive()
        try await waitUntil { pane.repositories.last?.id == 3 }
        window.refresh()
        try await waitUntil { pane.repositories.last?.id == 4 }
        #expect(pane.selection.isEmpty && pane.canSave)
        pane.revert()
        window.refresh()
        try await waitUntil { github.errorMessage != nil }
        #expect(pane.repositoryMessages.first?.contains("No access.") == true)
        #expect(!pane.canRetryRegistration)
        #expect(await transport.requests.count == 9)
    }

    @Test func reloadingRepositoriesDiscardsActionsOnlyForRepositoriesGitHubNoLongerLists() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let attempt = ActionAttempt(run: 42, number: 1)
        let reset = Int(Date().timeIntervalSince1970) + 600
        let (model, transport) = try await actionsHost(at: root, repositoryIDs: [1, 2], replies: [
            .init(path: path, body: #"{"workflow_runs":[]}"#),
            .init(path: path + "/42/attempts/1", body: #"{"status":"in_progress"}"#),
            .init(path: path + "/42/attempts/1/jobs", body: #"{"jobs":[{"id":1,"name":"Build","status":"in_progress"}]}"#),
            .init(path: "/repositories/2/actions/runs", body: #"{"workflow_runs":[]}"#,
                  headers: ["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "500", "X-RateLimit-Reset": String(reset)]),
            .init(path: "/user/installations", body: "{}", status: 503),
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":2,"full_name":"owner/Project2","private":true,"visibility":"private"}]}"#)
        ])
        guard case .actionRuns(_, _, let runsAt?) = await model.actions(in: 1, attempt: nil),
              case .actionJobs(_, _, _, _, let jobsAt?, _) = await model.actions(in: 1, attempt: attempt),
              case .actionRuns(_, _, let otherAt?) = await model.actions(in: 2, attempt: nil) else {
            throw HostLinkError.unexpectedReply
        }

        await model.reloadRepositories()
        #expect(model.errorMessage?.contains("503") == true)
        guard case .actionRuns(_, _, runsAt) = await model.actions(in: 1, attempt: nil),
              case .actionJobs(_, _, _, _, jobsAt, _) = await model.actions(in: 1, attempt: attempt) else {
            throw HostLinkError.unexpectedReply
        }

        await model.reloadRepositories()
        #expect(model.repositories.map(\.id) == [2])
        #expect(model.savedRepositoryIDs == [1, 2])
        for requestedAttempt in [nil, attempt] {
            let reply = await model.actions(in: 1, attempt: requestedAttempt)
            guard case .refused(let message) = reply else {
                Issue.record("Expected a rate limit refusal, got \(reply).")
                continue
            }
            #expect(message.contains("rate limit"))
        }
        guard case .actionRuns(_, _, otherAt) = await model.actions(in: 2, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(await transport.requests.filter { $0.url?.path.contains("/actions/") == true }.count == 4)
    }

    @Test func missingAttemptDiscardsTheRunListAndItsValidator() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path, body: #"{"workflow_runs":[]}"#, headers: ["ETag": "\"before\""]),
            .init(path: path + "/42/attempts/1", body: #"{"message":"Not Found"}"#, status: 404),
            .init(path: path, body: #"{"workflow_runs":[]}"#)
        ])
        guard case .actionRuns = await model.actions(in: 1, attempt: nil),
              case .refused(let denial) = await model.actions(in: 1, attempt: .init(run: 42, number: 1)),
              case .actionRuns = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(denial.contains("404"))
        let requests = await transport.requests.filter { $0.url?.path == path }
        #expect(requests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, nil])
    }

    @Test func changingAccountsDiscardsActionsAndTheirValidators() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path, body: #"{"workflow_runs":[]}"#, headers: ["ETag": "\"before\""]),
            .init(path: "/login/device/code", body: #"{"device_code":"device","user_code":"CODE","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"other"}"#),
            .init(path: "/user", body: #"{"id":2,"login":"other"}"#),
            .init(path: "/user/installations", body: #"{"installations":[]}"#),
            .init(path: path, body: #"{"workflow_runs":[]}"#)
        ])
        guard case .actionRuns = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        model.signIn(opensBrowser: false)
        try await waitUntil { !model.isConnecting }
        #expect(model.account?.id == 2)
        guard case .actionRuns = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        let requests = await transport.requests.filter { $0.url?.path == path }
        #expect(requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer token", "Bearer other"])
        #expect(requests.last?.value(forHTTPHeaderField: "If-None-Match") == nil)
        await model.signOut(confirmedLogin: "other")
        guard case .refused = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
    }

    @Test(arguments: [false, true])
    func removingTheSelectionOrStoppingTheCoordinatorDiscardsCachedAndInFlightActions(shutDown: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs"
        let attempt = path + "/42/attempts/1"
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let (model, transport) = try await actionsHost(at: root, replies: [
            .init(path: path, body: #"{"workflow_runs":[]}"#, headers: ["ETag": "\"before\""]),
            .init(path: attempt, body: #"{"status":"in_progress"}"#, beforeReply: {
                for await _ in pending { break }
            }),
            .init(path: path, body: #"{"workflow_runs":[]}"#)
        ])
        guard case .actionRuns = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        let jobs = Task { await model.actions(in: 1, attempt: .init(run: 42, number: 1)) }
        try await waitUntil { await transport.requests.last?.url?.path == attempt }
        if shutDown {
            await model.shutDown()
        } else {
            try model.saveSelection([])
            try model.saveSelection([1])
        }
        release.yield(())
        guard case .refused(let reason) = await jobs.value else { throw HostLinkError.unexpectedReply }
        #expect(reason == GitHubError.authenticationChanged.localizedDescription)
        let runs = await model.actions(in: 1, attempt: nil)
        if shutDown {
            guard case .refused = runs else { throw HostLinkError.unexpectedReply }
            return
        }
        guard case .actionRuns = runs else { throw HostLinkError.unexpectedReply }
        let requests = await transport.requests.filter { $0.url?.path.hasPrefix(path) == true }
        #expect(requests.compactMap { $0.url?.path } == [path, attempt, path])
        #expect(requests.last?.value(forHTTPHeaderField: "If-None-Match") == nil)
    }

    @Test func completedAttemptsDoNotAccumulateAcrossClients() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/repositories/1/actions/runs/42/attempts/"
        let replies = (Array(1...31) + [1]).flatMap { number -> [GitHubTestTransport.Reply] in
            let attempt = path + String(number)
            return [
                .init(path: attempt, body: #"{"status":"completed","conclusion":"success"}"#),
                .init(path: attempt + "/jobs", body: #"{"jobs":[]}"#)
            ]
        }
        var now = ContinuousClock.now
        let (model, transport) = try await actionsHost(at: root, replies: replies, now: { now })
        // Reopening the oldest attempt doesn't make it the most recently checked.
        for number in Array(1...30) + [1, 31, 1] {
            let reply = await model.actions(in: 1, attempt: .init(run: 42, number: number))
            guard case .actionJobs(_, "completed", "success", nil, _, _) = reply else { throw HostLinkError.unexpectedReply }
            now = now.advanced(by: .milliseconds(1))
        }
        let requests = await transport.requests.filter { $0.url?.path.hasPrefix(path) == true }
        #expect(requests.compactMap { $0.url?.path } == replies.map(\.path))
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
            await model.signOut(confirmedLogin: "owner")
            do {
                _ = try await model.acceptNativeJob(status.repository.id)
                Issue.record("A disconnected coordinator authorized a new job.")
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
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"},{"id":2,"full_name":"owner/Other","private":false,"visibility":"public","owner":{"id":42}},{"id":3,"full_name":"owner/Legacy","private":true,"visibility":"private"}]}"#),
        ])
        let client = await transport.client
        let model = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store))
        await model.restore()
        try model.saveSelection([1, 2, 3])
        #expect(model.report.changedVisibility == [1])
        #expect(model.report.selectionSummary(in: .privateRunners) == "2 selected · 1 awaiting approval")
        #expect(model.report.selectionSummary(in: .publicRunners) == "1 selected")
        #expect(Set(model.publicPlan(for: UUID()).repositories.map(\.id)) == [2, 3])
        #expect(model.compilerScope(repository: 2, isPublic: nil) == CompilerScope(repository: 2, owner: 42, isPublic: true))
        #expect(model.compilerScope(repository: 2, isPublic: false) == nil)
        #expect(throws: HostSettingsError.self) { try model.signingRepository(2, publicVM: false) }
        #expect(try model.signingRepository(2, publicVM: true).id == 2)
        #expect(try GitHubHostConfiguration.load(from: record).repositories.first == saved)
        await #expect(throws: HostSettingsError.self) { try await model.acceptNativeJob(1) }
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
        #expect(model.report.registrationNeedsRetry)
        store.remove()
        await model.reloadRepositories()
        #expect(model.report.errorMessage == nil)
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
        var replies = listing
        if visibility == "private" {
            let busy = GitHubTestTransport.Reply(
                path: "/repos/owner/Unlinked/actions/runners",
                body: #"{"runners":[{"id":7,"name":"existing","status":"online","busy":true,"labels":[]}]}"#
            )
            replies += listing + [busy, busy, .init(path: "/user/installations", body: #"{"installations":[]}"#)]
        } else if visibility == "public" {
            replies += listing + [
                runners, runners, .init(path: "/repos/owner/Unlinked/actions/runners/7", body: #"{"message":"Access denied"}"#, status: 403),
            ]
        }
        let transport = GitHubTestTransport(replies + listing + [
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
        let settings = HostSettingsModel(installation: installation, github: model,
            management: HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false),
            managedMacs: PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false),
            installedXcodes: { [] })
        defer { await closeAuditLogs(settings) }
        let panes = try #require(serviceWindow(settings).panes)
        if visibility == "private" {
            await model.synchronize()
            let pane = panes.repositories(.privateRunners)
            let row = try #require(pane.repositoryRows.first)
            #expect(row.selected == false && row.status == "Removing…")
            await model.reloadRepositories()
            #expect(pane.repositoryRows.isEmpty)
            let unlisted = try #require(panes.repositories(.other).repositoryRows.first)
            #expect(unlisted.id == row.id && unlisted.selected == nil && unlisted.status == "Removing…")
        } else if visibility == "public" {
            model.applyRepositorySelection(nil)
            try await waitForObservation { !model.isSavingSelection }
            let pane = panes.repositories(.publicRunners)
            let row = try #require(pane.repositoryRows.first)
            let problem = try #require(model.runnerStatuses.first?.errorMessage)
            #expect(problem.contains("Access denied"))
            #expect(row.details.contains { $0.contains("Deselect and save") })
            #expect(row.details.contains(problem))
            #expect(!pane.repositoryMessages.contains(problem) && pane.canRetryRegistration)
        }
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
        #expect(model.report.errorMessage?.contains("Could not load repositories") == true)
        await model.signOut(confirmedLogin: "owner")
        #expect(store.read() == nil)
        #expect(model.report.errorMessage == nil)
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
        ] + listing + listing + listing)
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
            #expect(error.message.contains("⌘R"))
        }
        #expect(try Data(contentsOf: record) == unreadable)
        let message = try #require(model.report.configurationReadError)
        let settings = HostSettingsModel(installation: installation, github: model,
            management: HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false),
            managedMacs: PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false),
            installedXcodes: { [] })
        defer { await closeAuditLogs(settings) }
        let window = serviceWindow(settings)
        let panes = try #require(window.panes)
        let pane = panes.repositories(.privateRunners)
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
        let other = panes.repositories(.other)
        let scope = try #require(panes.repositoryScopes.first { $0 == .other })
        #expect(pane.selection.isEmpty)
        #expect(other.selection == [saved.id])
        pane.selection = [choice.id]
        other.selection = []
        pane.revert()
        #expect(pane.selection.isEmpty && other.hasEdits)
        model.storageIsReady = false
        pane.selection = [choice.id]
        try #require(pane.canSave)
        pane.save()
        try await waitForObservation { !pane.isSaving && !model.isSavingSelection }
        #expect(!pane.hasEdits && other.hasEdits)
        expected.repositories.append(choice)
        #expect(try GitHubHostConfiguration.load(from: record) == expected)

        window.pane = .settings(.repositories(scope))
        #expect(window.title == "Repositories")
        try #require(other.canSave)
        other.save()
        try await waitForObservation { !other.isSaving && !model.isSavingSelection }
        expected.repositories = [choice]
        expected.viewOnly = []
        expected.unlinkedRepositories = [saved, removed]
        #expect(try GitHubHostConfiguration.load(from: record) == expected)
        #expect(!panes.contains(.settings(.repositories(scope))))
        #expect(window.shownPane == .settings(.repositories(.privateRunners)))
        try await waitUntil { window.pane == .settings(.repositories(.privateRunners)) }
        #expect(pane.github?.errorMessage?.contains("pending until storage is ready") == true)
        #expect(pane.canRetryRegistration)
        await model.reloadRepositories()
        #expect(pane.repositoryMessages == [GitHubReport.pendingRegistration])
        #expect(pane.canRetryRegistration)

        // An inaccessible registration alone brings Other back, with no switches to save.
        model.storageIsReady = true
        await model.synchronize()
        #expect(!pane.repositoryMessages.contains(GitHubReport.pendingRegistration))
        #expect(panes.contains(.settings(.repositories(scope))))
        #expect(window.shownPane == .settings(.repositories(.privateRunners)))
        #expect(other.repositories.isEmpty && !other.showsSave && other.canRetryRegistration)
        #expect(other.unlisted.map(\.id) == [saved.id, removed.id])
        #expect(pane.unlisted.isEmpty)
    }

    @Test func unreadableSettingsBlockCachedActionsUntilReload() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = HostInstallation(homeDirectory: root).hostRoot.appending(path: "github-host.json")
        let store = MemorySecretStore()
        let path = "/repositories/1/actions/runs"
        let listing: [GitHubTestTransport.Reply] = [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project1","private":true,"visibility":"private"}]}"#),
        ]
        let (model, transport) = try await actionsHost(at: root, store: store, replies: [
            .init(path: path, body: #"{"workflow_runs":[]}"#, headers: ["ETag": "\"before\""])
        ] + listing + listing + [
            .init(path: path, body: #"{"workflow_runs":[]}"#)
        ])
        let saved = try Data(contentsOf: record)
        let credentials = try #require(store.read())
        guard case .actionRuns = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }

        await model.signOut(confirmedLogin: "owner")
        try store.write(credentials)
        try Data("invalid".utf8).write(to: record)
        await model.reloadRepositories()
        #expect(model.account?.login == "owner")
        #expect(model.report.configurationReadError != nil)
        #expect(model.savedRepositoryIDs.isEmpty)
        guard case .refused(let reason) = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        #expect(reason.contains("no longer selected"))
        #expect(await transport.requests.filter { $0.url?.path == path }.count == 1)

        try saved.write(to: record)
        await model.reloadRepositories()
        #expect(model.report.configurationReadError == nil)
        #expect(model.savedRepositoryIDs == [1])
        guard case .actionRuns = await model.actions(in: 1, attempt: nil) else { throw HostLinkError.unexpectedReply }
        let requests = await transport.requests.filter { $0.url?.path == path }
        #expect(requests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, nil])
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
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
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
        let stale = RepositoryEdits(scope: .other, login: "previous", added: [], removed: [repository.id])
        model.applyRepositorySelection(stale)
        #expect(model.report.errorMessage?.contains("Could not save the repository selection") == true)
        let removal = RepositoryEdits(scope: .other, login: "owner", added: [], removed: [repository.id])
        model.applyRepositorySelection(removal)
        try await waitForObservation { !model.isSavingSelection }
        #expect(try GitHubHostConfiguration.load(from: record).repositories.isEmpty)
        let message = try #require(model.report.errorMessage)
        #expect(!message.contains("Could not save the repository selection"))
        #expect(message.contains("Network unavailable"))
        #expect(message.contains(GitHubReport.pendingRegistration))
    }

    @Test func applyingLocalLimitPreservesRegistrationSelectionWhileSignedOut() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        let model = HostSettingsModel(installation: installation)
        defer { await closeAuditLogs(model) }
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
