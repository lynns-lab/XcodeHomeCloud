import AppKit
import NavigationStackController
import Observation
import ObservationBridge
import SecretsManagerKit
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

    @MainActor init(jobs: [DashboardJob], submitters: Set<UUID>) {
        var active: [Item] = []
        var unopened: [Item] = []
        for job in jobs where submitters.contains(job.id.dashboard) && job.plan.action != .archive {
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
    var runMenu: RunMenu { RunMenu(jobs: dashboardJobs.jobs, submitters: submitters) }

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

@MainActor @Observable
final class DashboardLogin {
    private(set) var enabled = false
    let setup: ThisMacSetup?
    private let isEnabled: @MainActor () -> Bool

    init(setup: ThisMacSetup? = .forDashboard(),
         isEnabled: @escaping @MainActor () -> Bool = { SMAppService.mainApp.status == .enabled }) {
        self.setup = setup
        self.isEnabled = isEnabled
        setup?.didInstall = { [weak self] in self?.refreshLoginItem() }
    }

    // macOS uses notRegistered both on first launch and after the person removes the login item.
    private static let didSetUpLoginItem = "didSetUpDashboardLoginItem"

    /// Once the service is installed, its LaunchAgent starts XcodeHomeRunner. An old dashboard login item can still open this copy.
    static func retireLoginItemForHost() {
        guard UserDefaults.standard.bool(forKey: didSetUpLoginItem) else { return }
        let service = SMAppService.mainApp
        let status = service.status
        guard status == .enabled || status == .requiresApproval else { return }
        do { try service.unregister() } catch {
            NSLog("Could not remove the dashboard login item: %@", error.localizedDescription)
        }
    }

    func setUpLoginItem() {
        guard !UserDefaults.standard.bool(forKey: Self.didSetUpLoginItem) else { return }
        do {
            try registerLoginItemIfNeeded()
            UserDefaults.standard.set(true, forKey: Self.didSetUpLoginItem)
        } catch {
            NSLog("Could not register the dashboard to open at login: %@", error.localizedDescription)
        }
    }

    func refreshLoginItem() {
        enabled = isEnabled()
    }

    private func registerLoginItemIfNeeded() throws {
        switch SMAppService.mainApp.status {
        case .enabled, .requiresApproval: break
        default: try SMAppService.mainApp.register()
        }
    }

    func changeOpenAtLogin(_ open: Bool) {
        let service = SMAppService.mainApp
        do {
            if open {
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
}

@MainActor
struct DashboardLoginToggle: View {
    let login: DashboardLogin

    var body: some View {
        Toggle("Open dashboard at login", isOn: Binding(get: { login.enabled }, set: login.changeOpenAtLogin))
    }
}

/// Without a local service, the dashboard shows the paired manager in the menu bar and window.
///
/// It creates no runner folders or execution pool, registers no runners, and keeps only its pairing in the Keychain.
/// It stays in the menu bar after its window closes, and is in the Dock only while the window is open.
@MainActor
final class Dashboard: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private let pairing: PairedMacs
    private var windowController: NSWindowController?
    private lazy var login = DashboardLogin()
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
        login.setUpLoginItem()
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
            let model = DashboardWindowModel(pairing: pairing, login: login)
            windowController = makePaneWindowController(content: DashboardSplitViewController(model: model), autosaveName: model.autosaveName)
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
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        login.refreshLoginItem()
    }

    @objc private func showSettings(_ sender: Any?) {
        showWindow { $0.selectSettings(sender) }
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
            statusMenu.addItem(withTitle: "Open XcodeHomeRunner…", action: #selector(showHost(_:)), keyEquivalent: "").target = self
        }
        pairing.runMenu.addItems(to: statusMenu, target: self, action: #selector(showMenuRun(_:)))
        statusMenu.addItem(.separator())
        pairing.dashboardJobs.notifications?.addMenu(to: statusMenu)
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
    /// service runs as a menu bar accessory without a main menu.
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
        let addMac = item("Pairing", nil)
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

    /// Rebuild the Pairing menu for the current pairing when it opens.
    private func makeAddMacMenu() -> NSMenu {
        let menu = NSMenu(title: "Pairing")
        menu.delegate = self
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu !== statusMenu else { return updateStatusMenu() }
        menu.removeAllItems()
        if pairing.dashboardHost != nil {
            menu.addItem(withTitle: "Add Runner…", action: #selector(addManagedMac(_:)), keyEquivalent: "").target = self
        } else {
            menu.addItem(withTitle: "Pair Manager…", action: #selector(showMacOnDashboard(_:)), keyEquivalent: "").target = self
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(showMacOnDashboard(_:)): return content?.isAddingMac != true && pairing.macs.isEmpty
        case #selector(addManagedMac(_:)):
            guard content?.isAddingMac != true, let host = pairing.dashboardHost else { return false }
            return ManagerSource.remote(pairing, host).runnerPairing != nil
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

/// A closed window can switch away from a manager and back to it before AppKit observes either change.
struct DashboardPane: Hashable {
    let panesID: UUID
    let usesService: Bool
    let pane: DashboardPage
}

@MainActor @Observable
final class DashboardWindowModel {
    let pairing: PairedMacs
    var pane: DashboardPage
    private(set) var browser = RunBrowser()
    private(set) var panes: WindowPanes?
    var manager: ManagerSource? { panes?.manager }
    private(set) var runnerSamples: [RunnerMacStatus]?
    private var inventorySession: UUID?
    private(set) var inventoryFailure: String?
    @ObservationIgnored var addRunner: @MainActor () -> Void = {}
    @ObservationIgnored private var selectionObservation: WindowObservation?
    @ObservationIgnored private var windowObservation: WindowObservation?
    @ObservationIgnored private var location: ManagerSource.Location?
    private let capacity = RefreshTask()
    private let managerSettings = RefreshTask()
    @ObservationIgnored private var sharedTable: OverviewModel.EnvironmentSelection?
    private let history = RefreshTask()

    let login: DashboardLogin?
    let service: HostSettingsModel?
    private let localPane: MacPaneModel?
    private let localSlots = RefreshTask()
    let autosaveName = "XcodeHomeRunnerDashboard"
    @ObservationIgnored var pairHost: @MainActor () -> Void = {}

    private enum Destination {
        case automatic
        case local
        case paired(UUID)
    }

    private var destination = Destination.automatic
    private var managementID: UUID?

    init(pairing: PairedMacs, service: HostSettingsModel? = nil, login: DashboardLogin? = nil, pane: HostPane? = nil) {
        self.pairing = pairing
        self.service = service
        self.login = login
        localPane = service.map(MacPaneModel.init(settings:))
        self.pane = pane.map(DashboardPage.settings) ?? .runs
        service?.management.attachDashboard(pairing)
        selectionObservation = WindowObservation { [weak self] in
            guard let self else { return }
            updateManager()
            panes?.updateRepositoryAccount()
            // A later registration report can bring Other back without the user selecting it.
            if let repositoryFallback { self.pane = repositoryFallback }
        }
    }

    var noticePairing: PairedMacs {
        if pairing.removalNotice != nil { return pairing }
        return manager?.localSettings?.managedMacs ?? pairing
    }

    private var groupHost: PairedMac? {
        guard let service else { return pairing.dashboardHost }
        // Keep the old submitter ID and its local results when it belongs to this manager.
        if let paired = pairing.dashboardHost, !paired.pairing.needsPairing,
           pairing.macsManaged(by: paired.id).localRunner(service.management) != nil {
            return paired
        }
        return pairing.grantedHost
    }

    func showGroup() {
        destination = .automatic
        updateManager()
        pane = .runs
    }

    var showingPairedHost: Bool { manager?.remoteHost != nil }

    func showPairedHost() {
        guard let host = pairing.dashboardHost else { return }
        destination = .paired(host.id)
        updateManager()
        pane = .runs
    }

    func showThisMac() {
        guard service != nil else { return }
        destination = .local
        updateManager()
        pane = .settings(.mac)
    }

    func showSubmitter(_ id: UUID) -> Bool {
        if service?.management.hostID == id {
            destination = .local
        } else if pairing.dashboardDestination(id) != nil {
            destination = .paired(id)
        } else {
            return false
        }
        updateManager()
        return true
    }

    private func updateManager() {
        if managementID != service?.management.manager?.id {
            managementID = service?.management.manager?.id
            destination = .automatic
        }
        let host: PairedMac?
        switch destination {
        case .automatic: host = groupHost
        case .local: host = nil
        case .paired(let id):
            guard let paired = pairing.dashboardDestination(id) else {
                destination = .automatic
                updateManager()
                return
            }
            host = paired
        }
        let source = host.map { ManagerSource.remote(pairing, $0) } ?? service.map(ManagerSource.local)
        let localRunner = host.flatMap { host in
            service.flatMap { pairing.macsManaged(by: host.id).localRunner($0.management) }
        }
        // A notification can select the remote run before the first runner list arrives.
        // Learning which runner is local must not replace the browser or its selection.
        if manager?.remoteHost == source?.remoteHost, (manager == nil) == (source == nil) {
            guard let panes, panes.localRunner != localRunner else { return }
            panes.localRunner = localRunner
            localSlots.stop()
            if windowObservation != nil { startLocalSlots() }
            return
        }
        let wasLocal = showingThisMac
        stopReads()
        localSlots.stop()
        runnerSamples = nil
        inventorySession = nil
        inventoryFailure = nil
        browser = RunBrowser()
        panes = source.map { source in
            WindowPanes(manager: source, localPane: localPane, localRunner: localRunner,
                        select: { [weak self] in self?.pane = $0 })
        }
        if wasLocal, let localRunner { pane = .settings(.managedMac(localRunner)) }
        if wasLocal, host == nil { pane = .settings(.mac) }
        if windowObservation != nil { startLocalSlots() }
    }

    private var showingThisMac: Bool {
        switch pane {
        case .settings(.mac): service != nil && !showingPairedHost
        case .settings(.managedMac(let id)): panes?.localRunner == id
        default: false
        }
    }

    private func startLocalSlots() {
        if let service, panes?.localRunner != nil {
            localSlots.poll { _ = await service.readRunnerSlots() }
        }
    }

    isolated deinit { stop() }

    func start() {
        guard windowObservation == nil else { return }
        login?.refreshLoginItem()
        if pairing.dashboardUpdates == nil {
            managerSettings.poll { [weak self, pairing] in
                if let host = self?.manager?.remoteHost ?? pairing.dashboardHost { await pairing.refresh(host.id) }
            }
        }
        startLocalSlots()
        windowObservation = WindowObservation { [weak self] in self?.updateReads() }
    }

    func stop() {
        windowObservation = nil
        localSlots.stop()
        managerSettings.stop()
        stopReads()
    }

    private func stopReads() {
        location = nil
        sharedTable = nil
        runnerSamples?.removeAll()
        panes?.stop()
        browser.stop()
        capacity.stop()
        history.stop()
    }

    private var settingsPane: HostPane? {
        if case .settings(let pane) = shownPane { return pane }
        return nil
    }

    var connectionFailure: String? { manager?.connectionFailure }

    var lastUpdate: Date? {
        if let connection = manager?.connection { return connection.settingsReadAt }
        if case .settings(.managedMac(let id)) = shownPane, let date = panes?.runner(id).connection?.settingsReadAt {
            return date
        }
        if browser.failure != nil { return browser.lastUpdated }
        return nil
    }

    var issues: [String] {
        guard let manager, let panes else { return [] }
        var messages: [String?] = [connectionFailure, inventoryFailure, browser.failure, manager.managedMacs.paneMessage]
        switch shownPane {
        case .runs:
            messages.append(browser.report?.warning)
        case .settings(.general):
            messages += manager.localSettings?.managedMacs.settingsSyncErrors() ?? []
        case .settings(.mac):
            messages.append(panes.mac.activityError)
        case .settings(.managedMac(let id)):
            let runner = panes.runner(id)
            messages += [runner.connection?.explanation, runner.activityError]
        default: break
        }
        messages.append(manager.waitingForGroup)
        var seen = Set<String>()
        return messages.compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    private var hasManagerEndpoint: Bool { manager?.location != nil }

    var waitingForManager: Bool {
        guard let manager, !hasManagerEndpoint else { return false }
        return connectionFailure == nil || (browser.report == nil && manager.awaitingFirstGroupReport)
    }

    func jobReadFailure(for page: RunBrowser.ActionPage) -> String? {
        browser.jobReadFailure(for: page, excluding: connectionFailure)
    }

    var workflowSettings: GitHubReport? {
        guard let manager, hasManagerEndpoint else { return nil }
        // The GitHub reply precedes the managed runners request, which can fail independently.
        return manager.github
    }

    var loadingInventory: Bool { capacity.isRunning && inventoryFailure == nil && runnerSamples == nil }

    func loadingRuns(in sources: [ActionsView.Source]) -> Bool {
        guard shownPane == .runs, hasManagerEndpoint else { return false }
        if browser.source != .github, history.isRunning, browser.report == nil, browser.failure == nil { return true }
        return browser.source != .mac && browser.loadingActions(in: sources)
    }

    private func updateReads() {
        guard let manager, let panes else { return }
        guard manager.isCurrent else { return }
        defer {
            if shownPane == .runs { browser.start(manager: manager, jobs: pairing.dashboardJobs) }
            else { browser.stop() }
        }
        guard let address = manager.location else {
            if location != nil { stopReads() }
            if let message = connectionFailure {
                // Keep independent failures until the corresponding read succeeds.
                if inventoryFailure == nil { inventoryFailure = message }
                if browser.failure == nil { browser.failure = message }
            }
            return
        }
        if address != location {
            stopReads()
            location = address
            capacity.poll { [weak self] in
                do {
                    try await manager.readCapacity(showSamples: { self?.runnerSamples = $0 },
                                                   showReport: { self?.showRunners($0, on: $1) })
                } catch {
                    if !Task.isCancelled { self?.inventoryFailure = error.localizedDescription }
                }
            }
            panes.startRotation()
            history.poll(every: .seconds(4)) { [browser, pairing] in
                await browser.readHistory(from: manager, jobs: pairing.dashboardJobs)
            }
        }
        panes.select(settingsPane)
        if settingsPane == .environments, case .shared = panes.environments.selectedEnvironment {
            if sharedTable != panes.environments.selectedEnvironment {
                sharedTable = panes.environments.selectedEnvironment
                refreshSettings()
            }
        } else {
            sharedTable = nil
        }
    }

    func becameActive() {
        switch settingsPane {
        case .repositories, .environments: refreshSettings()
        default: break
        }
    }

    private func refreshSettings() {
        (pairing.dashboardUpdates ?? managerSettings).refresh()
        if hasManagerEndpoint { panes?.refresh(settingsPane) }
    }

    func refresh() {
        refreshSettings()
        localSlots.refresh()
        if hasManagerEndpoint {
            capacity.refresh()
            panes?.refreshRunners()
            history.refresh()
        }
        browser.refresh()
    }

    func showRunners(_ report: ManagedMacsReport, on host: UUID) {
        guard manager?.pairingID == host else { return }
        inventoryFailure = nil
        pairing.macsManaged(by: host).show(report)
        inventorySession = report.session
        runnerSamples = report.runnerMacs.filter { !$0.isDedicatedVM }
    }

    func inventory(for host: UUID?) -> [RunnerMacStatus]? {
        guard let manager, manager.pairingID == host else { return nil }
        var inventory = manager.inventory(samples: runnerSamples, session: inventorySession, failed: inventoryFailure != nil)
        if let service, let id = panes?.localRunner {
            let local = RunnerMacStatus(id: id, name: service.management.name, slots: service.runnerSlots, publicVM: service.publicVM)
            if let index = inventory?.firstIndex(where: { $0.id == id }) {
                inventory?[index] = local
            } else if let host, pairing.grantedHost?.hostID == manager.remoteHost?.hostID {
                if inventory == nil {
                    let status = pairing.status(of: host)
                    inventory = [RunnerMacStatus(name: manager.name, slots: .init(state: "unavailable", reason: status.title))]
                }
                inventory?.append(local)
            }
        }
        return inventory
    }

    func runnerActivity(_ id: UUID, sample: RunnerMacStatus?, managed: any MacList) -> RunnerActivity {
        if id == panes?.localRunner, let service {
            return RunnerActivity(sample: sample, report: HostSettingsReport(service))
        }
        let runner = managed.listedMacs.first { $0.id == id }
        return managed.runnerActivity(of: id, sample: sample ?? runner.map { managed.runnerStatus(of: $0) })
    }

    private var repositoryFallback: DashboardPage? {
        guard pane == .settings(.repositories(.other)), panes?.contains(pane) == false else { return nil }
        return .settings(.repositories(.privateRunners))
    }

    var shownPane: DashboardPage {
        if case .settings(.managedMac) = pane, panes?.contains(pane) == false { return .settings(.general) }
        return repositoryFallback ?? pane
    }

    var sidebarGroups: [SidebarGroup] {
        guard let panes else { return [] }
        let manager = panes.manager
        let managed = manager.managedMacs
        let live = inventory(for: manager.pairingID)
        var activity = manager.activity(sample: live?.first)
        if activity.connection == .checking, let connectionFailure {
            activity.connection = .unreachable(connectionFailure)
        }
        func pane(_ page: DashboardPage) -> DashboardPane { key(for: page, in: panes) }
        func row(_ item: HostPane, title: String? = nil) -> SidebarRow {
            SidebarRow(pane: pane(.settings(item)), title: title ?? item.title(in: manager), icon: item.icon)
        }
        let runs = SidebarRow(pane: pane(.runs), title: "Runs", icon: .symbol("play.rectangle"))
        let settings = SidebarGroup(title: "Settings", rows: [row(.general), row(.environments)])
        var repositoryRows = [
            row(.repositories(.privateRunners), title: "Private"),
            row(.repositories(.publicRunners), title: "Public"),
        ]
        if panes.contains(.settings(.repositories(.other))) {
            repositoryRows.append(row(.repositories(.other), title: "Other"))
        }
        let repositories = SidebarGroup(title: "Repositories", rows: repositoryRows)
        let runners = SidebarGroup.runners(
            name: manager.name, activity: activity, managed: managed, pane: { pane(.settings($0)) }
        ) { mac in
            let sample = live?.first { $0.id == mac.id }
            return runnerActivity(mac.id, sample: sample, managed: managed)
        }
        return [SidebarGroup(title: nil, rows: [runs]), settings, repositories, runners]
    }

    private func key(for page: DashboardPage, in panes: WindowPanes) -> DashboardPane {
        let usesService = if case .settings(.managedMac(let id)) = page { panes.localRunner == id } else { false }
        return DashboardPane(panesID: panes.id, usesService: usesService, pane: page)
    }

    var selectedPane: DashboardPane? { panes.map { key(for: shownPane, in: $0) } }

    func containsPane(_ key: DashboardPane) -> Bool {
        guard let panes, key == self.key(for: key.pane, in: panes) else { return false }
        return panes.contains(key.pane)
    }

    func select(_ row: DashboardPane) {
        if containsPane(row) { pane = row.pane }
    }

    var title: String {
        guard let manager else { return "Dashboard" }
        return switch shownPane {
        case .runs: "Runs"
        case .settings(.environments): panes?.environments.environmentTitle ?? "Environments"
        case .settings(let item): item.title(in: manager)
        }
    }
}

@MainActor
final class DashboardSplitViewController: PaneSplitViewController, NavigationStackControllerDelegate, NSSearchFieldDelegate {
    private var pairing: PairedMacs { model.pairing }

    override init(model: DashboardWindowModel) {
        super.init(model: model)
        model.pairHost = { [weak self] in self?.showMacOnDashboard(nil) }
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
        guard let panes = model.panes else {
            return NoMacsViewController(model: model)
        }
        let manager = panes.manager
        switch model.shownPane {
        case .settings(.runners): return hosting(RunnersView(model: model, manager: manager))
        case .settings(.environments): return EnvironmentsController(model: panes.environments)
        case .runs:
            let root = runsPage(manager: manager, browser: model.browser, selection: nil)
            let stack = NavigationStackController(rootViewController: root)
            stack.delegate = self
            runStack = stack
            resetOnArrival = false
            return stack
        case .settings(.general): return OverviewViewController(model: panes.general, window: model)
        case .settings(.repositories(let scope)): return OverviewViewController(model: panes.repositories(scope), window: model)
        case .settings(.mac): return MacViewController(model: panes.mac)
        case .settings(.managedMac(let id)): return MacViewController(model: panes.runner(id))
        }
    }

    private func hosting(_ view: some View) -> NSViewController {
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = []
        return controller
    }

    override func makeListViewController() -> NSViewController? {
        guard let panes = model.panes else { return nil }
        switch model.shownPane {
        case .settings(.environments): return hosting(EnvironmentsList(model: panes.environments))
        case .runs:
            let manager = panes.manager
            let browser = model.browser
            return hosting(RunsList(model: model, manager: manager, browser: browser) { [weak self] id in
                self?.showRun(id)
            } showAction: { [weak self] selection in
                guard let self else { return }
                let detail = hosting(ActionsView(model: model, manager: manager, page: browser.actionPage(for: selection)))
                navigation?.pushViewController(detail, animated: animate)
            })
        default: return nil
        }
    }

    private func runsPage(manager: ManagerSource, browser: RunBrowser, selection: HostRun.ID?) -> NSViewController {
        hosting(RunsView(model: model, manager: manager, browser: browser, selection: selection) { [weak self] plan in
            self?.presentRun(plan)
        })
    }

    private var runSheet: NSHostingController<NewRunView>? {
        presentedViewControllers?.first { $0 is NSHostingController<NewRunView> } as? NSHostingController<NewRunView>
    }

    // Both pages are on screen during a swipe, so the window owns the one draft for either page.
    private func presentRun(_ plan: RunPlan) {
        guard let manager = model.manager, manager.managedBy == nil, let runs, runSheet == nil else { return }
        // Dismissal can deliver didEndSheet synchronously, so select the new run first.
        let archive = ArchiveModel(manager: manager)
        let sheet = NSHostingController(rootView: NewRunView(plan: plan, archive: archive, archived: { [weak self] id in
            guard let self, let sheet = runSheet, model.browser === runs, manager.isCurrent else { return }
            showSubmission(.distribution(id), in: runs)
            dismiss(sheet)
        }) { [weak self] plan in
            guard let self, let sheet = runSheet else { return }
            if let plan, !pairing.isShuttingDown, model.browser === runs, manager.isCurrent {
                let job = try manager.submit(plan, jobs: pairing.dashboardJobs)
                showSubmission(.mac(job.id), in: runs)
            }
            dismiss(sheet)
        })
        presentAsSheet(sheet)
    }

    private func showSubmission(_ id: RunBrowser.ID, in runs: RunBrowser) {
        runs.showSubmission(id)
        showRuns()
        model.refresh()
    }

    func openRun(_ id: HostRun.ID?) {
        if let id, !model.showSubmitter(id.dashboard) { return }
        guard model.manager != nil else { return }
        model.browser.showSubmission(id.map(RunBrowser.ID.mac))
        showRuns()
    }

    func showRun(_ id: HostRun.ID) {
        guard let manager = model.manager, let runs else { return }
        let detail = runsPage(manager: manager, browser: runs, selection: id)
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

    override func viewWillAppear() {
        super.viewWillAppear()
        updateToolbar()
    }

    private static let visibilityNotifications = [
        NSWindow.didChangeOcclusionStateNotification, NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
    ]

    override func viewDidAppear() {
        super.viewDidAppear()
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                                               name: NSApplication.didBecomeActiveNotification, object: NSApp)
        for name in Self.visibilityNotifications {
            NotificationCenter.default.addObserver(self, selector: #selector(updateDisplayedJob(_:)), name: name, object: view.window)
        }
        observeRunPage()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        runObservation = nil
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: NSApp)
        for name in Self.visibilityNotifications {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
        }
        displayedJob = nil
    }

    @objc private func becameActive(_ notification: Notification) { model.becameActive() }

    private var selectedRunID: HostRun.ID? {
        guard transitioning == nil, model.shownPane == .runs,
              let page = navigation?.topViewController as? NSHostingController<RunsView>,
              page.rootView.browser === model.browser else { return nil }
        return page.rootView.selectedRunID
    }

    @objc private func updateDisplayedJob(_ notification: Notification? = nil) {
        guard notification?.name != NSWindow.willBeginSheetNotification,
              let window = viewIfLoaded?.window, window.attachedSheet == nil,
              window.isVisible, !window.isMiniaturized, window.occlusionState.contains(.visible),
              let id = selectedRunID else {
            displayedJob = nil
            return
        }
        displayedJob = pairing.dashboardJobs.jobs.first { $0.id == id }
        // A delivered notification can outlive the local job across launches.
        if displayedJob == nil, id.dashboard == model.manager?.submitterID {
            pairing.dashboardJobs.notifications?.remove(for: id)
        }
    }

    private func button(_ id: String, _ label: String, _ symbol: String, _ action: Selector, priority: NSToolbarItem.VisibilityPriority = .standard) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: .init(id))
        item.visibilityPriority = priority
        item.isBordered = true
        item.label = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        item.autovalidates = false
        return item
    }

    private lazy var back = button("back", "Back", "chevron.backward", #selector(goBack), priority: .high)
    private lazy var forward = button("forward", "Forward", "chevron.forward", #selector(goForward), priority: .high)
    private lazy var addRunnerItem = button("add-mac", "Add Runner…", "plus", #selector(addRunner))
    private lazy var newRun = button("newRun", "New Run…", "plus", #selector(startRun))
    private lazy var openGitHub = button("openRunOnGitHub", "Open run on GitHub", "arrow.up.forward.square", #selector(openRunOnGitHub))
    private lazy var stop = button("stopRun", "Stop", "stop.fill", #selector(stopRun))
    private lazy var rerun = button("runAgain", "Run Again…", "play.fill", #selector(runAgain))
    private lazy var search = searchItem("search", label: "Search Runs")
    private lazy var repositorySearch = searchItem("repository-search", label: "Search Repositories")

    private func searchItem(_ id: String, label: String) -> NSSearchToolbarItem {
        let item = NSSearchToolbarItem(itemIdentifier: .init(id))
        item.label = label
        item.preferredWidthForSearchField = 200
        item.searchField.placeholderString = label
        item.searchField.setAccessibilityIdentifier(id)
        item.searchField.delegate = self
        return item
    }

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

    private var repositoryPane: OverviewModel? {
        guard case .settings(.repositories(let scope)) = model.shownPane else { return nil }
        return model.panes?.repositories(scope)
    }

    private lazy var ownerFilter: NSMenuToolbarItem = {
        let item = NSMenuToolbarItem(itemIdentifier: .init("repository-owner"))
        item.label = "Filter by Owner"
        item.image = NSImage(systemSymbolName: "line.3.horizontal.decrease", accessibilityDescription: item.label)
        item.isBordered = true
        item.showsIndicator = false
        return item
    }()

    private lazy var addRepositories: NSMenuToolbarItem = {
        let item = NSMenuToolbarItem(itemIdentifier: .init("add-repositories"))
        item.label = "Add Repositories"
        item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: item.label)
        item.isBordered = true
        let menu = NSMenu()
        menu.addItem(withTitle: "Add Repositories on GitHub…", action: #selector(addOnGitHub), keyEquivalent: "").target = self
        let organization = menu.addItem(withTitle: "Add Organization…", action: #selector(addOrganization), keyEquivalent: "")
        organization.target = self
        organization.setAccessibilityIdentifier("add-github-organization")
        item.menu = menu
        return item
    }()

    private lazy var paneWarning = button("pane-warning", "Show Issue", "exclamationmark.triangle",
                                         #selector(showPaneIssue), priority: .high)

    private func updateRepositoryTools(_ pane: OverviewModel?) {
        let owners = pane?.owners ?? []
        let owner = pane?.selectedOwner ?? ""
        ownerFilter.isHidden = owners.count < 2
        if !ownerFilter.isHidden {
            ownerFilter.style = owner.isEmpty ? .plain : .prominent
            ownerFilter.toolTip = owner.isEmpty ? "Filter by Owner" : "Owner · " + owner
            let menu = NSMenu()
            for name in [""] + owners {
                let item = menu.addItem(withTitle: name.isEmpty ? "All Owners" : name, action: #selector(filterOwner), keyEquivalent: "")
                item.state = name == owner ? .on : .off
                item.representedObject = name
                item.target = self
            }
            ownerFilter.menu = menu
        }
        addRepositories.isHidden = pane == nil
    }

    @objc private func filterOwner(_ sender: NSMenuItem) {
        if let owner = sender.representedObject as? String { repositoryPane?.owner = owner }
    }

    @objc private func addOnGitHub() { repositoryPane?.manager.addRepositories() }
    @objc private func addOrganization() { repositoryPane?.manager.addRepositories(organization: true) }

    @objc private func showPaneIssue() { (repositoryPane ?? environmentPane)?.showingIssue = true }

    private var environmentPane: OverviewModel? {
        model.shownPane == .settings(.environments) ? model.panes?.environments : nil
    }

    private lazy var storage: NSMenuToolbarItem = {
        let item = NSMenuToolbarItem(itemIdentifier: .init("environment-storage"))
        item.label = "Storage"
        item.isBordered = true
        return item
    }()

    private lazy var entries = NSToolbarItemGroup(
        itemIdentifier: .init("environment-entries"), titles: RepositoryKeyKind.allCases.map(\.title),
        selectionMode: .selectOne, labels: nil, target: self, action: #selector(selectEntries)
    )
    private lazy var addEntry = button("add-environment", "Add…", "plus", #selector(addEnvironmentEntry), priority: .high)
    private lazy var signing = button("signing", "Signing & TestFlight…", "signature", #selector(showSigning), priority: .low)

    private func updateEnvironmentTools(_ pane: OverviewModel?) {
        let environment = pane?.selectedRepositoryEnvironment
        let connected = pane?.connection == nil
        storage.isHidden = environment == nil
        entries.isHidden = environment == nil
        signing.isHidden = environment?.repository.allowsNativeRunner != true
        signing.isEnabled = connected
        addEntry.isHidden = pane?.showsSave != true && environment == nil
        storage.isEnabled = connected
        entries.isEnabled = connected
        if let environment {
            let menu = NSMenu()
            menu.autoenablesItems = false
            if environment.repository.allowsNativeRunner {
                let local = menu.addItem(withTitle: "XcodeHomeRunner", action: #selector(selectKeychain), keyEquivalent: "")
                local.state = environment.actions ? .off : .on
                local.target = self
                menu.addItem(.separator())
            }
            menu.addItem(.sectionHeader(title: "GitHub Actions"))
            let scopes: [String?] = [nil] + environment.environments.map(Optional.some)
            for scope in scopes {
                let item = menu.addItem(withTitle: scope.map { "Environment · " + $0 } ?? "Repository",
                                        action: #selector(selectActions), keyEquivalent: "")
                item.state = environment.actions && environment.environment == scope ? .on : .off
                item.isEnabled = scope == nil || environment.scopeError == nil
                item.representedObject = scope
                item.target = self
            }
            storage.menu = menu
            storage.title = environment.actions ? "GitHub Actions · " + (environment.environment ?? "Repository") : "XcodeHomeRunner"
            storage.toolTip = storage.title
            entries.label = "Secrets and Variables"
            entries.selectedIndex = RepositoryKeyKind.allCases.firstIndex(of: environment.kind) ?? -1
            addEntry.label = "Add " + environment.kind.singular + "…"
            addEntry.isEnabled = connected && environment.entries?.busy == false
        } else {
            addEntry.label = pane?.selectedEnvironment == .shared(.buildSettings) ? "Add Build Setting…" : "Add Environment Variable…"
            addEntry.isEnabled = connected && pane?.isSavingJobOptions == false
        }
        addEntry.toolTip = addEntry.label
    }

    @objc private func selectKeychain() { environmentPane?.selectedRepositoryEnvironment?.github = false }
    @objc private func selectActions(_ item: NSMenuItem) {
        guard let environment = environmentPane?.selectedRepositoryEnvironment else { return }
        environment.github = true
        environment.environment = item.representedObject as? String
    }
    @objc private func selectEntries(_ sender: NSToolbarItemGroup) {
        let kinds = RepositoryKeyKind.allCases
        guard kinds.indices.contains(sender.selectedIndex) else { return }
        environmentPane?.selectedRepositoryEnvironment?.kind = kinds[sender.selectedIndex]
    }
    @objc private func addEnvironmentEntry() { environmentPane?.addEnvironmentEntry() }
    @objc private func showSigning() {
        guard let pane = environmentPane else { return }
        pane.selectedRepositoryEnvironment?.signing = SigningModel(pane)
    }

    override var navigationItems: [NSToolbarItem] { [back, forward] }
    override var listItems: [NSToolbarItem] { runs == nil ? [] : [newRun, filter, search] }
    override var actionItems: [NSToolbarItem] {
        [openGitHub, stop, rerun, repositorySearch, ownerFilter, addRepositories,
         storage, entries, signing, addEntry, paneWarning, addRunnerItem]
    }

    private var macRunActions: (stop: DashboardJob?, runAgain: RunPlan?) {
        guard let id = selectedRunID, let manager = model.manager, id.dashboard == manager.submitterID else {
            return (nil, nil)
        }
        let job = pairing.dashboardJobs.jobs.first { $0.id == id }
        if let job, job.task != nil { return (job.canStop ? job : nil, nil) }
        guard manager.managedBy == nil else { return (nil, nil) }
        return (nil, job?.plan ?? model.browser.results[id]?.local?.plan)
    }

    @objc private func stopRun() {
        macRunActions.stop?.stop()
        updateToolbar()
    }

    @objc private func runAgain() {
        if let plan = macRunActions.runAgain { presentRun(plan) }
    }

    private var runURL: URL? {
        guard let navigation, let browser = runs else { return nil }
        if let workflow = navigation.topViewController as? NSHostingController<ActionsView> {
            return workflow.rootView.currentSource == nil ? nil : workflow.rootView.page.selection.run.githubURL
        }
        guard !navigation.canGoBack, case .run(let id) = browser.selection else { return nil }
        return browser.actionPages[id]?.selection.run.githubURL
    }

    @objc private func openRunOnGitHub() {
        if let url = runURL { NSWorkspace.shared.open(url) }
    }

    private func updateToolbar() {
        if let navigation, transitioning === navigation { return }
        let host = model.manager
        viewIfLoaded?.window?.subtitle = navigation != nil || model.shownPane == .settings(.runners) ? host?.name ?? "" : ""
        back.isEnabled = navigation?.canGoBack == true
        forward.isEnabled = navigation?.canGoForward == true
        back.isHidden = !back.isEnabled && !forward.isEnabled
        forward.isHidden = back.isHidden
        // Navigational items precede the window title, which belongs to the list when both columns are visible.
        let fullWidth = navigation?.canGoBack == true
        back.isNavigational = fullWidth
        forward.isNavigational = fullWidth
        updateColumns(showList: !fullWidth)
        openGitHub.isHidden = runURL == nil
        let actions = macRunActions
        stop.isHidden = actions.stop == nil
        rerun.isHidden = actions.runAgain == nil
        addRunnerItem.isHidden = model.shownPane != .settings(.runners)
        addRunnerItem.isEnabled = !addRunnerItem.isHidden && host?.runnerPairing != nil
        newRun.isEnabled = host?.managedBy == nil
        let repositories = repositoryPane.flatMap { $0.canManageRepositories ? $0 : nil }
        updateRepositoryTools(repositories)
        updateEnvironmentTools(environmentPane)
        let messages = repositoryPane?.repositoryMessages ?? environmentPane?.environmentMessages ?? []
        paneWarning.isHidden = messages.isEmpty
        paneWarning.toolTip = messages.joined(separator: "\n")
        search.isHidden = runs == nil || fullWidth
        repositorySearch.isHidden = repositories == nil
        let query = runs?.search ?? ""
        if search.searchField.stringValue != query { search.searchField.stringValue = query }
        let repositoryQuery = repositories?.query ?? ""
        if repositorySearch.searchField.stringValue != repositoryQuery {
            repositorySearch.searchField.stringValue = repositoryQuery
        }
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
        if let repositoryPane { repositoryPane.query = repositorySearch.searchField.stringValue }
        else { runs?.search = search.searchField.stringValue }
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
    private var activeSearch: NSSearchToolbarItem { repositoryPane == nil ? search : repositorySearch }
    @objc private func findInPane(_ sender: Any?) { activeSearch.beginSearchInteraction() }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(goBack): back.isEnabled
        case #selector(goForward): forward.isEnabled
        case #selector(refreshPage): model.manager != nil
        case #selector(startRun): runs != nil && newRun.isEnabled && runSheet == nil
        case #selector(findInPane): !activeSearch.isHidden
        default: super.validateMenuItem(item)
        }
    }

    static func newRunCommand() -> NSMenuItem { .init(title: "New Run…", action: #selector(startRun), keyEquivalent: "n") }
    static func refreshCommand() -> NSMenuItem { .init(title: "Refresh", action: #selector(refreshPage), keyEquivalent: "r") }
    static func findCommand() -> NSMenuItem { .init(title: "Find…", action: #selector(findInPane), keyEquivalent: "f") }
    static func backCommand() -> NSMenuItem { .init(title: "Back", action: #selector(goBack), keyEquivalent: "[") }
    static func forwardCommand() -> NSMenuItem { .init(title: "Forward", action: #selector(goForward), keyEquivalent: "]") }

    override var windowCommands: [NSMenuItem] {
        let settings = NSMenuItem(title: "Settings…", action: #selector(selectSettings), keyEquivalent: ",")
        return super.windowCommands + [settings, Self.newRunCommand(), Self.refreshCommand(), Self.findCommand(),
                                       Self.backCommand(), Self.forwardCommand()]
    }

    @objc func selectSettings(_ sender: Any?) { model.pane = .settings(.general) }

    func showRuns() {
        model.pane = .runs
        resetHistory()
        if runs != nil { updateToolbar() }
    }

    @objc func showMacOnDashboard(_ sender: Any?) {
        guard model.service == nil, !isAddingMac, pairing.macs.isEmpty else { return }
        presentAddMacSheet(for: pairing) { [model] _ in model.showPairedHost() }
    }

    @objc func addRunner() {
        guard !isAddingMac, let managed = model.manager?.runnerPairing else { return }
        presentAddMacSheet(for: managed) { [model] mac in model.pane = .settings(.managedMac(mac.id)) }
    }
}

/// The dashboard's pane when no manager is selected.
@MainActor
final class NoMacsViewController: NSHostingController<NoMacsView> {
    init(model: DashboardWindowModel) {
        super.init(rootView: NoMacsView(pairing: model.pairing, login: model.login, addMac: model.pairHost))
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
            let pairingAgain = pairing.continuingAccess(afterRemoving: mac.id)
                ?? "To reconnect to this manager, pair the Macs again."
            confirmation = (mac, [impact, pairingAgain].compactMap { $0 }.joined(separator: " "))
        }
    }
}

@MainActor
struct NoMacsView: View {
    let pairing: PairedMacs
    let login: DashboardLogin?
    let addMac: @MainActor () -> Void


    var body: some View {
        ContentUnavailableView {
            Label(pairing.hasLegacyHosts ? "Choose Your Manager" : "No Paired Manager", systemImage: "desktopcomputer")
        } description: {
            if let recovery = pairing.legacyHostMessage { Text(recovery) }
            else {
                Text("On the manager, open General → Dashboards in XcodeHomeRunner and choose Allow Dashboard…")
                Text("Within five minutes, choose Pair Manager here. If the codes match, choose Pair here and Allow on the manager. To submit a run, select Runs and click + in the toolbar.")
            }
            if let message = pairing.pairingMessage { ErrorText(message) }
        } actions: {
            if pairing.hasLegacyHosts {
                DisconnectHostMenu(pairing: pairing)
            } else if pairing.macs.isEmpty {
                Button("Pair Manager…", action: addMac).buttonStyle(.borderedProminent)
            }
            if let login { DashboardLoginToggle(login: login) }
        }
    }
}

@MainActor
struct DisconnectHostMenu: View {
    let pairing: PairedMacs
    @State private var removal = PairingRemoval()

    var body: some View {
        Group {
            if let host = pairing.dashboardHost {
                Button("Disconnect Manager…", role: .destructive) { removal.check(host, in: pairing) }
            } else {
                Menu("Disconnect Manager…") {
                    ForEach(pairing.macs) { mac in
                        Button("\(mac.name) (\(mac.id.uuidString))") { removal.check(mac, in: pairing) }
                    }
                }
            }
        }
        .disabled(removal.checking || pairing.isDisconnectingLegacyHost)
        .confirmationDialog("Disconnect \(removal.confirmation?.mac.name ?? "the manager")?", isPresented: Binding(
            get: { removal.confirmation != nil }, set: { if !$0 { removal.confirmation = nil } }
        ), presenting: removal.confirmation) { confirmation in
            Button("Disconnect", role: .destructive) { Task { await pairing.remove(confirmation.mac.id) } }
        } message: { confirmation in
            Text(confirmation.message)
        }
    }
}

#if DEBUG
#Preview("Dashboard") { HostPreview.dashboard(hasHost: true) }
#Preview("Dashboard Environments") { HostPreview.dashboard(hasHost: true, pane: .environments) }
#Preview("Dashboard Manager") {
    HostPreview.dashboard(hasHost: true, pane: .mac)
}
#Preview("Dashboard Managed Runner") {
    HostPreview.dashboard(hasHost: true, pane: .managedMac(HostPreview.hostManagedMac.id))
}
#Preview("Dashboard Manager Not Found") {
    HostPreview.dashboard(hasHost: true, notFound: true)
}
#Preview("Dashboard Without Macs") {
    HostPreview.dashboard(hasHost: false)
}
#endif
