import AppKit
import Network
import NavigationStackController
import Observation
import ObservationBridge
import ServiceManagement
import SwiftUI
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

struct RunMenu {
    enum Icon: String {
        case idle = "hammer.circle"
        case active = "play.circle.fill"
        case failure = "exclamationmark.triangle.fill"

        var description: String {
            switch self {
            case .idle: "XcodeHomeRunner"
            case .active: "XcodeHomeRunner · Run in progress"
            case .failure: "XcodeHomeRunner · Unopened failure"
            }
        }
    }

    struct Item {
        let id: HostRun.ID
        let title: String
        let status: String
    }

    static let limit = 5
    let inProgress: [Item]
    let failures: [Item]
    let remaining: Int

    var icon: Icon {
        if !failures.isEmpty { return .failure }
        return inProgress.isEmpty ? .idle : .active
    }

    @MainActor init(jobs: [DashboardJob], pairingID: HostPairing.ID?) {
        var active: [Item] = []
        var unopened: [Item] = []
        for job in jobs where job.id.dashboard == pairingID && job.plan.action != .archive {
            guard job.task != nil || job.isUnopenedFailure else { continue }
            let item = Item(id: job.id, title: job.title, status: job.status)
            if job.isUnopenedFailure { unopened.append(item) }
            else { active.append(item) }
        }
        // Keep at least one failure reachable even when every slot could be filled by active runs.
        inProgress = Array(active.prefix(unopened.isEmpty ? Self.limit : Self.limit - 1))
        failures = Array(unopened.prefix(Self.limit - inProgress.count))
        remaining = active.count + unopened.count - inProgress.count - failures.count
    }

    @MainActor func addItems(to menu: NSMenu, target: AnyObject, action: Selector) {
        func add(_ items: [Item], title: String, symbol: String) {
            guard !items.isEmpty else { return }
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: title))
            for run in items {
                let item = menu.addItem(withTitle: run.title, action: action, keyEquivalent: "")
                item.target = target
                item.representedObject = run.id
                item.subtitle = run.status
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: run.status)
            }
        }
        add(inProgress, title: "In Progress", symbol: HostRun.State.running.symbol)
        add(failures, title: "Unopened Failures", symbol: HostRun.State.failed.symbol)
        if remaining > 0 {
            let title = remaining == 1 ? "Show 1 More Run" : "Show \(remaining) More Runs"
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = target
        }
    }
}

extension PairedMacs {
    var runMenu: RunMenu { RunMenu(jobs: dashboardJobs.jobs, pairingID: dashboardHost?.id) }

    func observeStatusButton(_ button: NSButton) -> PortableObservationTracking.Token {
        withPortableContinuousObservation { [weak self, weak button] _ in
            guard let self, let button else { return }
            let icon = runMenu.icon
            let image = NSImage(systemSymbolName: icon.rawValue, accessibilityDescription: icon.description)
            image?.isTemplate = true
            button.image = image
            button.toolTip = icon.description
            button.setAccessibilityLabel(icon.description)
        }
    }
}

/// The app opened without a host: a menu bar item and a window that show the host paired with this Mac.
///
/// It creates no runner folders or execution pool, registers no runners, and keeps only its pairing in the Keychain.
/// It stays in the menu bar after its window closes, and is in the Dock only while the window is open.
@MainActor
final class Dashboard: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private let pairing: PairedMacs
    private var windowController: NSWindowController?
    private var settingsWindow: NSWindow?
    private lazy var openAtLogin = NSButton(
        checkboxWithTitle: "Open dashboard at login", target: self, action: #selector(changeOpenAtLogin(_:))
    )
    private var content: DashboardSplitViewController? { windowController?.contentViewController as? DashboardSplitViewController }
    private var statusItem: NSStatusItem?
    /// Shows the most recent status when the menu opens.
    let statusMenu = NSMenu()
    private var statusObservation: PortableObservationTracking.Token?
    private var stopped = false

    init(pairing: PairedMacs) {
        self.pairing = pairing
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        RunNotifications.install(for: pairing)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setUpLoginItem()
        installMainMenu()
        installStatusItem()
        pairing.start()
        // A CLI command can change the pairing in a separate process.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(hostChangedByCommand(_:)), name: HostControl.dashboardHostChangedNotification,
            object: nil
        )
        pairing.startDashboardUpdates()
        showWindow(nil)
        pairing.dashboardJobs.notifications?.didFinishLaunching { [weak self] in self?.openRun($0) }
        print("Dashboard started.")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(nil)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if stopped { return .terminateNow }
        if let confirmation = pairing.dashboardJobs.quitConfirmation, !sender.confirmQuit(message: confirmation.message) {
            return .terminateCancel
        }
        Task {
            await pairing.shutDown()
            stopped = true
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func showWindow(_ select: ((DashboardSplitViewController) -> Void)?) {
        if windowController == nil {
            windowController = makePaneWindowController(
                content: DashboardSplitViewController(model: DashboardWindowModel(pairing: pairing)),
                autosaveName: "XcodeHomeRunnerDashboard"
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification,
                object: windowController?.window
            )
        }
        // Select before showing the window so reopening it doesn't acknowledge the previous run.
        if let content { select?(content) }
        // The window's menus are in the menu bar only for an app that is in the Dock.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
        windowController?.showWindow(nil)
    }

    @objc private func hostChangedByCommand(_ notification: Notification) {
        pairing.reload()
    }

    @objc private func windowWillClose(_ notification: Notification) {
        let windows = [windowController?.window, settingsWindow].compactMap { $0 }
        let closing = notification.object as? NSWindow
        if !windows.contains(where: { $0 !== closing && $0.isVisible }) {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }

    // macOS uses notRegistered both on first launch and after the person removes the login item.
    private static let didSetUpLoginItem = "didSetUpDashboardLoginItem"

    /// A Mac promoted to a host starts from its LaunchAgent. An old dashboard login item can still open this copy.
    static func retireLoginItemForHost() {
        guard UserDefaults.standard.bool(forKey: didSetUpLoginItem) else { return }
        let service = SMAppService.mainApp
        let status = service.status
        guard status == .enabled || status == .requiresApproval else { return }
        do { try service.unregister() } catch {
            NSLog("Could not remove the dashboard login item: %@", error.localizedDescription)
        }
    }

    private func setUpLoginItem() {
        guard !UserDefaults.standard.bool(forKey: Self.didSetUpLoginItem) else { return }
        do {
            try registerLoginItemIfNeeded()
            UserDefaults.standard.set(true, forKey: Self.didSetUpLoginItem)
        } catch {
            NSLog("Could not register the dashboard to open at login: %@", error.localizedDescription)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if settingsWindow?.isVisible == true { refreshLoginItem() }
    }

    private func refreshLoginItem() {
        openAtLogin.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    private func registerLoginItemIfNeeded() throws {
        switch SMAppService.mainApp.status {
        case .enabled, .requiresApproval: break
        default: try SMAppService.mainApp.register()
        }
    }

    @objc private func changeOpenAtLogin(_ sender: NSButton) {
        let service = SMAppService.mainApp
        do {
            if sender.state == .on {
                try registerLoginItemIfNeeded()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else {
                try service.unregister()
            }
            UserDefaults.standard.set(true, forKey: Self.didSetUpLoginItem)
        } catch {
            NSApp.presentError(error)
        }
        refreshLoginItem()
    }

    @objc private func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let stack = NSStackView(views: [openAtLogin])
            stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: stack.fittingSize),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Dashboard Settings"
            window.contentView = stack
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: window
            )
        }
        refreshLoginItem()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button { statusObservation = pairing.observeStatusButton(button) }
        statusMenu.delegate = self
        item.menu = statusMenu
        statusItem = item
    }

    private func updateStatusMenu() {
        statusMenu.removeAllItems()
        if let host = pairing.dashboardHost {
            let item = statusMenu.addItem(withTitle: host.name, action: #selector(showHost(_:)), keyEquivalent: "")
            item.target = self
            if let report = pairing.answer(of: host.id)?.report {
                item.subtitle = "\(report.stateTitle) · \(report.jobSummary)"
                item.image = NSImage(systemSymbolName: report.stateSymbol, accessibilityDescription: report.stateTitle)?
                    .withSymbolConfiguration(.init(paletteColors: [report.stateTint]))
            } else {
                let connection = pairing.status(of: host.id)
                item.subtitle = connection.title
                item.image = NSImage(systemSymbolName: connection.systemImage, accessibilityDescription: connection.title)?
                    .withSymbolConfiguration(.init(paletteColors: [connection.tint]))
            }
        } else {
            statusMenu.addItem(withTitle: "Open Dashboard…", action: #selector(showHost(_:)), keyEquivalent: "").target = self
        }
        pairing.runMenu.addItems(to: statusMenu, target: self, action: #selector(showMenuRun(_:)))
        statusMenu.addItem(.separator())
        pairing.dashboardJobs.notifications?.addMenu(to: statusMenu)
        statusMenu.addItem(withTitle: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
        statusMenu.addItem(.separator())
        statusMenu.addItem(
            withTitle: "Quit XcodeHomeRunner", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"
        ).target = NSApplication.shared
    }

    @objc private func showHost(_ sender: Any?) {
        showWindow { $0.showRuns() }
    }

    @objc private func showMenuRun(_ sender: NSMenuItem) {
        openRun(sender.representedObject as? HostRun.ID)
    }

    func openRun(_ id: HostRun.ID?) {
        showWindow { $0.openRun(id) }
    }

    @objc private func showHelp(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://github.com/lynns-lab/XcodeHomeCloud/blob/main/Documentation/NativeHost.md")!)
    }

    /// The menus that people expect in the menu bar, in their usual order, with the commands that pair with Macs. The
    /// menu bar host has no menu bar of its own.
    private func installMainMenu() {
        let application = NSApplication.shared
        let main = NSMenu()
        @discardableResult func add(_ menu: NSMenu) -> NSMenu {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }

        let app = add(NSMenu(title: "XcodeHomeRunner"))
        app.addItem(item("About XcodeHomeRunner", #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
        app.addItem(.separator())
        let settings = item("Settings…", #selector(showSettings(_:)), ",")
        settings.target = self
        app.addItem(settings)
        app.addItem(.separator())
        let services = NSMenu(title: "Services")
        let servicesItem = item("Services", nil)
        servicesItem.submenu = services
        app.addItem(servicesItem)
        application.servicesMenu = services
        app.addItem(.separator())
        app.addItem(item("Hide XcodeHomeRunner", #selector(NSApplication.hide(_:)), "h"))
        app.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        app.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        app.addItem(.separator())
        app.addItem(item("Quit XcodeHomeRunner", #selector(NSApplication.terminate(_:)), "q"))

        let file = add(NSMenu(title: "File"))
        file.addItem(DashboardSplitViewController.newRunCommand())
        let addMac = item("Add Mac", nil)
        addMac.submenu = makeAddMacMenu()
        file.addItem(addMac)
        file.addItem(.separator())
        file.addItem(PaneSplitViewController.saveCommand())
        file.addItem(item("Close", #selector(NSWindow.performClose(_:)), "w"))

        let edit = add(NSMenu(title: "Edit"))
        edit.addItem(item("Undo", Selector(("undo:")), "z"))
        edit.addItem(item("Redo", Selector(("redo:")), "z", [.command, .shift]))
        edit.addItem(.separator())
        edit.addItem(item("Cut", #selector(NSText.cut(_:)), "x"))
        edit.addItem(item("Copy", #selector(NSText.copy(_:)), "c"))
        edit.addItem(item("Paste", #selector(NSText.paste(_:)), "v"))
        edit.addItem(item("Delete", #selector(NSText.delete(_:))))
        edit.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a"))
        edit.addItem(.separator())
        edit.addItem(DashboardSplitViewController.findCommand())

        let view = add(NSMenu(title: "View"))
        view.addItem(DashboardSplitViewController.refreshCommand())
        view.addItem(.separator())
        view.addItem(PaneSplitViewController.sidebarCommand())
        view.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]))

        let go = add(NSMenu(title: "Go"))
        go.addItem(DashboardSplitViewController.backCommand())
        go.addItem(DashboardSplitViewController.forwardCommand())

        let window = add(NSMenu(title: "Window"))
        window.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        window.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        window.addItem(.separator())
        window.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        application.windowsMenu = window

        let help = add(NSMenu(title: "Help"))
        let guide = item("XcodeHomeRunner Help", #selector(showHelp(_:)), "?")
        guide.target = self
        help.addItem(guide)
        application.helpMenu = help

        application.mainMenu = main
    }

    /// Rebuild the Add Mac menu for the current pairing when it opens.
    private func makeAddMacMenu() -> NSMenu {
        let menu = NSMenu(title: "Add Mac")
        menu.delegate = self
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu !== statusMenu else { return updateStatusMenu() }
        menu.removeAllItems()
        if pairing.dashboardHost != nil {
            menu.addItem(withTitle: "Add Runner Mac…", action: #selector(addManagedMac(_:)), keyEquivalent: "").target = self
        } else {
            menu.addItem(withTitle: "Pair Host…", action: #selector(showMacOnDashboard(_:)), keyEquivalent: "").target = self
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(showMacOnDashboard(_:)): return content?.isAddingMac != true && pairing.macs.isEmpty
        case #selector(addManagedMac(_:)):
            guard content?.isAddingMac != true, let host = pairing.dashboardHost else { return false }
            return pairing.status(of: host.id) == .online && pairing.macsManaged(by: host.id).canAddMacs
        default: return true
        }
    }

    @objc private func showMacOnDashboard(_ sender: Any?) {
        showWindow(nil)
        content?.showMacOnDashboard(sender)
    }

    @objc private func addManagedMac(_ sender: Any?) {
        showWindow(nil)
        content?.addRunner()
    }
}

enum DashboardPage: Hashable {
    case runs
    case settings(HostPane)
}

/// The host ID invalidates the displayed controller when a command changes the pairing.
private struct DashboardPane: Hashable {
    let host: HostPairing.ID
    let pane: DashboardPage
}

@MainActor @Observable
final class DashboardWindowModel: PaneWindowModel {
    let pairing: PairedMacs
    var pane: DashboardPage
    private(set) var browser = RunBrowser()
    private(set) var panes: WindowPanes?
    private(set) var manager: PairedMac?
    private var runnerInventory: (session: UUID, macs: [RunnerMacStatus])?
    private(set) var inventoryFailure: String?
    @ObservationIgnored var addRunner: () -> Void = {}
    @ObservationIgnored private var pairingObservation: PortableObservationTracking.Token?
    @ObservationIgnored private var windowObservation: WindowObservation?
    @ObservationIgnored private var endpoint: NWEndpoint?
    private let capacity = RefreshTask()
    private let managerSettings = RefreshTask()
    private let history = RefreshTask()

    private func use(_ manager: PairedMac?) {
        guard self.manager != manager else { return }
        stopReads()
        self.manager = manager
        runnerInventory = nil
        inventoryFailure = nil
        browser = RunBrowser()
        guard let manager else { panes = nil; return }
        panes = WindowPanes(
            mac: MacPaneModel(macs: pairing, id: manager.id) { [weak self] in self?.pane = .runs },
            overview: OverviewModel(manager: .remote(pairing, manager)) { [weak self] in self?.addRunner() },
            makeOverview: { [weak self, pairing] scope in
                let model = OverviewModel(manager: .remote(pairing, manager), scope: scope, addMac: {})
                model.showRunners = { [weak self] in self?.pane = .settings(.runners) }
                return model
            },
            makeRunner: { [weak self, pairing] id in
                MacPaneModel(macs: pairing.macsManaged(by: manager.id), id: id,
                             relay: (pairing, manager.id)) { [weak self] in self?.pane = .runs }
            }
        )
    }

    isolated deinit { stop() }

    func start() {
        guard windowObservation == nil else { return }
        windowObservation = WindowObservation { [weak self] in self?.updateReads() }
    }

    func stop() {
        windowObservation = nil
        stopReads()
    }

    private func stopReads() {
        endpoint = nil
        runnerInventory?.macs.removeAll()
        panes?.stop()
        browser.stop()
        capacity.stop()
        managerSettings.stop()
        history.stop()
    }

    private var settingsPane: HostPane? {
        if case .settings(let pane) = shownPane { return pane }
        return nil
    }

    var connectionFailure: String? {
        guard let manager else { return nil }
        let status = pairing.status(of: manager.id)
        switch status {
        case .online: return nil
        case .checking: return pairing.paneMessage
        case .unreachable(let reason): return reason
        default: return pairing.paneMessage ?? status.title
        }
    }

    private var hasManagerEndpoint: Bool {
        guard let manager else { return false }
        return pairing.endpoint(for: manager) != nil
    }

    var waitingForManager: Bool { manager != nil && !hasManagerEndpoint && connectionFailure == nil }

    func jobReadFailure(for page: RunBrowser.ActionPage) -> String? {
        if let failure = page.details.failure { return failure }
        return hasManagerEndpoint ? nil : connectionFailure
    }

    var workflowSettings: GitHubReport? {
        guard let manager, hasManagerEndpoint else { return nil }
        // The GitHub reply precedes the managed Macs request, which can fail independently.
        return pairing.settings(of: manager.id)?.github
    }

    var loadingInventory: Bool { capacity.isRunning && inventoryFailure == nil && runnerInventory == nil }

    func loadingRuns(in sources: [ActionsView.Source]) -> Bool {
        guard shownPane == .runs, hasManagerEndpoint else { return false }
        if browser.source != .github, history.isRunning, browser.report == nil, browser.failure == nil { return true }
        return browser.source != .mac && browser.loadingActions(in: sources)
    }

    private func updateReads() {
        guard let manager, manager == pairing.dashboardHost, let panes else { return }
        defer {
            if shownPane == .runs { browser.start(pairing: pairing, manager: manager) }
            else { browser.stop() }
        }
        let managed = pairing.macsManaged(by: manager.id)
        guard let address = pairing.endpoint(for: manager) else {
            if endpoint != nil { stopReads() }
            if let message = connectionFailure {
                inventoryFailure = message
                browser.failure = message
            }
            return
        }
        if address != endpoint {
            stopReads()
            endpoint = address
            // The embedded dashboard has no menu bar status reader.
            if pairing.dashboardUpdates == nil {
                managerSettings.poll { [pairing] in await pairing.refresh(manager.id) }
            }
            capacity.poll { [weak self] in await self?.readCapacity(from: manager) }
            panes.startRotation(in: managed)
            history.poll(every: .seconds(4)) { [pairing, browser] in
                await browser.readHistory(from: manager, pairing: pairing)
            }
        }
        panes.select(settingsPane, managed: managed)
    }

    private func readCapacity(from manager: PairedMac) async {
        do {
            let report = try await pairing.requestManagedMacs(.listRunners, from: manager.id)
            try Task.checkCancellation()
            showRunners(report, on: manager.id)
        } catch {
            if !Task.isCancelled { inventoryFailure = error.localizedDescription }
        }
    }

    func refresh() {
        (pairing.dashboardUpdates ?? managerSettings).refresh()
        capacity.refresh()
        panes?.refreshRunners()
        history.refresh()
        browser.refresh()
    }

    func showRunners(_ report: ManagedMacsReport, on host: UUID) {
        inventoryFailure = nil
        pairing.macsManaged(by: host).show(report)
        runnerInventory = (report.session, report.runnerMacs.filter { !$0.isDedicatedVM })
    }

    func inventory(for host: UUID) -> [RunnerMacStatus]? {
        guard manager?.id == host else { return nil }
        let managed = pairing.macsManaged(by: host)
        if inventoryFailure != nil { return managed.runnerMacs }
        guard let runnerInventory else { return nil }
        guard runnerInventory.session == managed.session else { return managed.runnerMacs }
        return managed.runnerMacs?.map { $0.withNativeCapacity(from: runnerInventory.macs) }
    }

    init(pairing: PairedMacs, pane: HostPane? = nil) {
        self.pairing = pairing
        self.pane = pane.map(DashboardPage.settings) ?? .runs
        pairingObservation = withPortableContinuousObservation { [weak self, pairing] _ in
            self?.use(pairing.dashboardHost)
        }
    }

    var shownPane: DashboardPage {
        if case .settings(.managedMac(let id)) = pane, let host = pairing.dashboardHost,
           !pairing.macsManaged(by: host.id).listedMacs.contains(where: { $0.id == id }) { return .settings(.overview) }
        return pane
    }

    var sidebarGroups: [SidebarGroup] {
        guard let host = manager else { return [] }
        let managed = pairing.macsManaged(by: host.id)
        let relayAnswers = pairing.status(of: host.id) == .online
        let live = inventory(for: host.id)
        let activity = pairing.runnerActivity(of: host.id, sample: live?.first)
        func pane(_ page: DashboardPage) -> DashboardPane { DashboardPane(host: host.id, pane: page) }
        let general = SidebarGroup(title: nil, rows: [
            SidebarRow(pane: pane(.runs), title: "Runs", icon: .symbol("play.rectangle")),
            SidebarRow(pane: pane(.settings(.environments)), title: "Environments", icon: HostPane.environments.icon),
            SidebarRow(pane: pane(.settings(.overview)), title: "Settings", icon: HostPane.overview.icon),
        ])
        return [general] + SidebarGroup.runners(
            name: host.name, activity: activity, managed: managed, pane: { pane(.settings($0)) }
        ) { mac in
            let sample = live?.first { $0.id == mac.id }
            guard relayAnswers || (sample != nil && inventoryFailure == nil) else {
                return RunnerActivity(sample: nil, report: nil, connection: activity.connection)
            }
            return managed.runnerActivity(of: mac.id, sample: sample ?? managed.runnerStatus(of: mac))
        }
    }

    var selectedPane: AnyHashable? { manager.map { AnyHashable(DashboardPane(host: $0.id, pane: shownPane)) } }

    func containsPane(_ pane: AnyHashable) -> Bool {
        guard let key = pane.base as? DashboardPane, key.host == manager?.id else { return false }
        if case .settings(.managedMac(let id)) = key.pane {
            return pairing.macsManaged(by: key.host).listedMacs.contains { $0.id == id }
        }
        return true
    }

    func select(_ row: AnyHashable) {
        if let selection = row.base as? DashboardPane { pane = selection.pane }
    }

    var title: String {
        guard let host = pairing.dashboardHost else { return "Dashboard" }
        return switch shownPane {
        case .runs: "Runs"
        case .settings(.environments): "Environments"
        case .settings(.runners): "All Runners"
        case .settings(.overview): "Settings"
        case .settings(.repositories(let scope)): scope.title
        case .settings(.mac): host.name
        case .settings(.managedMac(let id)): pairing.macsManaged(by: host.id).listedMacs.first { $0.id == id }?.name ?? "Mac"
        }
    }
}

@MainActor
final class DashboardSplitViewController: PaneSplitViewController, NavigationStackControllerDelegate, NSSearchFieldDelegate {
    private let model: DashboardWindowModel
    private var pairing: PairedMacs { model.pairing }
    private let canPairHost: @MainActor () -> Bool

    init(model: DashboardWindowModel, canPairHost: @escaping @MainActor () -> Bool = { true }) {
        self.model = model
        self.canPairHost = canPairHost
        super.init(model: model, autosaveName: "XcodeHomeRunnerDashboard")
        model.addRunner = { [weak self] in self?.addRunner() }
    }

    required init?(coder: NSCoder) { nil }

    private weak var runStack: NavigationStackController?
    private var navigation: NavigationStackController?
    private var runObservation: WindowObservation?
    private weak var displayedJob: DashboardJob? {
        didSet {
            guard oldValue !== displayedJob else { return }
            oldValue?.isDetailVisible = false
            displayedJob?.isDetailVisible = true
        }
    }
    private var runs: RunBrowser? { navigation == nil ? nil : model.browser }
    // A run is acknowledged only after the transition completes.
    private weak var transitioning: NavigationStackController?
    private var resetOnArrival = false
    private var animate: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    override func didSelect(_ controller: NSViewController) {
        if let runSheet { dismiss(runSheet) }
        displayedJob = nil
        navigation = controller as? NavigationStackController
        observeRunPage()
    }

    override func makePaneViewController() -> NSViewController {
        guard let host = model.manager, let panes = model.panes else {
            return NoMacsViewController(pairing: pairing, canPairHost: canPairHost) { [weak self] in self?.showMacOnDashboard(nil) }
        }
        switch model.shownPane {
        case .settings(.runners): return hosting(RunnersView(model: model, host: host))
        case .settings(.environments): return EnvironmentsController(model: panes.environments)
        case .runs:
            let root = runsPage(host: host, browser: model.browser, selection: nil)
            let stack = NavigationStackController(rootViewController: root)
            stack.delegate = self
            runStack = stack
            resetOnArrival = false
            return stack
        case .settings(.overview): return OverviewViewController(model: panes.overview)
        case .settings(.repositories(let scope)): return OverviewViewController(model: panes.repositories(scope))
        case .settings(.mac): return MacViewController(model: panes.mac)
        case .settings(.managedMac(let id)): return MacViewController(model: panes.runner(id))
        }
    }

    private func hosting(_ view: some View) -> NSViewController {
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = []
        return controller
    }

    private func runsPage(host: PairedMac, browser: RunBrowser, selection: HostRun.ID?) -> NSViewController {
        hosting(RunsView(model: model, host: host, browser: browser, selection: selection) { [weak self] run in
            self?.showRun(run)
        } showAction: { [weak self] selection in
            guard let self else { return }
            let detail = hosting(ActionsView(model: model, host: host, page: browser.actionPage(for: selection)))
            navigation?.pushViewController(detail, animated: animate)
        } present: { [weak self] plan in
            self?.presentRun(plan)
        })
    }

    private var runSheet: NSHostingController<NewRunView>? {
        presentedViewControllers?.first { $0 is NSHostingController<NewRunView> } as? NSHostingController<NewRunView>
    }

    // Both pages are on screen during a swipe, so the window owns the one draft for either page.
    private func presentRun(_ plan: RunPlan) {
        guard let host = pairing.dashboardHost, let runs, runSheet == nil else { return }
        // Dismissal can deliver didEndSheet synchronously, so select the new run first.
        let archive = ArchiveModel(host: host, pairing: pairing)
        let sheet = NSHostingController(rootView: NewRunView(host: host, plan: plan, pairing: pairing, archive: archive, archived: { [weak self] id in
            guard let self, let sheet = runSheet, pairing.dashboardHost?.id == host.id else { return }
            showSubmission(.distribution(id), in: runs)
            dismiss(sheet)
        }) { [weak self] plan in
            guard let self, let sheet = runSheet else { return }
            defer { dismiss(sheet) }
            guard let plan, !pairing.isShuttingDown, pairing.dashboardHost?.id == host.id else { return }
            let job = pairing.dashboardJobs.submit(plan, to: host)
            showSubmission(.mac(job.id), in: runs)
        })
        presentAsSheet(sheet)
    }

    private func showSubmission(_ id: RunBrowser.ID, in runs: RunBrowser) {
        runs.showSubmission(id)
        showRuns()
        model.refresh()
    }

    func openRun(_ id: HostRun.ID?) {
        guard let host = pairing.dashboardHost else { return }
        if let id, id.dashboard != host.id { return }
        model.browser.showSubmission(id.map(RunBrowser.ID.mac))
        showRuns()
    }

    func showRun(_ run: HostRun) {
        guard let host = pairing.dashboardHost, let runs else { return }
        let detail = runsPage(host: host, browser: runs, selection: run.id)
        detail.title = run.title
        navigation?.pushViewController(detail, animated: animate)
    }

    private func resetHistory() {
        guard let navigation = runStack, let root = navigation.viewControllers.first, navigation.canGoBack || navigation.canGoForward else { return }
        if transitioning === navigation {
            resetOnArrival = true
        } else {
            navigation.setViewControllers([root], animated: false)
        }
    }

    func navigationStackController(_ controller: NavigationStackController, willShow viewController: NSViewController,
                                   operation: NavigationStackOperation, animated: Bool) {
        guard controller === runStack else { return }
        transitioning = controller
        back.isEnabled = false
        forward.isEnabled = false
        displayedJob = nil
    }

    func navigationStackController(_ controller: NavigationStackController, didShow viewController: NSViewController,
                                   operation: NavigationStackOperation, animated: Bool) {
        if transitioning === controller { transitioning = nil }
        guard controller === runStack,
              let root = controller.viewControllers.first as? NSHostingController<RunsView>,
              root.rootView.browser === model.browser else { return }
        model.browser.openedAction = (viewController as? NSHostingController<ActionsView>)?.rootView.page
        model.browser.openedRun = (viewController as? NSHostingController<RunsView>)?.rootView.selection
        if resetOnArrival {
            resetOnArrival = false
            resetHistory()
        }
        if controller === navigation, runObservation != nil { observeRunPage() }
    }

    private func observeRunPage() {
        runObservation = WindowObservation { [weak self] in
            self?.updateToolbar()
            self?.updateDisplayedJob()
        }
    }

    override var detailTitle: String? {
        guard let navigation else { return nil }
        // The stack changes its top page before it accepts Back or Forward again.
        if transitioning === navigation { return title }
        if let page = (navigation.topViewController as? NSHostingController<ActionsView>)?.rootView.page {
            return page.selection.title
        }
        return navigation.topViewController?.title
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        updateToolbar()
    }

    private static let visibilityNotifications = [
        NSWindow.didChangeOcclusionStateNotification, NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
    ]

    override func viewDidAppear() {
        super.viewDidAppear()
        for name in Self.visibilityNotifications {
            NotificationCenter.default.addObserver(self, selector: #selector(updateDisplayedJob(_:)), name: name, object: view.window)
        }
        observeRunPage()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        runObservation = nil
        for name in Self.visibilityNotifications {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
        }
        displayedJob = nil
    }

    @objc private func updateDisplayedJob(_ notification: Notification? = nil) {
        let page = navigation?.topViewController as? NSHostingController<RunsView>
        let selected = page?.rootView.selectedRunID
        guard notification?.name != NSWindow.willBeginSheetNotification,
              let window = viewIfLoaded?.window, window.attachedSheet == nil,
              window.isVisible, !window.isMiniaturized, window.occlusionState.contains(.visible),
              transitioning == nil, model.shownPane == .runs, page?.rootView.browser === model.browser,
              let id = selected else {
            displayedJob = nil
            return
        }
        displayedJob = pairing.dashboardJobs.jobs.first { $0.id == id }
        // A delivered notification can outlive the local job across launches.
        if displayedJob == nil, id.dashboard == pairing.dashboardHost?.id {
            pairing.dashboardJobs.notifications?.remove(for: id)
        }
    }

    private func button(_ id: String, _ label: String, _ symbol: String, _ action: Selector, navigation: Bool = false) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: .init(id))
        item.isNavigational = navigation
        item.isBordered = true
        item.label = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        item.autovalidates = false
        return item
    }

    private lazy var back = button("back", "Back", "chevron.backward", #selector(goBack), navigation: true)
    private lazy var forward = button("forward", "Forward", "chevron.forward", #selector(goForward), navigation: true)
    private lazy var refresh = button("refresh", "Refresh", "arrow.clockwise", #selector(refreshPage))
    private lazy var newRun = button("newRun", "New Run…", "plus", #selector(startRun))
    private lazy var search: NSSearchToolbarItem = {
        let item = NSSearchToolbarItem(itemIdentifier: .init("search"))
        item.label = "Search Runs"
        item.searchField.placeholderString = "Search Runs"
        item.searchField.delegate = self
        return item
    }()
    private lazy var filter: NSMenuToolbarItem = {
        let item = NSMenuToolbarItem(itemIdentifier: .init("filter"))
        item.label = "Filter by Status"
        item.isBordered = true
        item.showsIndicator = false
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: "Status"))
        for filter in RunBrowser.Filter.allCases {
            let option = menu.addItem(withTitle: filter.rawValue, action: #selector(filterRuns), keyEquivalent: "")
            option.target = self
            option.representedObject = filter
        }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Source"))
        for source in RunBrowser.Source.allCases {
            let option = menu.addItem(withTitle: source.rawValue, action: #selector(filterRuns), keyEquivalent: "")
            option.target = self
            option.representedObject = source
        }
        item.menu = menu
        return item
    }()

    override var navigationItems: [NSToolbarItem] { [back, forward] }
    override var actionItems: [NSToolbarItem] { [newRun, refresh, filter, search] }

    private func updateToolbar() {
        if let navigation, transitioning === navigation { return }
        title = detailTitle ?? model.title
        let host = pairing.dashboardHost
        let workflow = navigation?.topViewController as? NSHostingController<ActionsView>
        let subtitle = workflow?.rootView.currentSource?.repository.fullName ?? host?.name
        viewIfLoaded?.window?.subtitle = navigation != nil || model.shownPane == .settings(.runners) ? subtitle ?? "" : ""
        back.isHidden = navigation == nil
        forward.isHidden = navigation == nil
        back.isEnabled = navigation?.canGoBack == true
        forward.isEnabled = navigation?.canGoForward == true
        refresh.isHidden = host == nil || (navigation == nil && model.shownPane != .settings(.runners))
        newRun.isHidden = runs == nil
        filter.isHidden = runs == nil || back.isEnabled
        search.isHidden = filter.isHidden
        let query = runs?.search ?? ""
        if search.searchField.stringValue != query { search.searchField.stringValue = query }
        let selected = runs?.filter ?? .all
        let source = runs?.source ?? .all
        filter.toolTip = "Filter Runs · \(selected.rawValue) · \(source.rawValue)"
        filter.image = NSImage(systemSymbolName: "line.3.horizontal.decrease", accessibilityDescription: filter.toolTip)
        filter.isBordered = true
        filter.style = selected != .all || source != .all ? .prominent : .plain
        for item in filter.menu.items {
            let checked = (item.representedObject as? RunBrowser.Filter) == selected ||
                (item.representedObject as? RunBrowser.Source) == source
            item.state = checked ? .on : .off
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        runs?.search = search.searchField.stringValue
    }

    @objc private func filterRuns(_ sender: NSMenuItem) {
        if let status = sender.representedObject as? RunBrowser.Filter { runs?.filter = status }
        if let source = sender.representedObject as? RunBrowser.Source { runs?.source = source }
        updateToolbar()
    }

    @objc func goBack(_ sender: Any?) { navigation?.goBack(animated: animate) }
    @objc func goForward(_ sender: Any?) { navigation?.goForward(animated: animate) }
    @objc private func refreshPage(_ sender: Any?) {
        model.refresh()
    }
    @objc private func startRun(_ sender: Any?) { presentRun(RunPlan()) }
    @objc private func findRuns(_ sender: Any?) { search.beginSearchInteraction() }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(goBack): back.isEnabled
        case #selector(goForward): forward.isEnabled
        case #selector(refreshPage): !refresh.isHidden && refresh.isEnabled
        case #selector(startRun): !newRun.isHidden && runSheet == nil
        case #selector(findRuns): !search.isHidden
        default: super.validateMenuItem(item)
        }
    }

    static func newRunCommand() -> NSMenuItem { .init(title: "New Run…", action: #selector(startRun), keyEquivalent: "n") }
    static func refreshCommand() -> NSMenuItem { .init(title: "Refresh", action: #selector(refreshPage), keyEquivalent: "r") }
    static func findCommand() -> NSMenuItem { .init(title: "Find…", action: #selector(findRuns), keyEquivalent: "f") }
    static func backCommand() -> NSMenuItem { .init(title: "Back", action: #selector(goBack), keyEquivalent: "[") }
    static func forwardCommand() -> NSMenuItem { .init(title: "Forward", action: #selector(goForward), keyEquivalent: "]") }

    override var windowCommands: [NSMenuItem] {
        super.windowCommands + [Self.newRunCommand(), Self.refreshCommand(), Self.findCommand(), Self.backCommand(), Self.forwardCommand()]
    }

    func showRuns() {
        model.pane = .runs
        resetHistory()
        if runs != nil { updateToolbar() }
    }

    @objc func showMacOnDashboard(_ sender: Any?) {
        guard canPairHost(), !isAddingMac, pairing.macs.isEmpty else { return }
        presentAddMacSheet(for: pairing) { [model] _ in model.pane = .runs }
    }

    func addRunner() {
        guard !isAddingMac, let host = pairing.dashboardHost else { return }
        presentAddMacSheet(for: pairing.macsManaged(by: host.id)) { [model] mac in model.pane = .settings(.managedMac(mac.id)) }
    }
}

/// The dashboard's pane while it shows no host.
@MainActor
final class NoMacsViewController: NSHostingController<NoMacsView> {
    /// - Parameter addMac: Pairs the dashboard with a Mac that runs a host.
    init(pairing: PairedMacs, canPairHost: @escaping @MainActor () -> Bool, addMac: @escaping @MainActor () -> Void) {
        super.init(rootView: NoMacsView(pairing: pairing, canPairHost: canPairHost, addMac: addMac, removal: PairingRemoval()))
        sizingOptions = []
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor @Observable
final class PairingRemoval {
    private let read = RefreshTask()
    private(set) var checking = false
    var confirmation: (mac: PairedMac, message: String)?

    func check(_ mac: PairedMac, in pairing: PairedMacs) {
        checking = true
        read.start { [weak self] in
            let impact = await pairing.removalImpact(of: mac.listed)
            guard !Task.isCancelled, let self else { return }
            checking = false
            guard pairing.macs.contains(mac) else { return }
            let pairingAgain = "To connect to this host again, you will need to pair the Macs again."
            confirmation = (mac, [impact, pairingAgain].compactMap { $0 }.joined(separator: " "))
        }
    }
}

@MainActor
struct NoMacsView: View {
    let pairing: PairedMacs
    let canPairHost: @MainActor () -> Bool
    let addMac: @MainActor () -> Void

    let removal: PairingRemoval

    var body: some View {
        ContentUnavailableView {
            Label(pairing.hasLegacyHosts ? "Choose Your Host" : "No Paired Host", systemImage: "desktopcomputer")
        } description: {
            if let recovery = pairing.legacyHostMessage { Text(recovery) }
            else if canPairHost() {
                Text("On the host Mac, open XcodeHomeRunner → Settings → Dashboards and choose Allow Dashboard…")
                Text("Within five minutes, choose Pair Host here. Check the code on both Macs, then select Runs and click + in the toolbar.")
            }
            else { Text("Open Settings to manage the runners on this host.") }
            if let message = pairing.paneMessage { ErrorText(message) }
        } actions: {
            if pairing.hasLegacyHosts {
                Menu(!removal.checking ? "Disconnect Host…" : "Checking runs…") {
                    ForEach(pairing.macs) { mac in
                        Button("\(mac.name) (\(mac.id.uuidString))") { removal.check(mac, in: pairing) }
                    }
                }
                .disabled(removal.checking || pairing.isDisconnectingLegacyHost)
                .confirmationDialog("Disconnect \(removal.confirmation?.mac.name ?? "Host")?", isPresented: Binding(
                    get: { removal.confirmation != nil }, set: { if !$0 { removal.confirmation = nil } }
                ), presenting: removal.confirmation) { confirmation in
                    Button("Disconnect", role: .destructive) { Task { await pairing.remove(confirmation.mac.id) } }
                } message: { confirmation in
                    Text(confirmation.message)
                }
            } else if canPairHost(), pairing.macs.isEmpty {
                Button("Pair Host…", action: addMac).buttonStyle(.borderedProminent)
            }
        }
    }
}

#if DEBUG
#Preview("Dashboard") { HostPreview.dashboard(hasHost: true) }
#Preview("Dashboard Mac") {
    HostPreview.dashboard(hasHost: true, pane: .mac)
}
#Preview("Dashboard Managed Mac") {
    HostPreview.dashboard(hasHost: true, pane: .managedMac(HostPreview.hostManagedMac.id))
}
#Preview("Dashboard Host Not Found") {
    HostPreview.dashboard(hasHost: true, notFound: true)
}
#Preview("Dashboard Without Macs") {
    HostPreview.dashboard(hasHost: false)
}
#endif
