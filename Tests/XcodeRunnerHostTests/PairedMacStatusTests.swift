import AppKit
import ComputeKit
import DistributionKit
import Foundation
import ParameterStoreKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    private func actionsCoordinator(
        at root: URL, repositories: [GitHubRepository] = [.init(id: 1, fullName: "owner/Project")]
    ) async throws -> HostSettingsModel {
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        try GitHubHostConfiguration(repositories: repositories).save(to: installation.hostRoot.appending(path: "github-host.json"))
        let credentials = MemorySecretStore()
        try credentials.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let listing = String(decoding: try JSONEncoder().encode(["repositories": repositories]), as: UTF8.self)
        let client = await GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: listing),
        ]).client
        let coordinator = managedMac(at: root) { installation in
            GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: credentials))
        }
        await coordinator.github.restore()
        return coordinator
    }

    nonisolated private static func workflow(attempt: Int, title: String? = nil) -> ActionRun {
        ActionRun(id: 42, name: "CI", displayTitle: title, runNumber: 7, runAttempt: attempt,
                  event: "push", headBranch: "main", headSha: "abc", status: "completed", conclusion: "success",
                  createdAt: .now, htmlUrl: URL(string: "https://github.com/owner/Project/actions/runs/42")!)
    }

    @Test func actionsKeepUpdatingWhenOnlyTheManagedRunnersReadFails() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await actionsCoordinator(at: root)
        defer { await closeAuditLogs(coordinator) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let reads = Mutex((lists: 0, jobs: 0))
        let firstList = AsyncStream<Void>.makeStream()
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read):
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                guard case .macs(.read(refreshing: nil)) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.refused("Inventory unavailable"))
            case .actions(_, nil):
                let count = reads.withLock { $0.lists += 1; return $0.lists }
                if count == 1 { for await _ in firstList.stream {} }
                let run = Self.workflow(attempt: 1, title: "Build \(count)")
                try await reply(.actionRuns([run], refreshAfter: count == 1 ? 0 : nil))
            case .actions(_, .some):
                let count = reads.withLock { $0.jobs += 1; return $0.jobs }
                if count == 3 { return try await reply(.refused("Jobs unavailable")) }
                let job = ActionJob(id: Int64(count), name: "Test", status: "completed",
                                    conclusion: "success", htmlUrl: nil, steps: nil)
                try await reply(.actionJobs([job], refreshAfter: count == 1 ? 0 : nil))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { firstList.continuation.finish(); server.task.cancel(); await pairing.shutDown() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        #expect(pairing.status(of: shown.id) == .unreachable("Inventory unavailable"))
        #expect(pairing.endpoint(for: shown) == server.endpoint)
        let window = ClientWindowModel(pairing: pairing)
        let browser = window.browser
        browser.source = .github
        browser.start(coordinator: .remote(pairing, shown), jobs: pairing.clientJobs)
        defer { browser.stop() }
        let sources = ActionsView.Source.selected(in: pairing.settings(of: shown.id)?.github)
        let source = try #require(sources.first)
        try await waitUntil { reads.withLock { $0.lists == 1 } }
        #expect(window.loadingRuns(in: sources))
        #expect(!window.waitingForCoordinator)
        firstList.continuation.finish()
        let id = RunBrowser.ID.github(source.id, 42)
        try await waitUntil { browser.actionPages[id]?.details.jobs?.first?.id == 2 }
        #expect(!window.loadingRuns(in: sources))
        let page = try #require(browser.actionPages[id])
        try await waitUntil { page.selection.run.displayTitle == "Build 2" }
        #expect(window.connectionFailure == "Inventory unavailable")
        #expect(window.jobReadFailure(for: page) == nil)

        browser.openedAction = page
        browser.refresh()
        try await waitUntil { page.details.failure != nil && page.selection.run.displayTitle == "Build 3" }
        #expect(page.details.jobs?.first?.id == 2)
        #expect(window.jobReadFailure(for: page) == "Jobs unavailable")

        // Try Again on the job page refreshes this same attempt without a new status read.
        browser.refresh()
        try await waitUntil { page.details.jobs?.first?.id == 4 && page.selection.run.displayTitle == "Build 4" }
        #expect(window.connectionFailure == "Inventory unavailable")
        #expect(window.jobReadFailure(for: page) == nil)
    }

    @Test func openedWorkflowFollowsRerunsAndKeepsItsJobsWhenTheCoordinatorDisappears() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await actionsCoordinator(at: root)
        defer { await closeAuditLogs(coordinator) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let attempt = Mutex(1)
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read):
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.macs(await coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)))
            case .actions(_, let requested?):
                let job = ActionJob(id: Int64(requested.number ?? 0), name: "Test", status: "completed",
                                    conclusion: "success", htmlUrl: nil, steps: nil)
                try await reply(.actionJobs([job], refreshAfter: requested.number == 2 ? 60 : nil))
            case .actions(_, nil):
                let run = Self.workflow(attempt: attempt.withLock { $0 })
                try await reply(.actionRuns([run]))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.task.cancel(); await pairing.shutDown() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let window = ClientWindowModel(pairing: pairing)
        let browser = window.browser
        let sources = ActionsView.Source.selected(in: pairing.settings(of: shown.id)?.github)
        let source = try #require(sources.first)
        // The settings arrived, but the coordinator disappeared before the first workflow list.
        pairing.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        window.start()
        #expect(browser.failure != nil)
        #expect(!browser.loadingActions(in: [source]))
        #expect(!window.loadingRuns(in: [source]))
        #expect(!window.waitingForCoordinator)
        #expect(window.workflowSettings == nil)
        #expect(!window.loadingInventory)
        window.stop()
        pairing.browsingStateChanged(.ready)
        let panes = try #require(window.panes)
        #expect(panes.mac.connection?.status == .checking)
        #expect(!panes.environments.waitingForSettings)
        #expect(!panes.repositories(.publicRunners).waitingForSettings)
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        browser.start(coordinator: .remote(pairing, shown), jobs: pairing.clientJobs)
        defer { browser.stop() }
        let id = RunBrowser.ID.github(source.id, 42)
        try await waitUntil { browser.actionPages[id]?.details.jobs?.first?.id == 1 }
        let page = try #require(browser.actionPages[id])
        browser.openedAction = page
        browser.selection = .none
        attempt.withLock { $0 = 2 }
        browser.refresh()
        try await waitUntil { page.details.jobs?.first?.id == 2 }
        #expect(page.selection.run.runAttempt == 2)

        pairing.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        #expect(pairing.endpoint(for: shown) == nil)
        #expect(window.connectionFailure != nil)
        try await waitUntil { browser.watching == nil }
        #expect(page.details.jobs?.first?.id == 2)
        #expect(window.jobReadFailure(for: page) == nil)
        pairing.browsingStateChanged(.ready)
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        #expect(window.connectionFailure == nil)
        try await waitUntil { browser.watching === page }
        #expect(window.jobReadFailure(for: page) == nil)

        // The list learns of another attempt while this page is off the stack.
        browser.openedAction = nil
        attempt.withLock { $0 = 3 }
        browser.refresh()
        try await waitUntil {
            guard case .github(let item) = browser.history(in: sources).rows.first else { return false }
            return item.run.runAttempt == 3 && browser.watching == nil
        }
        pairing.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        browser.openedAction = page
        try await waitUntil { page.selection.run.runAttempt == 3 }
        #expect(pairing.endpoint(for: shown) == nil)
        #expect(window.connectionFailure != nil)
        #expect(page.details.jobs == nil && page.details.selectedJobID == nil)
        #expect(window.jobReadFailure(for: page) == nil)

        pairing.browsingStateChanged(.ready)
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        try await waitUntil { page.details.jobs?.first?.id == 3 }
        #expect(page.selection.run.runAttempt == 3)
        #expect(window.jobReadFailure(for: page) == nil)
    }

    @Test func cachedActionListsFollowRepositorySelectionWhilePollingIsPaused() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await actionsCoordinator(at: root, repositories: [
            .init(id: 1, fullName: "owner/Project"), .init(id: 2, fullName: "owner/Library")
        ])
        defer { await closeAuditLogs(coordinator) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            guard case .settings(.read) = request else { throw HostLinkError.unexpectedReply }
            try await reply(await coordinator.answer(.read))
            guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(await coordinator.github.answer(.read))
            guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(.macs(await coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)))
        }
        defer { server.task.cancel(); await pairing.shutDown() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let sources = ActionsView.Source.selected(in: pairing.settings(of: shown.id)?.github)
        let browser = RunBrowser()
        browser.selection = .none
        await browser.watchActions(sources) { _ in .actionRuns([Self.workflow(attempt: 1)]) }
        await browser.watchActions(sources) { _ in throw HostSettingsError("Unavailable") }

        pairing.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        browser.start(coordinator: .remote(pairing, shown), jobs: pairing.clientJobs)
        defer { browser.stop() }
        #expect(browser.history(in: sources).rows.count == 2)
        #expect(browser.actionErrors(in: sources).count == 2)
        #expect(browser.nextActionCheck == nil)

        // The Mac filter still requests no lists, even as the saved selection changes.
        browser.source = .mac
        pairing.browsingStateChanged(.ready)
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        #expect(browser.actionErrors(in: sources).count == 2)
        try coordinator.github.saveSelection([2])
        await pairing.refresh(shown.id)
        try await waitUntil { browser.actionErrors(in: sources).count == 1 }
        #expect(browser.actionErrors(in: sources) == ["owner/Library: Unavailable"])

        try coordinator.github.saveSelection([])
        await pairing.refresh(shown.id)
        try await waitUntil { browser.actionErrors(in: sources).isEmpty }
        try coordinator.github.saveSelection([1, 2])
        await pairing.refresh(shown.id)
        browser.source = .all
        #expect(browser.history(in: sources).rows.isEmpty)
    }

    @Test func refreshesDuringAPollReadOnceMoreWithoutWaitingForTheInterval() async throws {
        let poll = RefreshTask()
        defer { poll.stop() }
        let release = AsyncStream<Void>.makeStream()
        var reads = 0
        var replies = 0
        poll.poll(every: .seconds(3600)) {
            #expect(reads == replies)
            reads += 1
            if reads == 1 { for await _ in release.stream {} }
            #expect(!Task.isCancelled)
            replies += 1
        }
        try await waitUntil { reads == 1 }
        var finishedAt: Int?
        poll.refresh { finishedAt = replies }
        poll.refresh()
        #expect(finishedAt == nil)
        release.continuation.finish()
        try await waitUntil { replies >= 2 }
        #expect(reads == 2 && finishedAt == 2)
    }

    @Test func clientWindowSharesBackgroundReadsButChecksRunsAgainBeforeRemoval() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root)
        defer { await closeAuditLogs(coordinator) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        var active = HostRun(operation: operation, client: shown.pairing)
        active.state = .running
        let reads = Mutex((runs: 0, capacity: 0))
        let held = Mutex(true)
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { [active] request, reply, next in
            switch request {
            case .settings(.read):
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.macs(await coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)))
            case .runs:
                let first = reads.withLock { $0.runs += 1; return $0.runs == 1 }
                if first { try await waitUntil { held.withLock { !$0 } } }
                try await reply(.runs(RunReport(runs: first ? [] : [active])))
            case .macs(.listRunners):
                reads.withLock { $0.capacity += 1 }
                try await waitUntil { held.withLock { !$0 } }
                try await reply(.macs(await coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.task.cancel() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let window = ClientWindowModel(pairing: pairing)
        window.start()
        defer { window.stop() }
        try await waitUntil { reads.withLock { $0.runs > 0 && $0.capacity > 0 } }
        window.pane = .settings(.runners)
        window.refresh()
        window.refresh()
        #expect(await pairing.removalImpact(of: shown.listed) == "1 run on Coordinator may stop.")
        #expect(reads.withLock { $0.runs == 2 && $0.capacity == 1 })
        let release = Task { held.withLock { $0 = false } }
        let background = try await pairing.clientReply(.runs, from: shown)
        await release.value
        guard case .runs(let report) = background else { throw HostLinkError.unexpectedReply }
        #expect(report.runs.isEmpty)
        try await waitUntil {
            window.browser.report?.runs.first?.id == active.id && window.inventory(for: shown.id) != nil &&
            reads.withLock { $0.capacity >= 2 }
        }
        #expect(reads.withLock { $0.runs == 3 && $0.capacity == 2 })
        window.refresh()
        try await waitUntil { reads.withLock { $0.runs == 4 && $0.capacity == 3 } }
        window.stop()
        await pairing.shutDown()
    }

    @Test func aSleepingRunnerDoesNotDelayTheSelectedRunner() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root)
        let runner = managedMac(at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(coordinator, runner) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let slow = UUID(), selected = UUID()
        let pending = AsyncStream<Void>.makeStream()
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read):
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
            case .macs(.read(let id)):
                if id == slow {
                    // Leave this request unanswered. The listener reads again until
                    // the client closes the connection when it leaves this pane.
                    pending.continuation.finish()
                    return
                } else if id == selected {
                    await MainActor.run { runner.runnerScanError = runner.runnerScanError == nil ? "Unreadable" : nil }
                }
            case .macs(.listRunners): break
            case .runs: return try await reply(.runs(RunReport(runs: [])))
            default: throw HostLinkError.unexpectedReply
            }
            let report = await MainActor.run {
                var report = coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)
                report.macs = [
                    .init(id: slow, name: "Laptop", status: .online, settings: nil, readAt: nil),
                    .init(id: selected, name: "Runner", status: .online, settings: HostSettingsReport(runner), readAt: .now),
                ]
                return report
            }
            try await reply(.macs(report))
        }
        defer {
            await pairing.shutDown()
            server.task.cancel()
            _ = await server.task.result
        }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let window = ClientWindowModel(pairing: pairing, pane: .github)
        let panes = try #require(window.panes)
        let pane = panes.runner(selected)
        window.start()
        defer { window.stop() }
        for await _ in pending.stream {}
        try Task.checkCancellation()
        window.pane = .settings(.managedMac(selected))
        try await waitForObservation { pane.report?.runnerScanError == "Unreadable" }
        panes.refreshRunners()
        try await waitForObservation { pane.report?.runnerScanError == nil && pane.report != nil }
        #expect(pairing.macsManaged(by: shown.id).paneMessage == nil)
    }

    @Test func aGrantOpensTheGroupOfflineWithoutChangingTheCommandLineDestination() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root)
        let runner = managedMac(named: "Mini", at: root.appending(path: "Mini"))
        defer { await closeAuditLogs(host, runner) }
        let mac = try await pair(host.managedMacs, with: runner.management)
        let store = MemorySecretStore()
        let client = PairedMacs(store: store, name: "Mini", role: .client, browses: false)
        let window = ClientWindowModel(pairing: client, service: runner, pane: .mac)
        let localPane = try #require(window.panes?.mac)
        host.management.start()
        defer {
            window.stop()
            await runner.management.shutDown()
            await client.shutDown()
            await host.managedMacs.shutDown()
            await host.management.shutDown()
        }
        #expect(window.issues == ["The group will appear after Studio connects to this Mac."])
        try await waitForObservation { runner.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        let granted = try #require(runner.management.grantedHost)
        try await waitUntil { window.coordinator?.remoteHost == granted }
        #expect(store.read() == nil && client.macs.isEmpty)
        #expect(try RemoteOperationClient.pairedHost(in: client) == nil)
        #expect(try HostControl.destination(in: client, runsHost: true) == nil)
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        window.start()
        #expect(window.connectionFailure != nil && window.panes?.mac.isOnline == false)
        let failure = try #require(window.connectionFailure)
        #expect(window.issues == [failure])
        #expect(window.waitingForCoordinator)
        #expect(window.panes?.environments.waitingForSettings == true)
        #expect(window.panes?.repositories(.privateRunners).waitingForSettings == true)
        #expect(window.runnerRows.map(\.title) == ["Studio", "Mini"])
        #expect(window.runnerRows.first { $0.title == "Studio" }?.status?.warning != nil)
        #expect(window.inventory(for: granted.id)?.map(\.name) == ["Studio", "Mini"])
        #expect(window.shownPane == .settings(.managedMac(mac.id)))
        #expect(window.panes?.runner(mac.id) === localPane)
        #expect(window.panes?.mac.removalCandidate == nil)
        localPane.setPaused(true)
        #expect(runner.isPaused)
        client.browsingStateChanged(.ready)
        try await waitForObservation { host.management.ports[granted.id] != nil }
        await client.checkStatus(of: granted.id, at: try local(host.management.ports[granted.id]))
        try await waitUntil { window.browser.report != nil }
        #expect(window.panes?.mac.isOnline == true && window.panes?.runner(mac.id) === localPane)
        try await waitUntil { window.issues.isEmpty }
        #expect(!window.waitingForCoordinator)
        #expect(window.panes?.environments.waitingForSettings == false)
        #expect(window.runnerRows.filter { $0.title == "Mini" }.count == 1)
        await runner.management.stopManagement()
        try await waitUntil { window.panes?.mac === localPane }
        #expect(client.grantedHost == nil && client.endpoint(for: granted) == nil)
        await #expect(throws: HostLinkError.self) { try await client.clientReply(.runs, from: granted) }
    }

    @Test(arguments: [true, false])
    func clientPairingsSurviveAGrant(sameCoordinator: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root)
        let other = managedMac(named: "Studio", at: root.appending(path: "Other"))
        let runner = managedMac(named: "Mini", at: root.appending(path: "Mini"))
        defer { await closeAuditLogs(host, other, runner) }
        let mac = try await pair(host.managedMacs, with: runner.management)
        let store = MemorySecretStore()
        let client = PairedMacs(store: store, name: "Mini", role: .client, browses: false)
        let pairedHost = sameCoordinator ? host : other
        let old = try await pair(client, with: pairedHost.management)
        let original = store.read()
        host.management.start()
        defer {
            await client.shutDown()
            await runner.management.shutDown()
            await host.managedMacs.shutDown()
            await host.management.shutDown()
            await other.management.shutDown()
        }
        try await waitForObservation { runner.management.managementPort != nil && pairedHost.management.ports[old.id] != nil }
        await host.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        let grant = try #require(runner.management.grantedHost)
        let window = ClientWindowModel(pairing: client, service: runner)
        #expect(window.coordinator?.remoteHost == (sameCoordinator ? old : grant))
        let message = "This Mac will still show the group through management. Results from this pairing will no longer appear here."
        #expect(client.continuingAccess(afterRemoving: old.id) == (sameCoordinator ? message : nil))
        #expect(window.panes?.localRunner == mac.id)
        #expect(try HostControl.destination(in: client, runsHost: true) == old)
        #expect(store.read() == original)
        await client.checkStatus(of: old.id, at: try local(pairedHost.management.ports[old.id]))
        window.showPairedHost()
        #expect(window.coordinator?.remoteHost == old)
        #expect((window.panes?.localRunner != nil) == sameCoordinator)
        #expect(pairedHost.management.clients.map(\.id) == [old.id])
        await client.remove(old.id)
        try await waitUntil { window.coordinator?.remoteHost == grant }
        #expect(pairedHost.management.clients.isEmpty)
        #expect(runner.management.grantedHost == grant && client.clientHost == nil)
        #expect(host.authorizesClient(grant.id))
        #expect(try RemoteOperationClient.pairedHost(in: client) == nil)
    }

    @Test func aRunnerKeepsItsOwnPaneBeforeAndAfterTheCoordinatorsReply() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root)
        let other = managedMac(named: "Mini", at: root.appending(path: "Other"))
        let runner = managedMac(named: "Mini", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, other, runner) }
        await runner.configureDefaultPool()
        await runner.refreshPoolStatus()
        let sibling = try await pair(host.managedMacs, with: other.management)
        let original = try await pair(host.managedMacs, with: runner.management)
        let client = PairedMacs(store: MemorySecretStore(), name: "Mini", role: .client, browses: false)
        let shown = try await pair(client, with: host.management)
        defer {
            await client.shutDown()
            await host.management.shutDown()
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
            await other.management.shutDown()
        }
        let model = ClientWindowModel(pairing: client, service: runner, pane: .mac)
        model.start()
        defer { model.stop() }
        let pane = try #require(model.panes?.mac)
        #expect(pane.isOnline && pane.canChooseFiles)
        pane.setPaused(true)
        #expect(runner.isPaused && !other.isPaused)
        let draft = try #require(pane.draft)
        draft.pool.capacityInput = "2"
        #expect(pane.canSave)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        let endpoint = try local(host.management.ports[shown.id])
        let opened = ClientWindowModel(pairing: client, service: runner)
        let notification = HostRun.ID(client: shown.id, submission: UUID())
        _ = NSApplication.shared
        ClientSplitViewController(model: opened).openRun(notification)
        await client.checkStatus(of: shown.id, at: endpoint)
        try await waitForObservation { opened.panes?.localRunner == original.id }
        #expect(opened.browser.selection == .submitted(.mac(notification)))
        try await waitForObservation { model.panes?.localRunner == original.id && model.browser.report != nil }
        let panes = try #require(model.panes)
        #expect(panes.runner(original.id) === pane)
        #expect(panes.runner(sibling.id) !== pane && !panes.runner(sibling.id).canChooseFiles)
        #expect(XcodeStorageAccess.instructions(on: pane.mac).hasPrefix("This Mac will retry"))
        #expect(XcodeStorageAccess.instructions(on: panes.runner(sibling.id).mac).hasPrefix("Mini will retry"))
        #expect(model.runnerRows.map(\.title) == ["Studio", "Mini", "Mini"])
        #expect(model.shownPane == .settings(.managedMac(original.id)))
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        try await waitForObservation { model.browser.failure != nil }
        #expect(model.browser.report != nil && !panes.mac.isOnline)
        #expect(pane.canSave && pane.connection == nil)
        runner.sampleResources()
        let clock = try #require(runner.resourceHistory.samples.last?.clock)
        #expect(pane.resourceHistory.samples.last?.clock == clock)
        pane.setPaused(false)
        #expect(!runner.isPaused)
        pane.save()
        try await waitForObservation { !pane.isSaving }
        #expect(try runner.pool.configuration()?.maximumConcurrentJobs == 2)
        client.browsingStateChanged(.ready)
        await client.checkStatus(of: shown.id, at: endpoint)
        try await waitForObservation { model.browser.failure == nil && panes.mac.isOnline }
        #expect(model.panes?.runner(original.id) === pane)
        #expect(!pane.hasEdits)

        await runner.management.stopManagement()
        try await waitForObservation { model.panes?.mac === pane }
        await host.managedMacs.remove(original.id)
        let replacement = try await pair(host.managedMacs, with: runner.management)
        #expect(replacement.id != original.id)
        #expect(!model.showingPairedHost)
        await client.refresh(shown.id)
        try await waitForObservation {
            model.panes?.localRunner == replacement.id && model.browser.report != nil &&
                model.runnerSamples?.contains { $0.id == replacement.id } == true
        }
        #expect(model.panes?.runner(replacement.id) === pane)
        #expect(model.panes?.runner(sibling.id) !== pane)
        #expect(model.shownPane == .settings(.managedMac(replacement.id)))
        #expect(model.runnerRows.count == 3)
    }

    @Test func reopeningTheSameGroupAfterManagementEndsShowsTheNotifiedRun() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecretStore()
        let coordinator = HostPairing(id: UUID(), name: "Studio", key: Data(count: 32))
        try store.write(JSONEncoder().encode(HostManagement.Record(hostID: UUID(), coordinator: coordinator)))
        let runner = managedMac(named: "Mini", store: store, at: root)
        defer { await closeAuditLogs(runner) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Studio", key: Data(count: 32)), hostID: UUID())
        let client = try pairedClient(host: shown)
        defer { await client.shutDown() }
        let model = ClientWindowModel(pairing: client, service: runner)
        model.showPairedHost()
        try #require(model.showingPairedHost)
        _ = NSApplication.shared
        let content = ClientSplitViewController(model: model)
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
        }
        content.viewDidDisappear()
        await runner.management.stopManagement()
        try await waitUntil { model.coordinator?.localSettings === runner }

        let job = client.clientJobs.submit(RunPlan(scheme: "Reader"), to: shown)
        await job.task?.value
        content.openRun(job.id)
        content.viewWillAppear()
        content.viewDidAppear()
        #expect(job.isDetailVisible)
    }

    @Test func coordinatorWindowRefreshesRunnersWhileEditingEnvironments() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root)
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(coordinator, runner) }
        let mac = try await pair(coordinator.managedMacs, with: runner.management)
        defer {
            await runner.management.shutDown()
            await coordinator.managedMacs.shutDown()
        }
        try await waitForObservation { runner.management.managementPort != nil }
        await coordinator.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        runner.runnerScanError = "Unreadable"
        let window = serviceWindow(coordinator, pane: .buildSettings)
        let panes = try #require(window.panes)
        #expect(panes.github.localCoordinator === coordinator)
        #expect(!panes.github.showsSave)
        #expect(window.sidebarGroups.first?.rows.map(\.title) == ["Runs", "Runners", "Repositories"])
        _ = NSApplication.shared
        let content = ClientSplitViewController(model: window)
        #expect(content.windowCommands.map(\.title).contains("New Run…"))
        let settings = try #require(content.windowCommands.first { $0.keyEquivalent == "," })
        let select = try #require(settings.action)
        #expect(content.tryToPerform(select, with: settings))
        #expect(window.shownPane == .settings(.buildSettings))
        #expect(window.title == "Build Settings")
        let localSettings = try #require(content.settingsWindow?.window)
        #expect(localSettings.title == "This Mac")
        defer { localSettings.close() }
        window.pane = .settings(.buildSettings)
        #expect(content.listItems.isEmpty)
        panes.environments.sharedKind = .environment
        window.start()
        defer { window.stop() }
        try await waitUntil { window.runnerSamples?.first?.id == mac.id && panes.runner(mac.id).report?.runnerScanError == "Unreadable" }
        window.pane = .settings(.runners)
        #expect(window.inventory(for: nil)?.map(\.name) == ["Coordinator", "Runner"])
        #expect(window.title == "Runners")
        window.pane = .settings(.buildSettings)
        #expect(window.panes?.environments.sharedKind == .environment)
        #expect(window.runnerSamples?.first?.id == mac.id)
        let value = HostJobOptions.Entry(name: "REGION", value: "local")
        let draft = HostJobOptions.Entry(name: "SWIFT_VERSION", value: "6.0")
        panes.environments[jobOptions: .buildSettings] = [draft]
        _ = try coordinator.installation.parameters.update(.init([.environment: [value]]))
        window.refresh()
        #expect(panes.environments[jobOptions: .environment] == [value])
        #expect(panes.environments[jobOptions: .buildSettings] == [draft])
        window.pane = .settings(.swiftBuild)
        #expect(window.title == "Swift Build")
        #expect(content.makePaneViewController() is SwiftBuildController)
        #expect(content.makeListViewController() == nil)
        let swiftBuild = panes.swiftBuild
        #expect(swiftBuild.selection.mode == .defaults && !swiftBuild.hasEdits)
        swiftBuild.selection.mode = .github
        swiftBuild.selection.repository = "sample/build"
        #expect(!swiftBuild.canSave)
        swiftBuild.selection.asset = "build.tar.gz"
        #expect(swiftBuild.canSave)
        swiftBuild.revert()
        #expect(!swiftBuild.hasEdits && panes.environments[jobOptions: .buildSettings] == [draft])
        window.pane = .settings(.buildSettings)

        let environments = panes.environments
        environments.revert()
        environments.editingOption = value
        var remote = value
        remote.value = "west"
        remote.isEnabled = false
        _ = try coordinator.installation.parameters.update(.init([.environment: [remote], .buildSettings: [draft]]))
        window.refresh()
        #expect(environments[jobOptions: .environment] == [value])
        #expect(environments[jobOptions: .buildSettings].isEmpty)
        environments.editingOption = nil
        #expect(environments[jobOptions: .environment] == [remote])
        #expect(environments[jobOptions: .buildSettings] == [draft])
        #expect(!environments.hasEdits)

        environments.editingOption = remote
        var edit = remote
        edit.name = "ZONE"
        _ = try coordinator.installation.parameters.update(.init([.environment: [value]]))
        window.refresh()
        #expect(environments[jobOptions: .environment] == [remote])
        environments.updateJobOption(edit, in: .environment)
        environments.editingOption = nil
        window.refresh()
        #expect(environments[jobOptions: .environment] == [edit])
        #expect(coordinator.jobOptions?.environment == [value] && environments.hasEdits)
        window.stop()
        #expect(window.runnerSamples?.isEmpty == true)
    }

    @Test(arguments: [true, false])
    func pairingWithACoordinatorAgainClearsOnlyItsRemovalNotice(sameHost: Bool) async throws {
        let store = MemorySecretStore()
        let host = HostManagement(store: store, name: "Studio", advertises: false)
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let original = try await pair(client, with: host)
        await host.shutDown()
        await client.remove(original.id)
        let notice = try #require(client.removalNotice)
        #expect(notice == "Couldn’t confirm disconnection from Studio. In Macs & Access on Studio, remove Laptop under Paired Macs.")

        let next = HostManagement(store: sameHost ? store : MemorySecretStore(), name: "Studio", advertises: false)
        let replacement = try await pair(client, with: next)
        #expect(replacement.id != original.id)
        #expect((replacement.hostID == original.hostID) == sameHost)
        #expect(client.removalNotice == (sameHost ? nil : notice))
        await next.shutDown()
        await client.shutDown()
    }

    @Test func clientsPairWithACoordinatorThatKeepsManagingItsMacs() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostStore = MemorySecretStore()
        let host = managedMac(store: hostStore, at: root)
        defer { await closeAuditLogs(host) }
        // A coordinator with paired runners can still appear on a paired Mac.
        let runner = HostManagement(store: MemorySecretStore(), name: "Runner", advertises: false)
        _ = try await pair(host.managedMacs, with: runner)
        #expect(!host.canAllowManagement)
        await host.configureDefaultPool()
        await host.refreshPoolStatus()

        let first = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let second = PairedMacs(store: MemorySecretStore(), name: "Other Client", role: .client, browses: false)
        let shown = try await pair(first, with: host.management, access: .admin)
        let alsoShown = try await pair(second, with: host.management, access: .admin)
        #expect(host.management.coordinator == nil)
        #expect(host.management.clients.map(\.name) == ["Client", "Other Client"])
        #expect(host.canAddMacs)
        #expect(HostManagement(store: hostStore, name: "Managed", advertises: false).clients == host.management.clients)

        try await waitForObservation { host.management.ports[shown.id] != nil && host.management.ports[alsoShown.id] != nil }
        let otherEndpoint = try local(host.management.ports[alsoShown.id])
        await first.checkStatus(of: shown.id, at: try local(host.management.ports[shown.id]))
        await second.checkStatus(of: alsoShown.id, at: otherEndpoint)
        #expect(first.status(of: shown.id) == .online)
        #expect(second.status(of: alsoShown.id) == .online)
        #expect(second.settings[alsoShown.id]?.report?.poolStatus?.configuration.maximumConcurrentJobs == HostInstallation.defaultMaximumConcurrentJobs)
        // The menu bar item's menu names the coordinator with its state and jobs.
        let menuBar = Client(pairing: second)
        menuBar.menuNeedsUpdate(menuBar.statusMenu)
        #expect(menuBar.statusMenu.items.first?.title == "Managed")
        #expect(menuBar.statusMenu.items.first?.subtitle == "Starting · 0 running · 0 waiting · Limit 4")
        let pairingMenu = NSMenu(title: "Pairing")
        menuBar.menuNeedsUpdate(pairingMenu)
        let addRunner = try #require(pairingMenu.item(withTitle: "Add Runner…"))
        #expect(menuBar.validateMenuItem(addRunner))

        // A client already paired with a coordinator refuses a second request before opening a connection.
        await #expect(throws: HostSettingsError.self) { try await first.pair(at: otherEndpoint) }
        #expect(first.clientHost == shown)
        #expect(host.management.clients.map(\.id) == [shown.id, alsoShown.id])

        // Either Mac ends the pairing, and the other client stays.
        await first.remove(shown.id)
        #expect(first.macs.isEmpty)
        #expect(first.message == nil)
        #expect(first.removalNotice == nil)
        try await waitUntil { host.management.clients.map(\.id) == [alsoShown.id] }
        let readAt = second.settings[alsoShown.id]?.readAt
        host.management.removeClient(alsoShown.id)
        #expect(HostManagement(store: hostStore, name: "Managed", advertises: false).clients.isEmpty)
        await second.checkStatus(of: alsoShown.id, at: otherEndpoint)
        guard case .unreachable = second.status(of: alsoShown.id) else {
            Issue.record("Expected the coordinator to be unreachable, not \(second.status(of: alsoShown.id))")
            return
        }
        #expect(second.settings[alsoShown.id]?.readAt == readAt)
        menuBar.menuNeedsUpdate(menuBar.statusMenu)
        #expect(menuBar.statusMenu.items.first?.subtitle == "Not responding")
        #expect(!menuBar.validateMenuItem(addRunner))
        Client(pairing: first).menuNeedsUpdate(pairingMenu)
        #expect(pairingMenu.items.map(\.title) == ["Pair Coordinator…"])

        await host.management.shutDown()
        await runner.shutDown()
        await host.managedMacs.shutDown()
        await first.shutDown()
        await second.shutDown()
    }

    @Test func removalChecksRunsOnTheCoordinatorAndKeepsTheLastCountIfItStopsAnswering() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Studio", key: Data(count: 32)), hostID: UUID())
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([host]))
        let client = PairedMacs(store: store, name: "Laptop", role: .client, browses: false)
        let pane = MacPaneModel(macs: client, id: host.id, removed: {})
        let disconnect = try #require(pane.removal)
        #expect(String(localized: disconnect.button) == "Disconnect Coordinator…")
        #expect(String(localized: disconnect.question) == "Disconnect Studio?")
        #expect(String(localized: disconnect.action) == "Disconnect")
        let pairing = "This Mac will disconnect from Studio. To show it again, pair the Macs again."
        let unknown = "Couldn’t check for runs in progress on Studio. " + pairing
        #expect(await pane.removalConsequence() == unknown)

        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        var active = HostRun(operation: operation, client: host.pairing)
        active.state = .running
        let reads = Mutex(0)
        let resume = AsyncStream<Void>.makeStream()
        let server = try await listener(key: host.pairing.symmetricKey, identity: host.id.uuidString) { [active] request, reply, _ in
            guard case .runs = request else { return try await reply(.refused("No settings.")) }
            let read = reads.withLock { count in count += 1; return count }
            switch read {
            case 1: try await reply(.runs(RunReport(runs: [])))
            case 2:
                for await _ in resume.stream {}
                try await reply(.runs(RunReport(runs: [active])))
            default: try await reply(.refused("Run history unavailable."))
            }
        }
        defer { server.task.cancel() }
        await client.checkStatus(of: host.id, at: server.endpoint)
        _ = try await client.clientReply(.runs, from: host)
        var shown = false
        let checking = Task {
            defer { shown = true }
            return await pane.removalConsequence()
        }
        try await waitUntil { shown || reads.withLock { $0 } == 2 }
        #expect(!shown)
        resume.continuation.finish()
        let warning = "1 run on Studio may stop. " + pairing
        #expect(await checking.value == warning)
        #expect(await pane.removalConsequence() == warning)
        #expect(reads.withLock { $0 } == 3)

        let coordinator = PairedMacs(store: store, name: "Coordinator", role: .coordinator, browses: false)
        await coordinator.checkStatus(of: host.id, at: server.endpoint)
        let runner = MacPaneModel(macs: coordinator, id: host.id, removed: {})
        let remove = try #require(runner.removal)
        #expect(String(localized: remove.button) == "Remove Runner…")
        #expect(String(localized: remove.question) == "Remove Studio?")
        #expect(String(localized: remove.action) == "Remove")
        #expect(await runner.removalConsequence() == "This Mac will stop managing Studio. To manage it again, pair the Macs again.")
        #expect(reads.withLock { $0 } == 3)
        await coordinator.shutDown()
        await client.shutDown()
    }

    @Test func removalCountsOnlyRunsUsingTheSelectedPairing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root)
        defer { await closeAuditLogs(host) }
        let runner = HostManagement(store: MemorySecretStore(), name: "Mini", advertises: false)
        let managed = try await pair(host.managedMacs, with: runner)
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        let endpoint = try local(host.management.ports[shown.id])
        await client.checkStatus(of: shown.id, at: endpoint)
        let laptop = try #require(host.management.clients.first)
        let other = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        let history = host.operations.history
        let pane = MacPaneModel(macs: host.managedMacs, id: managed.id, removed: {})
        let pairing = "This Mac will stop managing Mini. To manage it again, pair the Macs again."
        #expect(await pane.removalConsequence() == pairing)
        _ = try await client.clientReply(.runs, from: shown)
        let queued = history.begin(HostRun(operation: operation, client: laptop))
        var local = HostRun(operation: operation, client: other)
        local.state = .running
        history.begin(local)
        var forwarded = HostRun(operation: operation, client: laptop)
        forwarded.state = .running
        forwarded.runnerID = managed.id
        forwarded.runner = "Before renaming"
        let window = serviceWindow(host)
        #expect(window.runnerPane(for: forwarded)?.pane == .settings(.managedMac(managed.id)))
        var replaced = forwarded
        replaced.runner = managed.name
        replaced.runnerID = UUID()
        #expect(window.runnerPane(for: replaced) == nil)
        replaced.runnerID = nil
        #expect(window.runnerPane(for: replaced)?.pane == .settings(.managedMac(managed.id)))
        history.begin(forwarded)
        #expect(await pane.removalConsequence() == "1 run on Mini may stop. " + pairing)
        #expect(host.management.removalConsequence(of: laptop) ==
            "1 run will stop. 1 queued run will be cancelled. Laptop can no longer connect to this Mac. To show this Mac there again, pair the Macs again.")
        let relay = client.macsManaged(by: shown.id)
        let throughHost = MacPaneModel(macs: relay, id: managed.id, relay: (client, shown.id), removed: {})
        let relayedPairing = "Studio will stop managing Mini. To manage it again, pair the Macs again."
        #expect(await throughHost.removalConsequence() == "1 run on Mini may stop. " + relayedPairing)
        #expect(await client.removalImpact(of: shown.listed) == "1 run on Studio may stop. 1 queued run may be cancelled.")
        history.interrupt(queued)
        history.interrupt(forwarded.id)
        #expect(await throughHost.removalConsequence() == relayedPairing)
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        #expect(!throughHost.canRemove)
        #expect(throughHost.removalCandidate == managed.listed)
        let removal = try #require(throughHost.removal)
        #expect(String(localized: removal.button) == "Remove Runner…")
        #expect(await throughHost.removalConsequence() == "Couldn’t check for runs in progress on Mini. " + relayedPairing)
        client.browsingStateChanged(.ready)
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(await pane.removalConsequence() == pairing)
        #expect(host.management.removalConsequence(of: laptop) ==
            "Laptop can no longer connect to this Mac. To show this Mac there again, pair the Macs again.")
        let second = HostManagement(store: MemorySecretStore(), name: "Worker", advertises: false)
        let peer = try await pair(host.managedMacs, with: second)
        host.managedMacs.settings(of: peer.id)?.packageListenerError = "Package service unavailable."
        await relay.remove(managed.id)
        #expect(relay.listedMacs == [peer.listed])
        #expect(runner.coordinator?.id == managed.id)
        await client.refresh(shown.id)
        #expect(client.removalNotice == "Couldn’t confirm disconnection from Mini. In Settings on Mini, turn on Coordinator and choose Stop Management.")
        #expect(relay.paneMessage == "Worker: Package service unavailable.")
        client.dismissRemovalNotice()
        await client.refresh(shown.id)
        #expect(client.removalNotice == nil)
        #expect(relay.paneMessage == "Worker: Package service unavailable.")
        await history.flush()
        await second.shutDown()
        await runner.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
        await client.shutDown()
    }

    @Test func aCoordinatorReportClearsTheRefreshFailureAfterTheLastRunnerLeaves() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Studio", at: root)
        defer { await closeAuditLogs(coordinator) }
        let runner = HostManagement(store: MemorySecretStore(), name: "Mini", advertises: false)
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        defer {
            await runner.shutDown()
            await coordinator.managedMacs.shutDown()
            await coordinator.management.shutDown()
            await client.shutDown()
        }
        let mac = try await pair(coordinator.managedMacs, with: runner)
        let shown = try await pair(client, with: coordinator.management, access: .admin)
        try await waitForObservation { coordinator.management.ports[shown.id] != nil }
        let endpoint = try local(coordinator.management.ports[shown.id])
        await client.checkStatus(of: shown.id, at: endpoint)
        let relay = client.macsManaged(by: shown.id)
        #expect(relay.listedMacs == [mac.listed])

        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        await relay.refresh(mac.id)
        let failure = try #require(relay.paneMessage)
        await coordinator.managedMacs.remove(mac.id)
        let notice = try #require(coordinator.managedMacs.message)
        #expect(failure != notice)

        client.browsingStateChanged(.ready)
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(relay.listedMacs.isEmpty)
        #expect(relay.paneMessage == notice)
    }

    @Test(arguments: [true, false])
    func aClientReadsWhetherARemovedRunnerWasToldFromTheCoordinatorsReply(reported: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Studio", at: root)
        defer { await closeAuditLogs(coordinator) }
        let runner = HostManagement(store: MemorySecretStore(), name: "Mini", advertises: false)
        let mac = try await pair(coordinator.managedMacs, with: runner)
        await runner.shutDown()
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let shown = try await pair(client, with: coordinator.management, access: .admin)
        // Answers as the coordinator does, or as an earlier coordinator that reported the removal only in its message.
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            var request = request
            if case .settings(.read) = request {
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                request = try await next()
            }
            guard case .macs(let macs) = request,
                  case .macs(var report) = await coordinator.managedMacsRelay.answer(macs, from: shown.id, on: coordinator).reply else {
                throw HostLinkError.unexpectedReply
            }
            if !reported { report.unconfirmedRemoval = nil }
            try await reply(.macs(report))
        }
        defer { server.task.cancel() }
        await client.checkStatus(of: shown.id, at: server.endpoint)
        let relay = client.macsManaged(by: shown.id)
        #expect(relay.listedMacs == [mac.listed])

        await relay.remove(mac.id)
        #expect(relay.listedMacs.isEmpty)
        let report = try #require(coordinator.managedMacs.message)
        #expect(coordinator.managedMacs.unconfirmedRemoval == .init(mac: mac.id, report: report))
        if reported {
            #expect(client.removalNotice == "Couldn’t confirm disconnection from Mini. In Settings on Mini, turn on Coordinator and choose Stop Management.")
            #expect(relay.paneMessage == nil)
        } else {
            #expect(client.removalNotice == nil)
            #expect(relay.paneMessage == report)
        }
        await coordinator.managedMacs.shutDown()
        await coordinator.management.shutDown()
        await client.shutDown()
    }

    @Test func managedRunnerListsRemainCompatibleWithEarlierPeers() throws {
        struct PreviousMac: Codable {
            let id: HostPairing.ID
            let name: String
            let status: PairedMacs.Status
            let settings: HostSettingsReport?
            let readAt: Date?
            let publicVM: PublicRunnerStatus?
        }
        let encoder = PropertyListEncoder()
        let decoder = PropertyListDecoder()
        var mac = ManagedMacsReport.Mac(id: UUID(), hostID: UUID(), name: "Mini", status: .notFound, settings: nil, readAt: nil)
        let previous = try decoder.decode([PreviousMac].self, from: encoder.encode([mac]))
        #expect(previous.map(\.id) == [mac.id])
        let restored = try decoder.decode([ManagedMacsReport.Mac].self, from: encoder.encode(previous))
        mac.hostID = nil
        #expect(restored == [mac])
    }

    @Test(arguments: [true, false])
    func pairingARunnerAgainThroughItsCoordinatorClearsOnlyItsRemovalNotice(hadHostID: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root.appending(path: "Host"))
        defer { await closeAuditLogs(host) }
        let store = MemorySecretStore()
        let runnerRoot = root.appending(path: "Runner")
        let runner = managedMac(named: "Mini", store: store, at: runnerRoot)
        let other = managedMac(named: "Mini", at: root.appending(path: "Other"))
        defer { await closeAuditLogs(runner, other) }
        let original = try await pair(host.managedMacs, with: runner.management)
        // The coordinator has the runner's last report but no longer has an endpoint for it.
        runner.sampleResources()
        let session = try #require(runner.resourceHistory.samples.last?.clock?.session)
        host.managedMacs.settings(of: original.id)?.show(HostSettingsReport(runner))
        await runner.management.shutDown()
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        await client.checkStatus(of: shown.id, at: try local(host.management.ports[shown.id]))
        let relay = client.macsManaged(by: shown.id)
        if !hadHostID {
            // An older coordinator omitted the Mac ID at removal, even if it updates before pairing again.
            var previous = host.managedMacsRelay.report(for: shown.id, on: host)
            previous.macs[0].hostID = nil
            relay.show(previous)
        }
        await relay.remove(original.id)
        #expect(runner.management.coordinator?.id == original.id)
        let notice = try #require(client.removalNotice)
        #expect(notice == host.managedMacs.removalNotice)

        relay.discoverPairableMacs()
        try await waitUntil { host.managedMacs.isDiscovering }
        func add(_ mac: HostSettingsModel, id: String) async throws {
            let endpoint = try await waitToPair(mac.management)
            host.managedMacs.pairableMacsChanged([.init(id: id, name: "Mini", endpoint: endpoint)])
            try await waitUntil { relay.waitingMacs.first?.id == id }
            let pairing = Task { try await relay.pair(with: id) }
            try await waitForObservation { relay.codeConfirmation != nil && mac.management.pairingWindow?.request?.code != nil }
            try await relay.confirmCode()
            mac.management.allowPairing()
            let added = try await pairing.value
            #expect(added.id != original.id)
            try await waitForObservation { mac.management.managementPort != nil }
            mac.sampleResources()
            await host.managedMacs.checkStatus(of: added.id, at: try local(mac.management.managementPort))
            await client.refresh(shown.id)
        }

        #expect(other.management.hostID != original.hostID)
        try await add(other, id: "other")
        #expect(client.removalNotice == notice)
        #expect(host.managedMacs.removalNotice != nil)
        let restarted = managedMac(named: "Mini", store: store, at: runnerRoot)
        defer { await closeAuditLogs(restarted) }
        #expect(restarted.management.hostID == original.hostID)
        await restarted.management.stopManagement()
        try await add(restarted, id: "original")
        #expect(try #require(restarted.resourceHistory.samples.last?.clock?.session) != session)
        if !hadHostID {
            #expect(client.removalNotice == notice)
            client.dismissRemovalNotice()
        }
        #expect(client.removalNotice == nil)
        #expect(host.managedMacs.removalNotice == nil)
        #expect(relay.paneMessage == nil)
        relay.stopDiscoveringPairableMacs()
        await host.managedMacsRelay.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
        await restarted.management.shutDown()
        await other.management.shutDown()
        await client.shutDown()
    }

    @Test func aCoordinatorRegistersItsRunnersAfterAClientChangesItsJobLimit() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        let installs = Installs()
        let listing: [GitHubTestTransport.Reply] = [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}]}"#),
        ]
        let noRunners = GitHubTestTransport.Reply(path: "/repos/owner/Project/actions/runners", body: #"{"runners":[]}"#)
        let names = (1...2).map { RunnerProvisioner.runnerName(hostName: "Coordinator", repository: repository, slot: $0) }
        let registered = names.enumerated().map { index, name in
            #"{"id":\#(index + 1),"name":"\#(name)","status":"offline","busy":false,"labels":[{"name":"xcode-runnerkit"}]}"#
        }
        // Restoring the sign-in lists the repositories, and the limit change synchronizes once.
        let transport = GitHubTestTransport(listing + listing + [
            noRunners,
            .init(path: "/repos/owner/Project/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repos/actions/runner/releases/latest", body: #"{"assets":[{"name":"actions-runner-osx-arm64-2.338.0.tar.gz","browser_download_url":"https://example.invalid/runner.tar.gz","digest":"sha256:\#(String(repeating: "a", count: 64))"}]}"#),
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration-token"}"#),
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration-token"}"#),
            .init(path: noRunners.path, body: #"{"runners":[\#(registered.joined(separator: ","))]}"#),
        ])
        let githubClient = GitHubClient { request in
            let (data, response) = try await transport.send(request)
            // The installer's registrations do not invalidate the session's cached empty listing.
            if request.url?.path == noRunners.path, request.cachePolicy == .useProtocolCachePolicy {
                return (Data(noRunners.body.utf8), response)
            }
            return (data, response)
        }
        let credentials = MemorySecretStore()
        try credentials.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let host = managedMac(at: root) { installation in
            try? GitHubHostConfiguration(repositories: [repository])
                .save(to: installation.hostRoot.appending(path: "github-host.json"))
            return GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
                installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory), client: githubClient,
                authentication: GitHubAuthentication(clientID: "app", client: githubClient, store: credentials),
                provisioner: RunnerProvisioner(
                    installation: installation, installerURL: root.appending(path: "unused-installer.sh"), client: githubClient,
                    hostName: "Coordinator", prepareArchive: { _ in installation.homeDirectory.appending(path: "runner.tar.gz") },
                    installRunner: { request in
                        let index = try #require(names.firstIndex(of: request.runnerName))
                        try await installs.install(request, in: installation, agentID: index + 1)
                    }
                )
            )
        }
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        await host.refreshPoolStatus()
        await host.github.restore()
        host.github.storageIsReady = true

        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        await client.checkStatus(of: shown.id, at: try local(host.management.ports[shown.id]))
        let settings = try #require(client.settings[shown.id])

        settings.runnerDraft.pool.capacityInput = "-1"
        await client.applyPoolConfiguration(of: shown.id)
        #expect(settings.runnerDraft.errors[.pool] == "Enter a whole number of zero or more for each job limit.")
        settings.runnerDraft.pool.capacityInput = "2"
        #expect(await client.applyPoolConfiguration(of: shown.id))
        #expect(try host.pool.configuration()?.maximumConcurrentJobs == 2)
        // The coordinator registers the runners for its new limit, as after its own Apply. The paired Mac sends no token.
        try await waitUntil { await installs.requests.count == 2 }
        try await waitUntil { !host.github.isSynchronizing }
        #expect(await installs.requests.allSatisfy { $0.registrationToken == "registration-token" })
        #expect(host.github.report.runnerStatuses.first?.registeredCount == 2)
        for name in names {
            let folder = RunnerDirectory(url: try host.installation.runnersRoot().appending(path: name))
            #expect(try folder.jobRegistration()?.repositoryID == repository.id)
        }
        #expect(await transport.requests.count == 14)
        await #expect(throws: HostLinkError.refused("Managed changes its runners only for its coordinator.")) {
            _ = try await client.requestRunners(.inventory, from: shown.id)
        }

        await host.management.shutDown()
        await client.shutDown()
    }

    @Test func vmPlansOnlyExposeRepositoriesTheWorkerCanServe() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try await actionsCoordinator(at: root, repositories: [
            .init(id: 1, fullName: "owner/Public", isPrivate: false, visibility: "public"),
            .init(id: 2, fullName: "owner/Private", isPrivate: true, visibility: "private")
        ])
        let worker = managedMac(named: "Worker", at: root.appending(path: "Worker"))
        defer { await host.managedMacs.shutDown(); await worker.management.shutDown(); await closeAuditLogs(host, worker) }
        let mac = try await pair(host.managedMacs, with: worker.management)
        for id in [1, 2] {
            let (intake, _) = try await publicIntake(id, at: root, runners: [])
            host.github.dispatch.open(intake)
            host.github.dispatch.errors[id] = "Error for repository \(id)"
        }
        func check(_ request: HostLinkRequest, ids: Set<Int>) async throws {
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: { reply in
                guard case .publicRunnerPlan(let plan, _) = reply else { throw HostLinkError.unexpectedReply }
                #expect(Set(plan.repositories.map(\.id)) == ids)
                #expect(plan.listening == ids)
                #expect(Set(plan.errors.keys) == ids)
            }, next: { throw CancellationError() })
        }
        let legacy = try JSONDecoder().decode(HostLinkRequest.self, from: Data(#"{"publicRepositories":{}}"#.utf8))
        try await check(legacy, ids: [1])
        try await check(.publicRepositories(repositoryID: nil, supportsPrivateVM: true), ids: [1, 2])
        var sampler = RunnerMetricSampler()
        var details = PublicRunnerStatus.Details(cpuCount: 1, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil, hostSample: sampler.sample())
        try await check(.publicRunnerReport(repositoryID: nil, state: .waitingForJob, details: details, activity: []), ids: [1])
        details.supportsPrivateVM = true
        try await check(.publicRunnerReport(repositoryID: 1, state: .waitingForJob, details: details, activity: []), ids: [1])
        try await check(.publicRunnerReport(repositoryID: 2, state: .waitingForJob, details: details, activity: []), ids: [2])
    }

    @Test func aClientSignsACoordinatorInToGitHubAndChoosesItsRepositories() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        let organizationRepository = GitHubRepository(id: 2, fullName: "team/Shared", isPrivate: true, visibility: "internal")
        let publicRepo = GitHubRepository(id: 3, fullName: "team/Widget", isPrivate: false, visibility: "public")
        let privateRepo = GitHubRepository(id: 4, fullName: "team/Secret", isPrivate: true, visibility: "private")
        let transport = GitHubTestTransport([
            .init(path: "/login/device/code", body: #"{"device_code":"device-secret","user_code":"USER-CODE","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"token-secret"}"#),
            .init(path: "/user", body: #"{"id":1,"login":"owner"}"#),
            .init(path: "/user/installations", body: #"{"installations":[{"id":10,"account":{"id":1},"html_url":"https://github.com/settings/installations/10"}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project"}]}"#),
            .init(path: "/user/installations", body: #"{"installations":[{"id":10},{"id":20}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project"}]}"#),
            .init(path: "/user/installations/20/repositories", body: #"{"repositories":[{"id":2,"full_name":"team/Shared","private":true,"visibility":"internal"},{"id":3,"full_name":"team/Widget","private":false,"visibility":"public"},{"id":4,"full_name":"team/Secret","private":true,"visibility":"private"}]}"#),
        ])
        let githubClient = await transport.client
        // The coordinator asks GitHub for the token once the test lets its wait end, as after the person authorizes the app.
        let authorized = AsyncStream<Void>.makeStream()
        let authentication = GitHubAuthentication(clientID: "app", client: githubClient, store: MemorySecretStore(), sleep: { _ in
            for await _ in authorized.stream { return }
        })
        var openedOnHost: [URL] = []
        let host = managedMac(at: root) { installation in
            GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
                installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                app: GitHubApp(clientID: "app", slug: "host-app"), client: githubClient, authentication: authentication,
                openURL: { openedOnHost.append($0); return true }
            )
        }
        defer { await closeAuditLogs(host) }
        await host.github.restore()
        var opened: [URL] = []
        var canOpen = true
        let client = PairedMacs(
            store: MemorySecretStore(), name: "Client", role: .client, browses: false, openURL: { opened.append($0); return canOpen }
        )
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        let endpoint = try local(host.management.ports[shown.id])
        await client.checkStatus(of: shown.id, at: endpoint)
        let settings = try #require(client.settings[shown.id])
        #expect(settings.github?.hasRestored == true)
        #expect(settings.github?.accountLogin == nil)

        // The code appears on the paired Mac, and GitHub's page opens there and not on the coordinator.
        await client.signIn(to: shown.id)
        #expect(settings.github?.signInCode?.userCode == "USER-CODE")
        #expect(opened == [URL(string: "https://github.com/login/device")!])
        #expect(openedOnHost.isEmpty)
        func sent() throws -> String { String(decoding: try JSONEncoder().encode(try #require(settings.github)), as: UTF8.self) }
        #expect(try !sent().contains("device-secret"))

        // The coordinator finishes the sign-in and keeps the token. The paired Mac's next read shows the account.
        authorized.continuation.yield()
        try await waitUntil { host.github.account != nil && !host.github.isConnecting }
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(settings.github?.accountLogin == "owner")
        #expect(settings.github?.selectableRepositories == [repository])
        #expect(try !sent().contains("token-secret"))
        // The app's only installation is for the account that signed in, so the page that opens is that installation's.
        client.addRepositories(to: shown.id)
        #expect(opened.last == URL(string: "https://github.com/settings/installations/10")!)
        #expect(settings.github?.addOrganizationURL == URL(string: "https://github.com/apps/host-app/installations/new"))
        client.addRepositories(to: shown.id, organization: true)
        #expect(opened.last == settings.github?.addOrganizationURL)
        await client.reloadRepositories(of: shown.id)
        #expect(settings.github?.selectableRepositories == [repository, privateRepo, organizationRepository, publicRepo])
        let window = ClientWindowModel(pairing: client)
        let panes = try #require(window.panes)
        let native = panes.repositories(.privateRunners)
        let isolated = panes.repositories(.publicRunners)
        let other = panes.repositories(.other)
        #expect(panes.repositoryScopes == [.privateRunners, .publicRunners, .other])
        #expect(panes.github.repositories.isEmpty && !panes.github.showsSave)
        #expect(native.showsSave && isolated.showsSave && other.showsSave)
        #expect(native.repositories == [privateRepo])
        #expect(isolated.repositories == [publicRepo])
        #expect(other.repositories == [repository, organizationRepository])
        #expect(other.repositoryRows.map(\.status) == ["Visibility unverified", "Internal"])
        other.selection = [organizationRepository.id]
        other.save()
        let reopened = OverviewModel(coordinator: .remote(client, shown), pane: .repositories(.other))
        #expect(reopened.isSaving)
        try await waitForObservation { !reopened.isSaving }
        // The reply acknowledges the write before the paired Mac has read the result of runner registration.
        #expect(settings.github?.isSavingSelection == true)
        #expect(settings.githubError == nil)
        #expect(settings.github?.savedRepositoryIDs == [organizationRepository.id])
        let record = host.installation.hostRoot.appending(path: "github-host.json")
        let saved = try GitHubHostConfiguration.load(from: record)
        #expect(saved.repositories == [organizationRepository])
        #expect(saved.viewOnly == [organizationRepository.id])
        // The coordinator's own window shows the selection, as it does for any change it did not make.
        #expect(host.github.selectedRepositoryIDs == [organizationRepository.id])
        // The coordinator reports what registering the runners waits for, as its own Apply does.
        try await waitForObservation { !host.github.isSavingSelection }
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(settings.github?.errorMessage?.contains("pending until storage is ready") == true)

        #expect(!reopened.canSave && reopened.canRetryRegistration)
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        #expect(reopened.connection != nil && reopened.github?.registrationNeedsRetry == true)
        #expect(!reopened.showsRetryRegistration && !reopened.canRetryRegistration)
        client.browsingStateChanged(.ready)
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(reopened.showsRetryRegistration && reopened.canRetryRegistration)
        // Another client edits the coordinator before this one retries registration.

        let latest: Set<Int> = [repository.id, organizationRepository.id]
        try host.github.saveSelection(latest)
        reopened.retryRegistration()
        try await waitForObservation { !reopened.isSaving && !host.github.isSavingSelection }
        #expect(host.github.savedRepositoryIDs == latest)
        let option = HostJobOptions.Entry(name: "LANG", value: "en_US.UTF-8")
        let environments = panes.environments
        #expect(environments.showsSave)
        environments[jobOptions: .environment] = [option]
        #expect(!reopened.canSave)
        environments.save()
        try await waitForObservation { !environments.isSaving }
        #expect(host.github.savedRepositoryIDs == latest)
        #expect(reopened.selection == latest)
        try await waitForObservation { !host.github.isSavingSelection }
        #expect(host.jobOptions?.environment == [option])
        await client.checkStatus(of: shown.id, at: endpoint)

        native.selection.insert(privateRepo.id)
        isolated.selection = [publicRepo.id]
        isolated.revert()
        #expect(native.hasEdits && !isolated.hasEdits)
        isolated.selection = [publicRepo.id]

        // A concurrent update to another section must survive this Mac's stale read.
        try host.github.saveSelection([repository.id])
        try #require(isolated.canSave)
        isolated.save()
        try await waitForObservation { !isolated.isSaving && !host.github.isSavingSelection }
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(host.github.savedRepositoryIDs == [repository.id, publicRepo.id])
        #expect(native.selection == [privateRepo.id] && native.hasEdits)
        #expect(!isolated.hasEdits)
        #expect(reopened.selection == [repository.id])
        let invalid = RepositoryEdits(scope: .privateRunners, login: "owner", added: [], removed: [publicRepo.id])
        #expect(throws: HostSettingsError.self) { try invalid.applying(to: host.github.report) }
        // Saving Private leaves a pending change in Other alone.
        other.selection.insert(organizationRepository.id)
        native.save()
        try await waitForObservation { !native.isSaving && !host.github.isSavingSelection }
        #expect(settings.githubError == nil && !native.hasEdits)
        #expect(host.github.savedRepositoryIDs == [repository.id, privateRepo.id, publicRepo.id])
        #expect(Set(host.github.publicPlan(for: host.management.hostID).repositories.map(\.id)) == [publicRepo.id, privateRepo.id])
        #expect(other.hasEdits)
        other.revert()
        #expect(other.selection == [repository.id])

        #expect(panes.github.accountErrors.isEmpty)
        canOpen = false
        panes.github.coordinator.addRepositories()
        #expect(panes.github.accountErrors == ["Could not open your browser."])
        canOpen = true
        panes.github.coordinator.addRepositories()
        #expect(panes.github.accountErrors.isEmpty)
        panes.github.signOut(confirmedLogin: "previous-account")
        try await waitUntil { panes.github.accountErrors.first?.contains("account changed") == true }
        #expect(settings.github?.accountLogin == "owner")
        environments[jobOptions: .environment] = []
        #expect(environments.canSave)
        window.pane = .settings(.repositories(.privateRunners))
        environments.selectedRepositoryID = privateRepo.id
        #expect(environments.hasEdits)
        native.revert()
        #expect(environments.hasEdits && environments.canSave)
        window.pane = .settings(.buildSettings)
        environments.sharedKind = .environment
        #expect(environments.showsSave && environments.canSave)
        environments.revert()
        #expect(environments[jobOptions: .environment] == [option])
        environments.selectedRepositoryID = privateRepo.id
        environments.updateEnvironment(repositoryVisible: true)
        environments.updateEnvironment(repositoryVisible: false)
        #expect(environments.repositoryEnvironment?.login == "owner")
        other.query = "Project"
        other.owner = "owner"
        await client.signOut(of: shown.id, confirmedLogin: "owner")
        try await waitUntil { other.query.isEmpty && other.owner.isEmpty }
        #expect(panes.repositoryScopes == [.privateRunners, .publicRunners])
        #expect(settings.github?.accountLogin == nil)
        environments.updateEnvironment(repositoryVisible: false)
        #expect(environments.repositoryEnvironment == nil)
        #expect(host.github.account == nil)
        #expect(await transport.requests.count == 8)

        await host.management.shutDown()
        await client.shutDown()
    }

    @Test func discoveryStopsAfterTheHostSettingsAreReleased() async {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let macs: PairedMacs
        let relay: ManagedMacsRelay
        weak var releasedHost: HostSettingsModel?
        do {
            let host = managedMac(at: root)
            defer { await closeAuditLogs(host) }
            releasedHost = host
            macs = host.managedMacs
            relay = host.managedMacsRelay
            _ = await relay.answer(.discover, from: nil, on: host)
        }
        #expect(releasedHost == nil)
        #expect(macs.isDiscovering)
        #expect(!AddMacModel(macs: macs).isLookingForMacs)
        await relay.shutDown()
        #expect(!macs.isDiscovering)
    }
}
