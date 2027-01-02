import AppKit
import DistributionKit
import Foundation
import RunnerBuildKit
import SecretsManagerKit
import class SwiftUI.NSHostingController
import Testing
import UserNotifications
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    @Test func savedRunHistoryKeepsEarlierSubmissions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), submission = UUID()
        let bytes = """
        [{"id":{"dashboard":"\(id)","submission":"\(submission)"},"dashboard":"Laptop","project":"App",
          "action":"build","requestedAt":123,"state":"succeeded","finishedAt":125}]
        """
        try Data(bytes.utf8).write(to: root.appending(path: "RunHistory.json"))
        let report = await RunHistory(root: root).report()
        #expect(report.runs.first?.id == HostRun.ID(client: id, submission: submission))
        #expect(report.runs.first?.client == "Laptop")
    }

    @Test func runHistoryFollowsThePairedCoordinatorAndKeepsTheListSearch() async throws {
        _ = NSApplication.shared
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([PairedMac(pairing: pairing, hostID: UUID())]))
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        let model = ClientWindowModel(pairing: client)
        let content = ClientSplitViewController(model: model)
        let window = NSWindow(contentViewController: content)
        defer { window.contentViewController = nil }
        let sidebar = try #require(content.splitViewItems.first)
        func resize(to width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: 420))
            content.view.layoutSubtreeIfNeeded()
        }
        resize(to: 1176)
        sidebar.isCollapsed = false
        resize(to: 760)
        #expect(sidebar.isCollapsed)
        resize(to: 1176)
        #expect(!sidebar.isCollapsed)
        sidebar.isCollapsed = true
        resize(to: 760)
        resize(to: 1176)
        #expect(sidebar.isCollapsed)
        sidebar.isCollapsed = false
        content.selectSettings(nil)
        let settings = try #require(content.settingsWindow?.window)
        #expect(settings.isVisible && !window.isVisible)
        settings.close()
        let search = try #require(content.listSearch)
        let addRunner = try #require(content.actionItems.first { $0.itemIdentifier == .init("add-mac") })
        #expect(addRunner.isHidden)
        #expect(content.splitViewItems.map(\.behavior) == [.sidebar, .contentList, .default])
        let toolbar = NSToolbar(identifier: "Test")
        let items = content.toolbarDefaultItemIdentifiers(toolbar)
        #expect(!items.contains(.init("refresh")))
        let separator = try #require(items.firstIndex(of: .init("list-tracking-separator")))
        #expect(items.prefix(separator).suffix(2) == [.init("filter"), .init("newRun")])
        #expect(items.suffix(from: separator).contains([.init("openRunOnGitHub"), .init("stopRun"), .init("runAgain")]))
        #expect(items.last == .init("save-pane"))
        #expect(content.validateMenuItem(ClientSplitViewController.refreshCommand()))
        search.stringValue = "Reader"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        model.pane = .settings(.runners)
        try await waitUntil { content.title == "Runners" }
        #expect(content.listSearch == nil)
        #expect(!addRunner.isHidden && !addRunner.isEnabled)
        #expect(content.splitViewItems.count == 2)
        #expect(!content.validateMenuItem(ClientSplitViewController.newRunCommand()))
        let back = ClientSplitViewController.backCommand()
        let forward = ClientSplitViewController.forwardCommand()
        let history = try #require(content.navigationItems.first as? NSToolbarItemGroup)
        #expect(history.isNavigational && !history.isHidden && history.selectionMode == .momentary)
        #expect(history.subitems.count == 2 && history.subitems.allSatisfy { !$0.isEnabled })
        let summary = try #require(content.navigationItems.first { $0.itemIdentifier == .init("runner-summary") })
        #expect(!summary.isHidden && window.subtitle.isEmpty && addRunner.style == .plain)
        model.runnerQuery = "Coord"
        model.pane = .settings(.mac)
        try await waitUntil { content.title == "Coordinator" && content.validateMenuItem(back) }
        #expect(!content.validateMenuItem(forward) && addRunner.isHidden && summary.isHidden)
        content.goBack(nil)
        try await waitUntil { content.title == "Runners" && content.validateMenuItem(forward) }
        #expect(!content.validateMenuItem(back) && model.runnerQuery == "Coord")
        content.goForward(nil)
        try await waitUntil { content.title == "Coordinator" && content.validateMenuItem(back) }
        #expect(model.shownPane == .settings(.mac))
        content.goBack(nil)
        try await waitUntil { content.title == "Runners" && content.validateMenuItem(forward) }
        content.showRuns()
        try await waitUntil { content.title == "Runs" }
        #expect(addRunner.isHidden)
        #expect(content.listSearch === search && search.stringValue == "Reader")
        #expect(content.splitViewItems.count == 3)
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.build)))
        let run = HostRun(operation: operation, client: pairing)
        content.showRun(run.id)
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == run.id }
        #expect(content.listSearch == nil)
        #expect(content.splitViewItems.count == 2)
        content.goBack(nil)
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == nil }
        #expect(content.listSearch === search && search.stringValue == "Reader")
        #expect(content.splitViewItems.count == 3)
        content.goForward(nil)
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == run.id }

        model.pane = .settings(.buildSettings)
        try await waitUntil { content.title == "Build Settings" }
        let detail = try #require(content.splitViewItems.last?.viewController)
        #expect(content.splitViewItems.map(\.behavior) == [.sidebar, .default])
        let environments = try #require(detail.children.first as? EnvironmentsController)
        model.panes?.environments.sharedKind = .environment
        model.pane = .runs
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == run.id }
        model.pane = .settings(.buildSettings)
        try await waitUntil { detail.children.first === environments }
        #expect(environments.rootView.model.sharedKind == .environment)
        #expect(content.title == "Build Settings")
        #expect(content.splitViewItems.first?.bottomAlignedAccessoryViewControllers.count == 1)
        content.openRun(run.id)
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == nil }
        #expect(!content.validateMenuItem(ClientSplitViewController.backCommand()))

        let other = HostPairing(id: UUID(), name: "Other", key: Data(repeating: 2, count: 32))
        try store.write(JSONEncoder().encode([PairedMac(pairing: other, hostID: UUID())]))
        client.reload()
        try await waitUntil { model.coordinator?.pairingID == other.id && model.browser.selection == .initial && content.title == "Runs" }
        #expect(model.panes?.environments !== environments.rootView.model)
        #expect(content.listSearch?.stringValue.isEmpty == true)
        #expect(!content.validateMenuItem(ClientSplitViewController.backCommand()))
        #expect(!content.validateMenuItem(ClientSplitViewController.forwardCommand()))
    }

    @Test func removingARunnerClearsItsForwardHistory() async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        let coordinator = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let client = try pairedClient(host: coordinator)
        defer { await client.shutDown(); await closeAuditLogs(host) }
        let model = ClientWindowModel(pairing: client, pane: .runners)
        let id = UUID()
        var report = host.managedMacsRelay.report(for: coordinator.id, on: host)
        report.macs = [.init(id: id, name: "Mini", status: .notFound, settings: nil, readAt: nil)]
        report.runnerMacs.append(.init(id: id, name: "Mini", slots: .init(state: .unavailable)))
        model.showRunners(report, on: coordinator.id)
        let content = ClientSplitViewController(model: model)
        let window = NSWindow(contentViewController: content)
        defer { window.contentViewController = nil }
        let panes = try #require(model.panes)
        window.setContentSize(NSSize(width: 1176, height: 736))
        content.view.layoutSubtreeIfNeeded()
        try await waitUntil { Set(panes.visibleRunnerCards) == [.mac, .managedMac(id)] }
        model.runnerQuery = "Mini"
        try await waitUntil { panes.visibleRunnerCards == [.managedMac(id)] }
        func runnerScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { runnerScroll(in: $0) }.first
        }
        let detail = try #require(content.splitViewItems.last?.viewController.view)
        let scroll = try #require(runnerScroll(in: detail))
        for width in [CGFloat(975), 1176] {
            window.setContentSize(NSSize(width: width, height: 600))
            content.view.layoutSubtreeIfNeeded()
            let frame = scroll.convert(scroll.bounds, to: detail)
            #expect(frame.contains(detail.safeAreaRect))
        }
        if #available(macOS 27, *) {
            let refresh = try #require(scroll.refreshController)
            refresh.beginRefreshing()
            let action = try #require(refresh.action)
            #expect(NSApp.sendAction(action, to: refresh.target, from: refresh))
            try await waitUntil { !refresh.isRefreshing }
        }
        let back = ClientSplitViewController.backCommand()
        let forward = ClientSplitViewController.forwardCommand()
        let stack = try #require(content.splitViewItems.last?.viewController.children.first)
        model.pane = .settings(.managedMac(id))
        try await waitUntil { content.title == "Mini" && content.validateMenuItem(back) }
        let mini = try #require(stack.children.first { $0 is MacViewController })
        content.goBack(nil)
        try await waitUntil { content.title == "Runners" && content.validateMenuItem(forward) }
        model.runnerQuery = ""
        model.pane = .settings(.mac)
        try await waitUntil { content.title == "Coordinator" && content.validateMenuItem(back) }
        #expect(!content.validateMenuItem(forward))
        content.goBack(nil)
        try await waitUntil { content.title == "Runners" && content.validateMenuItem(forward) }
        model.pane = .settings(.managedMac(id))
        try await waitUntil { content.title == "Mini" && content.validateMenuItem(back) }
        #expect(stack.children.contains { $0 === mini })
        content.goBack(nil)
        try await waitUntil { content.title == "Runners" && content.validateMenuItem(forward) }
        model.showRunners(host.managedMacsRelay.report(for: coordinator.id, on: host), on: coordinator.id)
        try await waitUntil { !content.validateMenuItem(forward) }
        content.goForward(nil)
        #expect(model.shownPane == .settings(.runners))
        let summary = try #require(content.navigationItems.first { $0.itemIdentifier.rawValue == "runner-summary" })
        #expect(!summary.isHidden && window.titleVisibility == .hidden)
        await client.remove(coordinator.id)
        try await waitUntil { content.title == "XcodeHomeRunner" && summary.isHidden }
        #expect(window.titleVisibility == .visible)
        #expect(!content.validateMenuItem(ClientSplitViewController.findCommand()))
    }

    @Test func submittedRunStaysSelectedWhenItFinishesOutsideTheFilter() throws {
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.test)))
        var submitted = HostRun(operation: operation, client: client)
        let other = HostRun(operation: operation, client: client, requestedAt: submitted.requestedAt.addingTimeInterval(1))
        let browser = RunBrowser()
        let beforeSubmission = browser.selection
        browser.selection = .submitted(.mac(submitted.id))
        browser.show(RunReport(runs: [other]), selectionAtRequest: beforeSubmission)
        let pending = browser.history(in: [])
        #expect(pending.current == nil && pending.selection == .submitted(.mac(submitted.id)))
        browser.show(RunReport(runs: [other, submitted]), selectionAtRequest: browser.selection)
        let arrived = browser.history(in: [])
        #expect(arrived.visibleID == .mac(submitted.id))
        #expect(arrived.current?.row.context == "Laptop")
        browser.selection = arrived.selection
        browser.filter = .active
        submitted.runner = "Mini"
        submitted.state = .interrupted
        submitted.finishedAt = submitted.requestedAt.addingTimeInterval(125)
        let cache = try #require(CompilationCacheUsage(hits: 3, cacheableTasks: 4))
        submitted.compilationCache = cache
        browser.show(RunReport(runs: [other, submitted]), selectionAtRequest: browser.selection)
        let hidden = browser.history(in: [])
        #expect(hidden.rows.map(\.id) == [.mac(other.id)])
        #expect(hidden.visibleID == nil && hidden.current?.id == .mac(submitted.id))
        #expect(hidden.current?.row.context == "Laptop → Mini")
        #expect(hidden.current?.row.duration == "2m 5s")
        #expect(hidden.current?.matches("Cache hits \(cache.percent)") == true)
        browser.filter = .failed
        browser.search = "Mini"
        #expect(browser.history(in: []).visibleID == .mac(submitted.id))
        browser.search = "missing"
        #expect(browser.history(in: []).current?.id == .mac(submitted.id))
        browser.source = .github
        browser.search = ""
        #expect(browser.history(in: []).current?.id == .mac(submitted.id))
        browser.show(RunReport(runs: [other]), selectionAtRequest: browser.selection)
        #expect(browser.history(in: []).selection == .none)
    }

    @Test func macRunFiltersKeepCleanupWarningsSeparateFromTheOutcome() {
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let workflow = WorkflowInvocation(file: "ci.yml", event: "push", repository: "owner/App", sha: "abc123",
                                          ref: "refs/heads/main", base: "", definition: "", localWorkflows: [:], routingLabels: [])
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .workflow(workflow))
        var run = HostRun(operation: operation, client: client)
        run.state = .failed
        run.finishedAt = .now
        #expect(!RunBrowser.Filter.attention.includes(.mac(run, job: nil)))
        run.cleanupWarning = true
        let failed = RunBrowser.Item.mac(run, job: nil)
        #expect(RunBrowser.Filter.failed.includes(failed))
        #expect(RunBrowser.Filter.attention.includes(failed))
        run.state = .succeeded
        run.workflowSkipped = true
        #expect(!RunBrowser.Filter.succeeded.includes(.mac(run, job: nil)))
    }

    enum MacRunCase: CaseIterable {
        case succeeded, failed, interruptedAfterExit, interruptedBeforeExit
        case active, finishedLocally, localError, stoppedAfterExit, stoppedBeforeExit
    }

    @Test(arguments: MacRunCase.allCases)
    func macRunStatus(_ row: MacRunCase) {
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        var run = HostRun(operation: operation, client: client)
        run.state = .running
        let running = run
        let error = ClientJob.Phase.failed("Invalid result bundle.", exitCode: 0)

        func check(_ local: ClientJob.Phase?, _ title: String, _ state: HostRun.State,
                   code: Int32? = nil, transferStopped: Bool = false) {
            let status = MacRunStatus(run, local: local)
            #expect(status.title == title)
            #expect(status.state == state)
            #expect(status.visibleExitCode == code)
            #expect(status.transferStopped == transferStopped)
            #expect(status.active == (state == .running || state == .collecting))
            #expect(status.succeeded == (title == "Success"))
            #expect(status.failed == (state == .failed || state == .interrupted))
        }

        switch row {
        case .succeeded:
            run.record(.operation(.exited(0)))
            run.record(.operation(.finished()))
            check(error, "Success", .succeeded)
            run.workflowSkipped = true
            check(nil, "Skipped", .succeeded)
        case .failed:
            run.record(.refused("No runner available."))
            check(nil, "Failure", .failed)
            run = running
            run.record(.operation(.exited(0)))
            run.record(.refused("Invalid result bundle."))
            check(error, "Failure", .failed, code: 0)
            run = running
            run.record(.operation(.exited(65)))
            run.record(.operation(.finished()))
            check(.finished(0, skipped: false), "Failure", .failed, code: 65)
        case .interruptedAfterExit:
            run.state = .interrupted
            run.finishedAt = .now
            run.exitCode = 0
            check(error, "Success", .succeeded, transferStopped: true)
            run.workflowSkipped = true
            check(nil, "Skipped", .succeeded, transferStopped: true)
            run.workflowSkipped = false
            run.exitCode = 65
            check(nil, "Failure", .failed, code: 65, transferStopped: true)
        case .interruptedBeforeExit:
            run.state = .interrupted
            run.finishedAt = .now
            check(error, "Interrupted", .interrupted)
        case .active:
            check(nil, "In progress", .running)
            run.record(.operation(.exited(0)))
            check(.running("Receiving results…"), "Collecting", .collecting)
        case .finishedLocally:
            check(.finished(0, skipped: false), "Success", .succeeded)
            check(.finished(0, skipped: true), "Skipped", .succeeded)
            check(.finished(65, skipped: false), "Failure", .failed, code: 65)
        case .localError:
            check(error, "Could not complete run", .failed, code: 0)
            check(.failed("Disconnected.", exitCode: nil), "Could not complete run", .failed)
            check(.failed("Disconnected.", exitCode: 65), "Could not complete run", .failed, code: 65)
        case .stoppedAfterExit:
            check(.stopped(exitCode: 0, skipped: false), "Success", .succeeded, transferStopped: true)
            check(.stopped(exitCode: 0, skipped: true), "Skipped", .succeeded, transferStopped: true)
            check(.stopped(exitCode: 65, skipped: false), "Failure", .failed, code: 65, transferStopped: true)
        case .stoppedBeforeExit:
            check(.stopped(exitCode: nil, skipped: false), "Stopped", .interrupted)
        }
    }

    @MainActor final class NotificationRecorder: RunNotificationCenter {
        let suite = UUID().uuidString
        var status = UNAuthorizationStatus.authorized
        var checks = 0
        var requests = 0
        var posted: [RunNotification] = []
        var delivered: [String] = []
        var removed: [String] = []

        deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

        func install(on pairing: PairedMacs) throws -> RunNotifications {
            let notifications = RunNotifications(center: self, defaults: try #require(UserDefaults(suiteName: suite)), pairing: pairing)
            pairing.clientJobs.notifications = notifications
            return notifications
        }

        func authorizationStatus() async -> UNAuthorizationStatus {
            checks += 1
            return status
        }

        func requestPermission() async throws -> Bool {
            requests += 1
            status = .denied
            return false
        }

        func post(_ notification: RunNotification) { posted.append(notification) }
        func deliveredIdentifiers() async -> [String] { delivered }
        func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
            removed.append(contentsOf: identifiers)
        }
    }

    // Exercise detail visibility and sheet transitions without ordering a window on screen.
    final class ClientWindow: NSWindow {
        override var isVisible: Bool { true }
        override var occlusionState: NSWindow.OcclusionState { .visible }
    }

    @Test(arguments: RunNotification.Preference.allCases)
    func runNotificationContentAndExclusions(preference: RunNotification.Preference) throws {
        let id = HostRun.ID(client: UUID(), submission: UUID())
        let title = "Test · Reader"
        let outcomes: [(Int32?, Bool, String)] = [
            (0, false, "Succeeded."),
            (65, false, "Failed (exit 65)."),
            (nil, true, "Could not complete run."),
            (0, true, "Succeeded, but there was a problem with its results."),
            (65, true, "Failed (exit 65)."),
        ]
        for (code, issue, body) in outcomes {
            func notification(_ action: RunPlan.Action = .test, cancelled: Bool = false, visible: Bool = false) -> RunNotification? {
                RunNotification(preference: preference, id: id, title: title, action: action,
                                exitCode: code, workflowSkipped: false, hasIssue: issue, isCancelled: cancelled, isDetailVisible: visible)
            }
            #expect(notification(.archive) == nil)
            #expect(notification(cancelled: true) == nil)
            #expect(notification(visible: true) == nil)
            if preference == .off || (preference == .failures && code == 0 && !issue) {
                #expect(notification() == nil)
            } else {
                let notice = try #require(notification())
                #expect(notice.title == title && notice.body == body)
                #expect(notice.id == id)
                #expect(Set(notice.id.notificationInfo.keys) == ["dashboard", "submission"])
                #expect(HostRun.ID(notificationInfo: notice.id.notificationInfo) == id)
                #expect(notice.id.notificationIdentifier == "\(id.client.uuidString).\(id.submission.uuidString)")
            }
        }
    }

    @Test(arguments: RunNotification.Preference.allCases, [false, true])
    func skippedWorkflowNotifications(preference: RunNotification.Preference, hasIssue: Bool) {
        let id = HostRun.ID(client: UUID(), submission: UUID())
        let notice = RunNotification(preference: preference, id: id, title: "Workflow · ci.yml",
                                     action: .workflow, exitCode: 0, workflowSkipped: true, hasIssue: hasIssue,
                                     isCancelled: false, isDetailVisible: false)
        if preference == .off || (preference == .failures && !hasIssue) {
            #expect(notice == nil)
        } else {
            #expect(notice?.body == (hasIssue ? "Skipped, but there was a problem with its results." : "Skipped."))
        }
    }

    @Test func runNotificationPermissionIsRequestedOnlyWhenEnablingNotifications() async throws {
        let center = NotificationRecorder()
        center.status = .notDetermined
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let notifications = try center.install(on: client)
        #expect(notifications.preference == .off)
        await notifications.select(.off)
        #expect(center.checks == 0 && center.requests == 0)
        await notifications.select(.failures)
        #expect(center.requests == 1)
        await notifications.select(.all)
        #expect(center.requests == 1)
        let restored = try center.install(on: client)
        #expect(restored.preference == .all)
        let app = Client(pairing: client)
        app.menuNeedsUpdate(app.statusMenu)
        let submenu = try #require(app.statusMenu.item(withTitle: "Run Notifications")?.submenu)
        #expect(submenu.items.filter { $0.state == .on }.map(\.title) == ["All Finished Runs"])
        try await waitUntil { submenu.item(withTitle: "Open Notification Settings…")?.isHidden == false }
        #expect(submenu.item(withTitle: "Notifications are off in System Settings.")?.isHidden == false)
        #expect(center.requests == 1)
    }

    @Test func onlyUnseenClientCompletionsPostAndOpeningTheRunRemovesItsNotification() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let client = try pairedClient(host: host)
        let jobs = client.clientJobs
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        let plan = RunPlan(scheme: "Reader")
        let off = jobs.submit(plan, to: host)
        await off.task?.value
        #expect(off.isUnopenedFailure && center.posted.isEmpty && center.checks == 0)
        await notifications.select(.failures)
        let visible = jobs.submit(plan, to: host)
        visible.isDetailVisible = true
        let stopped = jobs.submit(plan, to: host)
        stopped.stop()
        await visible.task?.value
        await stopped.task?.value
        #expect(center.posted.isEmpty)
        let job = jobs.submit(plan, to: host)
        await job.task?.value
        #expect(center.posted.map(\.id) == [job.id])
        let notice = try #require(center.posted.first)
        #expect(notice.title == "Build · Reader")
        #expect(notice.body == "Could not complete run.")
        #expect(notifications.presentationOptions(for: job.id) == [.banner, .list])
        _ = NSApplication.shared
        let content = ClientSplitViewController(model: ClientWindowModel(pairing: client))
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
        }
        notifications.didFinishLaunching { [weak content] in content?.openRun($0) }
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: notice.id.notificationInfo)
        content.viewDidAppear()
        #expect(job.isDetailVisible)
        #expect(notifications.presentationOptions(for: job.id).isEmpty)
        #expect(!job.isUnopenedFailure && center.removed == [job.id.notificationIdentifier])
        center.status = .denied
        let denied = jobs.submit(plan, to: host)
        await denied.task?.value
        #expect(denied.isUnopenedFailure && client.runMenu.failures.first?.id == denied.id)
        #expect(center.posted.map(\.id) == [job.id])
        await notifications.select(.off)
        center.status = .authorized
        await jobs.submit(plan, to: host).task?.value
        #expect(center.posted.map(\.id) == [job.id])
    }

    @Test func runToolbarFollowsTheDisplayedJob() async throws {
        _ = NSApplication.shared
        let coordinator = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let pairing = try pairedClient(host: coordinator)
        let model = ClientWindowModel(pairing: pairing)
        let content = ClientSplitViewController(model: model)
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
            await pairing.shutDown()
        }
        let stop = try #require(content.actionItems.first { $0.itemIdentifier == .init("stopRun") })
        let again = try #require(content.actionItems.first { $0.itemIdentifier == .init("runAgain") })
        let job = pairing.clientJobs.submit(RunPlan(scheme: "Reader"), to: coordinator)
        content.openRun(job.id)
        content.viewDidAppear()
        #expect(!stop.isHidden && again.isHidden)
        let task = try #require(job.task)
        let stopAction = try #require(stop.action)
        try #require(content.tryToPerform(stopAction, with: stop))
        #expect(task.isCancelled)
        await task.value
        try await waitUntil { stop.isHidden && !again.isHidden }

        content.showRun(job.id)
        try await waitUntil { model.browser.openedRun == job.id }
        model.browser.selection = .none
        let repeatAction = try #require(again.action)
        try #require(content.tryToPerform(repeatAction, with: again))
        let sheet = try #require(content.presentedViewControllers?.first as? NSHostingController<NewRunView>)
        #expect(sheet.rootView.plan.scheme == "Reader")
        try sheet.rootView.finish(nil)
        try await waitUntil { window.attachedSheet == nil }
        content.goBack(nil)
        try await waitUntil { model.browser.openedRun == nil && stop.isHidden && again.isHidden }
    }

    @Test func aPendingSelectionCannotAcknowledgeAJobAfterTheClientCloses() async throws {
        _ = NSApplication.shared
        let coordinator = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let pairing = try pairedClient(host: coordinator)
        let model = ClientWindowModel(pairing: pairing)
        let content = ClientSplitViewController(model: model)
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
            await pairing.shutDown()
        }
        let first = pairing.clientJobs.submit(RunPlan(scheme: "First"), to: coordinator)
        content.openRun(first.id)
        try await waitUntil { first.isDetailVisible }

        let job = pairing.clientJobs.submit(RunPlan(scheme: "Reader"), to: coordinator)
        model.browser.showSubmission(.mac(job.id))
        content.viewDidDisappear()
        await job.task?.value
        #expect(job.isUnopenedFailure)
        content.viewWillAppear()
        content.viewDidAppear()
        #expect(job.isDetailVisible && !job.isUnopenedFailure)
    }

    @Test func dismissingALocalFailureRemovesItsNotification() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let client = try pairedClient(host: host)
        let jobs = client.clientJobs
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        await notifications.select(.failures)
        let job = jobs.submit(RunPlan(scheme: "Reader"), to: host)
        await job.task?.value
        #expect(center.posted.map(\.id) == [job.id])

        jobs.dismiss(job)
        #expect(jobs.jobs.isEmpty)
        #expect(center.removed == [job.id.notificationIdentifier])
    }

    @Test func aNotificationReturnsToTheSubmittingMacAfterSwitchingGroups() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let service = managedMac(named: host.management.name, at: root.appending(path: "Local"))
        defer { await closeAuditLogs(service) }
        let pairing = try pairedClient(host: shown)
        defer {
            await pairing.shutDown()
            await host.management.shutDown()
        }
        await pairing.checkStatus(of: shown.id, at: endpoint)
        let model = ClientWindowModel(pairing: pairing, service: service)
        _ = NSApplication.shared
        let content = ClientSplitViewController(model: model)
        let center = NotificationRecorder()
        let notifications = try center.install(on: pairing)
        await notifications.select(.failures)
        notifications.didFinishLaunching { [weak content] in content?.openRun($0) }
        #expect(model.coordinator?.localSettings === service)
        model.showPairedHost()
        let source = directory.appending(path: "Package.swift")
        try Data().write(to: source)
        let jobs = pairing.clientJobs
        let remote = jobs.submit(RunPlan(source: source, scheme: "App"), to: shown,
                                 installation: service.installation, endpoint: { _ in endpoint })
        model.showThisMac()
        #expect(model.coordinator?.localSettings === service)
        await remote.task?.value
        #expect(remote.exitCode == 3)
        let remoteNotice = try #require(center.posted.first)
        let local = try jobs.submit(RunPlan(scheme: "Missing checkout"), on: service)
        model.showPairedHost()
        await local.task?.value
        let localNotice = try #require(center.posted.first { $0.id == local.id })
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: localNotice.id.notificationInfo)
        #expect(model.coordinator?.localSettings === service)
        #expect(model.shownPane == .runs && model.browser.selection == .submitted(.mac(local.id)))
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: remoteNotice.id.notificationInfo)
        #expect(model.coordinator?.remoteHost == shown)
        #expect(model.shownPane == .runs && model.browser.selection == .submitted(.mac(remote.id)))
        await pairing.remove(shown.id)
        try await waitUntil { model.coordinator?.localSettings === service }
        #expect(jobs.jobs.map(\.id) == [local.id])
    }

    @Test func anUnavailableRunStillOpensFromItsNotificationAfterQuit() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        host.setPaused(true)
        let source = directory.appending(path: "Package.swift")
        try Data().write(to: source)
        let client = try pairedClient(host: shown)
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        await notifications.select(.failures)
        let job = client.clientJobs.submit(RunPlan(source: source, scheme: "App"), to: shown,
                                                 installation: .init(homeDirectory: root), endpoint: { _ in endpoint })
        await job.task?.value
        let report = await host.operations.history.report()
        await host.management.shutDown()
        #expect(report.runs.first { $0.id == job.id }?.state == .failed)
        let notice = try #require(center.posted.first)
        #expect(notice.body == "Could not complete run.")
        await client.shutDown()
        #expect(center.removed.isEmpty)

        let relaunched = try pairedClient(host: shown)
        let restored = try center.install(on: relaunched)
        let browser = RunBrowser()
        await restored.respond(to: UNNotificationDefaultActionIdentifier, userInfo: notice.id.notificationInfo)
        restored.didFinishLaunching { browser.showSubmission(.mac($0)) }
        #expect(browser.selection == .submitted(.mac(job.id)))
        browser.show(report, selectionAtRequest: browser.selection)
        #expect(browser.history(in: []).visibleID == .mac(job.id))
    }

    @Test func removingACoordinatorClearsOnlyItsDeliveredNotificationsFromPreviousLaunches() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let store = MemorySecretStore()
        let client = try pairedClient(host: host, store: store)
        let center = NotificationRecorder()
        let first = HostRun.ID(client: host.id, submission: UUID())
        let second = HostRun.ID(client: host.id, submission: UUID())
        let other = HostRun.ID(client: UUID(), submission: first.submission)
        center.delivered = [first, other, second].map(\.notificationIdentifier)
        _ = try center.install(on: client)

        store.remove()
        client.reload()
        try await waitUntil { !center.removed.isEmpty }
        #expect(center.removed == [first.notificationIdentifier, second.notificationIdentifier])
    }

    @Test func notificationClickSelectsTheRunWhenItsHistoryArrivesAfterLaunch() async throws {
        let pairing = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.test)))
        let run = HostRun(operation: operation, client: pairing)
        let another = HostRun(operation: operation, client: pairing)
        let client = try pairedClient(host: PairedMac(pairing: pairing, hostID: UUID()))
        let notifications = try NotificationRecorder().install(on: client)
        let browser = RunBrowser()
        var opened: [HostRun.ID] = []
        let beforeClick = browser.selection
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: run.id.notificationInfo)
        notifications.didFinishLaunching { id in
            opened.append(id)
            browser.showSubmission(.mac(id))
        }
        #expect(opened == [run.id])
        browser.show(RunReport(runs: [another]), selectionAtRequest: beforeClick)
        #expect(browser.history(in: []).selection == .submitted(.mac(run.id)))
        browser.show(RunReport(runs: [another, run]), selectionAtRequest: browser.selection)
        #expect(browser.history(in: []).visibleID == .mac(run.id))
        await notifications.respond(to: UNNotificationDismissActionIdentifier, userInfo: run.id.notificationInfo)
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: ["submission": "invalid"])
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: another.id.notificationInfo)
        #expect(opened == [run.id, another.id])
        #expect(browser.selection == .run(.mac(another.id)))
    }

    @Test func historyRequestedAfterSelectionClearsAMissingMacRunWithoutALocalJob() {
        let browser = RunBrowser()
        browser.showSubmission(.mac(HostRun.ID(client: UUID(), submission: UUID())))
        browser.show(RunReport(runs: []), selectionAtRequest: browser.selection)
        let history = browser.history(in: [])
        #expect(history.selection == .none)
        #expect(history.submissionMessage == nil)
    }

    @Test func runMenuFollowsOnlyJobsSubmittedInThisApp() async throws {
        let pairing = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let host = PairedMac(pairing: pairing, hostID: UUID())
        let client = try pairedClient(host: host)
        let jobs = client.clientJobs
        let browser = RunBrowser()
        var operation = RemoteOperation(repository: "App", name: "Reader", directory: "",
                                        command: .xcode(.init(.build, arguments: ["--scheme=Reader"])))
        let cli = HostRun(operation: operation, client: pairing)
        var other = HostRun(operation: operation, client: HostPairing(id: UUID(), name: "Other", key: Data()))
        other.state = .failed
        other.finishedAt = .now
        let external = RunReport(runs: [cli, other])
        browser.show(external, selectionAtRequest: .initial)
        jobs.trimCompleted(for: host.id, report: external)
        #expect(client.runMenu.icon == .idle)
        for item in browser.history(in: [], jobs: jobs.jobs).rows { #expect(!item.row.isUnopenedFailure) }

        // A missing checkout fails locally without connecting to a coordinator.
        let job = jobs.submit(RunPlan(scheme: "Reader"), to: host)
        job.isDetailVisible = true
        job.isDetailVisible = false
        #expect(client.runMenu.icon == .active)
        #expect(client.runMenu.inProgress.map(\.id) == [job.id])
        operation.submission = .init(id: job.id.submission, requestedAt: .now)
        var run = HostRun(operation: operation, client: pairing)
        run.state = .interrupted
        run.finishedAt = .now
        let report = RunReport(runs: [cli, other, run])
        await job.task?.value
        jobs.trimCompleted(for: host.id, report: report)
        browser.show(report, selectionAtRequest: .initial)
        #expect(client.runMenu.inProgress.isEmpty)
        #expect(client.runMenu.icon == .failure)
        let failure = try #require(client.runMenu.failures.first)
        #expect(failure.id == run.id && failure.title == run.title)
        #expect(failure.status == "Could not complete run")
        browser.filter = .succeeded
        browser.source = .github
        browser.search = "missing"
        browser.showSubmission(.mac(failure.id))
        let history = browser.history(in: [], jobs: jobs.jobs)
        #expect(history.visibleID == .mac(job.id))
        #expect(history.current?.row.isUnopenedFailure == true)
        #expect(history.current?.matches("Unopened") == false)
        job.isDetailVisible = true
        job.isDetailVisible = false
        #expect(history.current?.row.isUnopenedFailure == false)
        #expect(client.runMenu.icon == .idle && client.runMenu.failures.isEmpty)
        #expect(browser.history(in: [], jobs: jobs.jobs).current?.row.status == "Interrupted")
        jobs.trimCompleted(for: host.id, report: external)
        #expect(jobs.jobs.isEmpty)
    }

    @Test func runMenuExcludesJobsStillStoppingOnAPreviousCoordinator() async throws {
        let previous = PairedMac(pairing: HostPairing(id: UUID(), name: "Previous", key: Data()), hostID: UUID())
        let current = PairedMac(pairing: HostPairing(id: UUID(), name: "Current", key: Data()), hostID: UUID())
        let store = MemorySecretStore()
        let client = try pairedClient(host: previous, store: store)
        let jobs = client.clientJobs
        let old = jobs.submit(RunPlan(scheme: "Old"), to: previous)
        #expect(client.runMenu.icon == .active)

        // Take both snapshots before yielding to the task that removes the old job.
        store.remove()
        client.reload()
        try #require(jobs.jobs.first === old && old.task != nil)
        #expect(client.runMenu.inProgress.isEmpty)
        #expect(client.runMenu.icon == .idle)

        try store.write(JSONEncoder().encode([current]))
        client.reload()
        let job = jobs.submit(RunPlan(scheme: "New"), to: current)
        #expect(client.runMenu.inProgress.map(\.id) == [job.id])
        #expect(client.runMenu.icon == .active)
        await client.shutDown()
    }

    @Test(arguments: [nil, RunPlan.Action.build, .archive])
    func failureBehindNewRunSheetStaysUnopenedUntilItsDetailReturns(submission: RunPlan.Action?) async throws {
        _ = NSApplication.shared
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32)), hostID: UUID())
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([host]))
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        let content = ClientSplitViewController(model: ClientWindowModel(pairing: client))
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
        }
        let jobs = client.clientJobs
        let job = jobs.submit(RunPlan(scheme: "First"), to: host)
        content.openRun(job.id)
        content.viewDidAppear()
        try #require(job.isDetailVisible)

        let command = ClientSplitViewController.newRunCommand()
        let action = try #require(command.action)
        try #require(content.tryToPerform(action, with: command))
        let sheet = try #require(content.presentedViewControllers?.first as? NSHostingController<NewRunView>)
        try #require(window.attachedSheet != nil)
        await job.task?.value
        #expect(job.isUnopenedFailure)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        #expect(job.isUnopenedFailure)

        if submission == .archive {
            sheet.rootView.archived(UUID())
        } else {
            try sheet.rootView.finish(submission.map { RunPlan(action: $0, scheme: "Next") })
        }
        try await waitUntil { window.attachedSheet == nil }
        if submission == .build {
            let next = try #require(jobs.jobs.first { $0 !== job })
            await next.task?.value
            #expect(next.isDetailVisible)
        }
        #expect(job.isUnopenedFailure == (submission != nil))
    }

    @Test func runMenuKeepsAFailureInReachWhenManyRunsAreActive() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let client = try pairedClient(host: host)
        let jobs = client.clientJobs
        let failed = jobs.submit(RunPlan(scheme: "First"), to: host)
        await failed.task?.value
        let active = (1...RunMenu.limit).map { jobs.submit(RunPlan(scheme: "Build \($0)"), to: host) }
        let menu = client.runMenu
        #expect(menu.icon == .failure)
        #expect(menu.inProgress.map(\.id) == active.reversed().dropLast().map(\.id))
        #expect(menu.failures.map(\.id) == [failed.id])
        #expect(menu.remaining == 1)
        failed.isDetailVisible = true
        #expect(client.runMenu.icon == .active && client.runMenu.remaining == 0)
        for job in active { job.stop() }
        for job in active { await job.task?.value }
        #expect(client.runMenu.icon == .idle)
        for job in active { #expect(!job.isUnopenedFailure) }
    }

    @Test func staleRunHistoryUsesTheLastSuccessfulReadUntilItRecovers() {
        let browser = RunBrowser()
        browser.failure = "Offline"
        #expect(browser.staleSince == nil)
        let checked = Date.now
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.test)))
        let waiting = HostRun(operation: operation, client: client, requestedAt: checked.addingTimeInterval(-60))
        var finished = HostRun(operation: operation, client: client, requestedAt: checked.addingTimeInterval(-30))
        finished.state = .succeeded
        finished.finishedAt = checked
        let report = RunReport(runs: [finished, waiting])
        browser.show(report, selectionAtRequest: browser.selection, at: checked)
        browser.selection = browser.history(in: []).selection
        browser.failure = "Offline"
        #expect(browser.staleSince == checked)
        let stale = browser.history(in: [])
        #expect(stale.inProgress.map(\.id) == [.mac(waiting.id)])
        #expect(stale.rows.map(\.id) == [.mac(waiting.id), .mac(finished.id)])
        #expect(stale.visibleID == .mac(waiting.id))
        browser.filter = .active
        #expect(browser.history(in: []).rows.map(\.id) == [.mac(waiting.id)])

        browser.filter = .all
        browser.show(report, selectionAtRequest: browser.selection, at: checked.addingTimeInterval(30))
        #expect(browser.staleSince == nil && browser.failure == nil)
        let recovered = browser.history(in: [])
        #expect(recovered.inProgress.map(\.id) == [.mac(waiting.id)])
        #expect(recovered.remaining.map(\.id) == [.mac(finished.id)])
    }
}
