import AppKit
import NavigationStackController
import Observation
import ObservationBridge
import ParameterStoreKit
import SecretsManagerKit
import ServiceManagement
import SwiftUI
import XcodeRunnerGitHub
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

    @MainActor init(jobs: [ClientJob], submitters: Set<UUID>) {
        var active: [Item] = []
        var unopened: [Item] = []
        for job in jobs where submitters.contains(job.id.client) && job.plan.action != .archive {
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
    var runMenu: RunMenu { RunMenu(jobs: clientJobs.jobs, submitters: submitters) }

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
final class ClientLogin {
    private(set) var enabled = false
    let setup: ThisMacSetup?
    private let isEnabled: @MainActor () -> Bool

    init(setup: ThisMacSetup? = .forClient(),
         isEnabled: @escaping @MainActor () -> Bool = { SMAppService.mainApp.status == .enabled }) {
        self.setup = setup
        self.isEnabled = isEnabled
        setup?.didInstall = { [weak self] in self?.refreshLoginItem() }
    }

    // macOS uses notRegistered both on first launch and after the person removes the login item.
    private static let didSetUpLoginItem = "didSetUpDashboardLoginItem"

    /// Once the service is installed, its LaunchAgent starts XcodeHomeRunner. An old client login item can still open this copy.
    static func retireLoginItemForHost() {
        guard UserDefaults.standard.bool(forKey: didSetUpLoginItem) else { return }
        let service = SMAppService.mainApp
        let status = service.status
        guard status == .enabled || status == .requiresApproval else { return }
        do { try service.unregister() } catch {
            NSLog("Could not remove the paired Mac login item: %@", error.localizedDescription)
        }
    }

    func setUpLoginItem() {
        guard !UserDefaults.standard.bool(forKey: Self.didSetUpLoginItem) else { return }
        do {
            try registerLoginItemIfNeeded()
            UserDefaults.standard.set(true, forKey: Self.didSetUpLoginItem)
        } catch {
            NSLog("Could not register the paired Mac to open at login: %@", error.localizedDescription)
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
struct ClientLoginToggle: View {
    let login: ClientLogin

    var body: some View {
        Toggle("Open XcodeHomeRunner at login", isOn: Binding(get: { login.enabled }, set: login.changeOpenAtLogin))
    }
}

/// Without a local service, the paired Mac shows the paired coordinator in the menu bar and window.
///
/// It creates no runner folders or execution pool, registers no runners, and keeps only its pairing in the Keychain.
/// It stays in the menu bar after its window closes, and is in the Dock only while the window is open.
@MainActor
final class Client: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private let pairing: PairedMacs
    private let localCaches = LocalCompilerServices()
    private var windowController: NSWindowController?
    private lazy var login = ClientLogin()
    private var content: ClientSplitViewController? { windowController?.contentViewController as? ClientSplitViewController }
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
        localCaches.start(pairing)
        // A CLI command can change the pairing in a separate process.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(hostChangedByCommand(_:)), name: HostControl.clientHostChangedNotification,
            object: nil
        )
        pairing.startClientUpdates()
        showWindow(nil)
        pairing.clientJobs.notifications?.didFinishLaunching { [weak self] in self?.openRun($0) }
        print("Client started.")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(nil)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if stopped { return .terminateNow }
        if let confirmation = pairing.clientJobs.quitConfirmation, !sender.confirmQuit(message: confirmation.message) {
            return .terminateCancel
        }
        Task {
            localCaches.stop()
            await pairing.shutDown()
            stopped = true
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func showWindow(_ select: ((ClientSplitViewController) -> Void)?) {
        if windowController == nil {
            let model = ClientWindowModel(pairing: pairing, login: login)
            model.showDashboard = { [weak self] in self?.showWindow(nil) }
            windowController = makePaneWindowController(content: ClientSplitViewController(model: model), autosaveName: model.autosaveName)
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
        content?.selectSettings(sender)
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
        if let host = pairing.clientHost {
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
        pairing.clientJobs.notifications?.addMenu(to: statusMenu)
        statusMenu.addItem(.separator())
        statusMenu.addItem(withTitle: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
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
        file.addItem(ClientSplitViewController.newRunCommand())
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
        edit.addItem(ClientSplitViewController.findCommand())

        let view = add(NSMenu(title: "View"))
        view.addItem(ClientSplitViewController.refreshCommand())
        view.addItem(.separator())
        view.addItem(PaneSplitViewController.sidebarCommand())
        view.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]))

        let go = add(NSMenu(title: "Go"))
        go.addItem(ClientSplitViewController.backCommand())
        go.addItem(ClientSplitViewController.forwardCommand())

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
        if pairing.clientHost != nil {
            menu.addItem(withTitle: "Add Runner…", action: #selector(addManagedMac(_:)), keyEquivalent: "").target = self
        } else {
            menu.addItem(withTitle: "Pair Coordinator…", action: #selector(showMacOnClient(_:)), keyEquivalent: "").target = self
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(showMacOnClient(_:)): return content?.isAddingMac != true && pairing.macs.isEmpty
        case #selector(addManagedMac(_:)):
            guard content?.isAddingMac != true, let host = pairing.clientHost else { return false }
            return CoordinatorSource.remote(pairing, host).runnerPairing != nil
        default: return true
        }
    }

    @objc private func showMacOnClient(_ sender: Any?) {
        showWindow(nil)
        content?.showMacOnClient(sender)
    }

    @objc private func addManagedMac(_ sender: Any?) {
        showWindow(nil)
        content?.addRunner()
    }
}

enum ClientPage: Hashable {
    case runs
    case settings(HostPane)
}

/// A closed window can switch away from a coordinator and back to it before AppKit observes either change.
struct ClientPane: Hashable {
    let panesID: UUID
    let usesService: Bool
    let pane: ClientPage
}

@MainActor @Observable
final class ClientWindowModel {
    let pairing: PairedMacs
    var pane: ClientPage {
        didSet {
            if case .settings(.repositories(let scope)) = pane { repositoryScope = scope }
        }
    }
    private(set) var browser = RunBrowser()
    private(set) var panes: WindowPanes?
    var coordinator: CoordinatorSource? { panes?.coordinator }
    private(set) var runnerSamples: [RunnerMacStatus]?
    private var inventorySession: UUID?
    private(set) var inventoryFailure: String?
    @ObservationIgnored var addRunner: @MainActor () -> Void = {}
    @ObservationIgnored private var selectionObservation: WindowObservation?
    @ObservationIgnored private var windowObservation: WindowObservation?
    @ObservationIgnored private var location: CoordinatorSource.Location?
    private let capacity = RefreshTask()
    private let coordinatorSettings = RefreshTask()
    private enum SharedPage: Equatable {
        case table(HostJobOptions.Kind)
        case swiftBuild
    }
    @ObservationIgnored private var sharedPage: SharedPage?
    private let history = RefreshTask()

    let login: ClientLogin?
    let service: HostSettingsModel?
    private let localPane: MacPaneModel?
    private let localSlots = RefreshTask()
    let autosaveName = "XcodeHomeRunnerDashboard"
    @ObservationIgnored var showRepositoryRuns: @MainActor (ActionsView.Source) -> Void = { _ in }
    @ObservationIgnored var showSettings: @MainActor () -> Void = {}
    @ObservationIgnored var showDashboard: @MainActor () -> Void = {}
    @ObservationIgnored var pairHost: @MainActor () -> Void = {}

    private enum Destination {
        case automatic
        case local
        case paired(UUID)
    }

    private var destination = Destination.automatic
    private var managementID: UUID?

    init(pairing: PairedMacs, service: HostSettingsModel? = nil, login: ClientLogin? = nil, pane: HostPane? = nil) {
        self.pairing = pairing
        self.service = service
        self.login = login
        localPane = service.map(MacPaneModel.init(settings:))
        self.pane = pane.map(ClientPage.settings) ?? .runs
        if case .repositories(let scope) = pane { repositoryScope = scope }
        service?.management.attachClient(pairing)
        selectionObservation = WindowObservation { [weak self] in
            guard let self else { return }
            updateCoordinator()
            panes?.updateRepositoryAccount()
            // A later registration report can bring Other back without the user selecting it.
            if let repositoryFallback { self.pane = repositoryFallback }
        }
    }

    var noticePairing: PairedMacs {
        if pairing.removalNotice != nil { return pairing }
        return coordinator?.localSettings?.managedMacs ?? pairing
    }

    private var groupHost: PairedMac? {
        guard let service else { return pairing.clientHost }
        // Keep the old submitter ID and its local results when it belongs to this coordinator.
        if let paired = pairing.clientHost, !paired.pairing.needsPairing,
           pairing.macsManaged(by: paired.id).localRunner(service.management) != nil {
            return paired
        }
        return pairing.grantedHost
    }

    func showGroup() {
        destination = .automatic
        updateCoordinator()
        pane = .runs
    }

    var showingPairedHost: Bool { coordinator?.remoteHost != nil }

    func showPairedHost() {
        guard let host = pairing.clientHost else { return }
        destination = .paired(host.id)
        updateCoordinator()
        pane = .runs
    }

    func showThisMac() {
        guard service != nil else { return }
        destination = .local
        updateCoordinator()
        pane = .settings(.mac)
    }

    func showSubmitter(_ id: UUID) -> Bool {
        if service?.management.hostID == id {
            destination = .local
        } else if pairing.clientDestination(id) != nil {
            destination = .paired(id)
        } else {
            return false
        }
        updateCoordinator()
        return true
    }

    private func updateCoordinator() {
        if managementID != service?.management.coordinator?.id {
            managementID = service?.management.coordinator?.id
            destination = .automatic
        }
        let host: PairedMac?
        switch destination {
        case .automatic: host = groupHost
        case .local: host = nil
        case .paired(let id):
            guard let paired = pairing.clientDestination(id) else {
                destination = .automatic
                updateCoordinator()
                return
            }
            host = paired
        }
        let source = host.map { CoordinatorSource.remote(pairing, $0) } ?? service.map(CoordinatorSource.local)
        let localRunner = host.flatMap { host in
            service.flatMap { pairing.macsManaged(by: host.id).localRunner($0.management) }
        }
        // A notification can select the remote run before the first runner list arrives.
        // Learning which runner is local must not replace the browser or its selection.
        if coordinator?.remoteHost == source?.remoteHost, (coordinator == nil) == (source == nil) {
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
        runnerQuery = ""
        panes = source.map { source in
            WindowPanes(coordinator: source, localPane: localPane, localRunner: localRunner,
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
        if pairing.clientUpdates == nil {
            coordinatorSettings.poll { [weak self, pairing] in
                if let host = self?.coordinator?.remoteHost ?? pairing.clientHost { await pairing.refresh(host.id) }
            }
        }
        startLocalSlots()
        windowObservation = WindowObservation { [weak self] in self?.updateReads() }
    }

    func stop() {
        windowObservation = nil
        localSlots.stop()
        coordinatorSettings.stop()
        stopReads()
    }

    private func stopReads() {
        location = nil
        sharedPage = nil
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

    var connectionFailure: String? { coordinator?.connectionFailure }

    var lastUpdate: Date? {
        if let connection = coordinator?.connection { return connection.settingsReadAt }
        if case .settings(.managedMac(let id)) = shownPane, let date = panes?.runner(id).connection?.settingsReadAt {
            return date
        }
        if browser.failure != nil { return browser.lastUpdated }
        return nil
    }

    var issues: [String] {
        guard let coordinator, let panes else { return [] }
        var messages: [String?] = [connectionFailure, inventoryFailure, browser.failure, coordinator.managedMacs.paneMessage]
        switch shownPane {
        case .runs:
            messages.append(browser.report?.warning)
        case .settings(.access):
            messages += coordinator.localSettings?.managedMacs.settingsSyncErrors() ?? []
        case .settings(.managedMac(let id)):
            messages.append(panes.runner(id).connection?.explanation)
        default: break
        }
        messages.append(coordinator.waitingForGroup)
        var seen = Set<String>()
        return messages.compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    private var hasCoordinatorEndpoint: Bool { coordinator?.location != nil }

    var waitingForCoordinator: Bool {
        guard let coordinator, !hasCoordinatorEndpoint else { return false }
        return connectionFailure == nil || (browser.report == nil && coordinator.awaitingFirstGroupReport)
    }

    func jobReadFailure(for page: RunBrowser.ActionPage) -> String? {
        browser.jobReadFailure(for: page, excluding: connectionFailure)
    }

    var workflowSettings: GitHubReport? {
        guard let coordinator, hasCoordinatorEndpoint else { return nil }
        // The GitHub reply precedes the managed runners request, which can fail independently.
        return coordinator.github
    }

    var loadingInventory: Bool { capacity.isRunning && inventoryFailure == nil && runnerSamples == nil }

    func loadingRuns(in sources: [ActionsView.Source]) -> Bool {
        guard shownPane == .runs, hasCoordinatorEndpoint else { return false }
        if browser.source != .github, history.isRunning, browser.report == nil, browser.failure == nil { return true }
        return browser.source != .mac && browser.loadingActions(in: sources)
    }

    private func updateReads() {
        guard let coordinator, let panes else { return }
        guard coordinator.isCurrent else { return }
        defer {
            if shownPane == .runs { browser.start(coordinator: coordinator, jobs: pairing.clientJobs) }
            else { browser.stop() }
        }
        guard let address = coordinator.location else {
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
                    try await coordinator.readCapacity(showSamples: { self?.runnerSamples = $0 },
                                                   showReport: { self?.showRunners($0, on: $1) })
                } catch {
                    if !Task.isCancelled { self?.inventoryFailure = error.localizedDescription }
                }
            }
            panes.startRotation()
            history.poll(every: .seconds(4)) { [browser, pairing] in
                await browser.readHistory(from: coordinator, jobs: pairing.clientJobs)
            }
        }
        panes.select(settingsPane)
        let page: SharedPage? = switch settingsPane {
        case .buildSettings: .table(panes.environments.sharedKind)
        case .swiftBuild: .swiftBuild
        default: nil
        }
        if sharedPage != page {
            sharedPage = page
            if page != nil { refreshSettings() }
        }
    }

    func becameActive() {
        switch settingsPane {
        case .repositories, .buildSettings, .swiftBuild, .releaseKeys, .access, .github, .idleJobs: refreshSettings()
        default: break
        }
    }

    private func refreshSettings() {
        (pairing.clientUpdates ?? coordinatorSettings).refresh()
        if hasCoordinatorEndpoint { panes?.refresh(settingsPane) }
    }

    func refresh(completion: (@MainActor () -> Void)? = nil) {
        refreshSettings()
        localSlots.refresh()
        if hasCoordinatorEndpoint {
            capacity.refresh(completion: completion)
            panes?.refreshRunners()
            history.refresh()
        } else { completion?() }
        browser.refresh()
    }

    func showRunners(_ report: ManagedMacsReport, on host: UUID) {
        guard coordinator?.pairingID == host else { return }
        inventoryFailure = nil
        pairing.macsManaged(by: host).show(report)
        inventorySession = report.session
        runnerSamples = report.runnerMacs
    }

    func inventory(for host: UUID?) -> [RunnerMacStatus]? {
        guard let coordinator, coordinator.pairingID == host else { return nil }
        var inventory = coordinator.inventory(samples: runnerSamples, session: inventorySession, failed: inventoryFailure != nil)
        if let service, let id = panes?.localRunner {
            let local = RunnerMacStatus(id: id, name: service.management.name, slots: service.runnerSlots, publicVM: service.publicVM)
            if let index = inventory?.firstIndex(where: { $0.id == id }) {
                inventory?[index] = local
            } else if let host, pairing.grantedHost?.hostID == coordinator.remoteHost?.hostID {
                if inventory == nil {
                    let status = pairing.status(of: host)
                    inventory = [RunnerMacStatus(name: coordinator.name, slots: .init(state: .unavailable, reason: status.title))]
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

    func runnerCards(for coordinator: CoordinatorSource) -> [RunnerCardData]? {
        guard let inventory = inventory(for: coordinator.pairingID) else { return nil }
        // A failed or superseded poll leaves the last settings inventory visible.
        let current: Bool
        switch coordinator {
        case .local: current = true
        case .remote(let hosts, let host):
            current = inventoryFailure == nil && coordinator.location != nil && inventorySession == hosts.macsManaged(by: host.id).session
        }
        let sampled = Set((current ? runnerSamples ?? [] : []).map(\.id))
        return inventory.map { mac in
            var activity = mac.id.map { runnerActivity($0, sample: mac, managed: coordinator.managedMacs) }
                ?? coordinator.activity(sample: mac)
            // The coordinator relays dedicated VM heartbeats in the inventory even if its settings request failed.
            if mac.isDedicatedVM, sampled.contains(mac.id) { activity.relayIsOnline = true }
            return RunnerCardData(mac: mac, activity: activity, hasSlotSample: sampled.contains(mac.id))
        }
    }

    private var repositoryFallback: ClientPage? {
        guard pane == .settings(.repositories(.other)), panes?.contains(pane) == false else { return nil }
        return .settings(.repositories(.privateRunners))
    }

    var shownPane: ClientPage {
        if case .settings(.managedMac) = pane, panes?.contains(pane) == false { return .settings(.runners) }
        if case .settings(let item) = pane, item.isAdministrationPane, let coordinator,
           !coordinator.administrationPanes.contains(item) {
            return .runs
        }
        return repositoryFallback ?? pane
    }

    var paneMessages: [String] {
        guard let panes, case .settings(let pane) = shownPane else { return [] }
        let environments = panes.environments
        if case .repositories(let scope) = pane {
            let list = panes.repositories(scope)
            let messages = list.repositoryMessages
            guard list.repositoryRows.contains(where: { $0.id == environments.selectedRepositoryID }) else { return messages }
            return messages + environments.environmentMessages(for: pane)
        }
        return environments.environmentMessages(for: pane)
    }

    func runnerPane(for run: HostRun) -> ClientPane? {
        if let id = run.runnerID {
            guard let panes, panes.contains(.settings(.managedMac(id))) else { return nil }
            return key(for: .settings(.managedMac(id)), in: panes)
        }
        let matches = runnerRows.filter { $0.title == run.runner }
        return matches.count == 1 ? matches.first?.pane : nil
    }

    var runnerRows: [SidebarRow] {
        guard let panes else { return [] }
        let coordinator = panes.coordinator
        let managed = coordinator.managedMacs
        let live = inventory(for: coordinator.pairingID)
        var activity = coordinator.activity(sample: live?.first)
        if activity.connection == .checking, let connectionFailure {
            activity.connection = .unreachable(connectionFailure)
        }
        let host = SidebarRow(pane: key(for: .settings(.mac), in: panes), title: coordinator.name,
                              icon: HostPane.mac.icon, status: activity.sidebarStatus)
        return [host] + managed.listedMacs.map { mac in
            let sample = live?.first { $0.id == mac.id }
            return SidebarRow(pane: key(for: .settings(.managedMac(mac.id)), in: panes), title: mac.name,
                              icon: HostPane.mac.icon, status: runnerActivity(mac.id, sample: sample, managed: managed).sidebarStatus)
        }
    }

    var runnerQuery = ""
    private(set) var repositoryScope: RepositoryScope = .privateRunners

    var sidebarGroups: [SidebarGroup] {
        guard let panes else { return [] }
        let coordinator = panes.coordinator
        func row(_ item: HostPane, title: String? = nil) -> SidebarRow {
            SidebarRow(pane: key(for: .settings(item), in: panes), title: title ?? item.title(in: coordinator), icon: item.icon)
        }
        let runs = SidebarRow(pane: key(for: .runs, in: panes), title: "Runs", icon: .symbol("play.rectangle"))
        var runners = row(.runners)
        runners.status = RunnerStatus.summary(for: runnerRows)
        let scope = panes.repositoryScopes.contains(repositoryScope) ? repositoryScope : .privateRunners
        let repositories = row(.repositories(scope), title: "Repositories")
        var groups = [SidebarGroup(title: "Workspace", rows: [runs, runners, repositories])]
        let administration = coordinator.administrationPanes
        if coordinator.accessReport != nil, !administration.isEmpty {
            groups.append(SidebarGroup(title: "Administration", rows: administration.map { row($0) }))
        }
        return groups
    }

    var selectedSidebarPane: ClientPane? {
        switch shownPane {
        case .settings(.mac), .settings(.managedMac): panes.map { key(for: .settings(.runners), in: $0) }
        default: selectedPane
        }
    }

    var showingRunnerList: Bool { selectedPane?.pane == .settings(.runners) }

    var showingRunner: Bool {
        switch shownPane {
        case .settings(.mac), .settings(.managedMac): true
        default: false
        }
    }

    private func key(for page: ClientPage, in panes: WindowPanes) -> ClientPane {
        let usesService = if case .settings(.managedMac(let id)) = page { panes.localRunner == id } else { false }
        return ClientPane(panesID: panes.id, usesService: usesService, pane: page)
    }

    var selectedPane: ClientPane? { panes.map { key(for: shownPane, in: $0) } }

    func containsPane(_ key: ClientPane) -> Bool {
        guard let panes, key == self.key(for: key.pane, in: panes) else { return false }
        return panes.contains(key.pane)
    }

    func select(_ row: ClientPane) {
        if containsPane(row) { pane = row.pane }
    }

    var title: String {
        guard let coordinator else { return "XcodeHomeRunner" }
        return switch shownPane {
        case .runs: "Runs"
        case .settings(.repositories): "Repositories"
        case .settings(let item): item.title(in: coordinator)
        }
    }
}

/// Each cached list owns its search field, so switching columns preserves the query and selection.
@MainActor
private final class ListColumn: NSViewController, NSSearchFieldDelegate {
    let search = NSSearchField()
    private let query: Binding<String>
    private var observation: WindowObservation?

    init(_ title: String, query: Binding<String>, content: some View) {
        self.query = query
        super.init(nibName: nil, bundle: nil)
        search.placeholderString = title
        search.setAccessibilityLabel(title)
        search.delegate = self
        let list = NSHostingController(rootView: content)
        list.sizingOptions = []
        addChild(list)
        view = NSView()
        for item in [search, list.view] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        NSLayoutConstraint.activate([
            search.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            search.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            search.topAnchor.constraint(equalToSystemSpacingBelow: view.safeAreaLayoutGuide.topAnchor, multiplier: 1),
            list.view.topAnchor.constraint(equalToSystemSpacingBelow: search.bottomAnchor, multiplier: 1),
            list.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            list.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            list.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        observation = WindowObservation { [weak self] in
            guard let self else { return }
            let text = query.wrappedValue
            if search.stringValue != text { search.stringValue = text }
        }
    }

    required init?(coder: NSCoder) { nil }

    func controlTextDidChange(_ obj: Notification) { query.wrappedValue = search.stringValue }
}

@MainActor
final class ClientSplitViewController: PaneSplitViewController, NavigationStackControllerDelegate, NSSearchFieldDelegate {
    private var pairing: PairedMacs { model.pairing }

    override init(model: ClientWindowModel) {
        super.init(model: model)
        model.showSettings = { [weak self] in self?.selectSettings(nil) }
        model.showRepositoryRuns = { [weak self] source in
            guard let self else { return }
            self.model.browser.showRepository(source)
            showRuns()
        }
        model.pairHost = { [weak self] in self?.showMacOnClient(nil) }
        model.addRunner = { [weak self] in
            self?.model.showDashboard()
            self?.addRunner()
        }
    }

    required init?(coder: NSCoder) { nil }

    private weak var runStack: NavigationStackController?
    private weak var runnerStack: NavigationStackController?
    private var runnerTransition: ClientPane?
    private var navigation: NavigationStackController?
    private var runObservation: WindowObservation?
    private weak var displayedJob: ClientJob? {
        didSet {
            guard oldValue !== displayedJob else { return }
            oldValue?.isDetailVisible = false
            displayedJob?.isDetailVisible = true
        }
    }
    private var runs: RunBrowser? {
        guard let navigation, navigation === runStack else { return nil }
        return model.browser
    }
    // A run is acknowledged only after the transition completes.
    private weak var transitioningRunStack: NavigationStackController?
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
        let coordinator = panes.coordinator
        switch model.shownPane {
        case .settings(.runners), .settings(.mac), .settings(.managedMac):
            let stack = NavigationStackController(rootViewController: hosting(RunnersView(model: model, panes: panes)))
            stack.delegate = self
            runnerStack = stack
            runnerTransition = nil
            return stack
        case .settings(.buildSettings): return EnvironmentsController(model: panes.environments)
        case .settings(.swiftBuild): return SwiftBuildController(model: panes.swiftBuild)
        case .settings(.idleJobs): return IdleJobsController(model: panes.idleJobs)
        case .settings(.releaseKeys): return hosting(ReleaseKeysView(model: panes.environments))
        case .settings(.access): return hosting(AccessView(model: panes.environments))
        case .runs:
            let root = runsPage(coordinator: coordinator, browser: model.browser, selection: nil)
            let stack = NavigationStackController(rootViewController: root)
            stack.delegate = self
            runStack = stack
            resetOnArrival = false
            return stack
        case .settings(.github): return OverviewViewController(model: panes.github, window: model)
        case .settings(.repositories(let scope)): return OverviewViewController(model: panes.repositories(scope), window: model)
        }
    }

    override func selectedPage(in controller: NSViewController) -> NSViewController {
        guard let stack = runnerStack, controller === stack, let root = stack.viewControllers.first,
              let panes = model.panes, let page = model.selectedPane else { return controller }
        if let current = stack.topViewController as? MacViewController, current.page == page { return current }
        let mac: MacPaneModel
        switch page.pane {
        case .settings(.mac): mac = panes.mac
        case .settings(.managedMac(let id)): mac = panes.runner(id)
        default:
            if stack.canGoBack { stack.goBack(animated: animate) }
            return root
        }
        if let next = stack.forwardViewControllers.first as? MacViewController, next.page == page {
            stack.goForward(animated: animate)
            return next
        }
        let detail = cachedDetail(for: page) { MacViewController(model: mac, page: page) }
        if stack.canGoBack {
            stack.setViewControllers([root, detail], animated: false)
        } else {
            stack.pushViewController(detail, animated: animate)
        }
        return detail
    }

    private func hosting(_ view: some View) -> NSViewController {
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = []
        return controller
    }

    override func makeListViewController() -> NSViewController? {
        guard let panes = model.panes else { return nil }
        switch model.shownPane {
        case .settings(.repositories(let scope)):
            @Bindable var repository = panes.repositories(scope)
            return ListColumn("Search Repositories", query: $repository.query,
                              content: RepositoryList(model: repository, panes: panes, window: model))
        case .settings(.releaseKeys): return hosting(ReleaseKeysList(model: panes.environments))
        case .runs:
            let coordinator = panes.coordinator
            @Bindable var browser = model.browser
            return ListColumn("Search Runs", query: $browser.search, content: RunsList(model: model, coordinator: coordinator, browser: browser) { [weak self] id in
                self?.showRun(id)
            } showAction: { [weak self] selection in
                guard let self else { return }
                showAction(browser.actionPage(for: selection))
            })
        default: return nil
        }
    }

    private func runsPage(coordinator: CoordinatorSource, browser: RunBrowser, selection: HostRun.ID?) -> NSViewController {
        hosting(RunsView(model: model, coordinator: coordinator, browser: browser, selection: selection) { [weak self] plan in
            self?.presentRun(plan)
        })
    }

    private var runSheet: NSHostingController<NewRunView>? {
        presentedViewControllers?.first { $0 is NSHostingController<NewRunView> } as? NSHostingController<NewRunView>
    }

    // Both pages are on screen during a swipe, so the window owns the one draft for either page.
    private func presentRun(_ plan: RunPlan) {
        guard let coordinator = model.coordinator, coordinator.acceptsSubmissions, let runs, runSheet == nil else { return }
        // Dismissal can deliver didEndSheet synchronously, so select the new run first.
        let archive = ArchiveModel(coordinator: coordinator)
        let sheet = NSHostingController(rootView: NewRunView(plan: plan, archive: archive, archived: { [weak self] id in
            guard let self, let sheet = runSheet, model.browser === runs, coordinator.isCurrent else { return }
            showSubmission(.distribution(id), in: runs)
            dismiss(sheet)
        }) { [weak self] plan in
            guard let self, let sheet = runSheet else { return }
            if let plan, !pairing.isShuttingDown, model.browser === runs, coordinator.isCurrent {
                let job = try coordinator.submit(plan, jobs: pairing.clientJobs)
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
        if let id, !model.showSubmitter(id.client) { return }
        guard model.coordinator != nil else { return }
        model.browser.showSubmission(id.map(RunBrowser.ID.mac))
        showRuns()
    }

    func showRun(_ id: HostRun.ID) {
        guard let coordinator = model.coordinator, let runs else { return }
        let detail = runsPage(coordinator: coordinator, browser: runs, selection: id)
        navigation?.pushViewController(detail, animated: animate)
    }

    private func showAction(_ page: RunBrowser.ActionPage) {
        guard let coordinator = model.coordinator else { return }
        let detail = hosting(ActionsView(model: model, coordinator: coordinator, page: page))
        navigation?.pushViewController(detail, animated: animate)
    }

    private var selectedAction: RunBrowser.ActionPage? {
        guard let runs, case .run(let id) = runs.selection else { return nil }
        return runs.actionPages[id]
    }

    @objc private func openSelectedRun() {
        if let page = selectedAction { showAction(page) }
        else if let id = selectedRunID { showRun(id) }
    }

    private func resetHistory() {
        guard let navigation = runStack, let root = navigation.viewControllers.first, navigation.canGoBack || navigation.canGoForward else { return }
        if transitioningRunStack === navigation {
            resetOnArrival = true
        } else {
            navigation.setViewControllers([root], animated: false)
        }
    }

    func navigationStackController(_ controller: NavigationStackController, willShow viewController: NSViewController,
                                   operation: NavigationStackOperation, animated: Bool) {
        if controller === runnerStack {
            runnerTransition = model.selectedPane
        } else if controller === runStack {
            transitioningRunStack = controller
        } else {
            return
        }
        guard controller === navigation else { return }
        back.isEnabled = false
        forward.isEnabled = false
        displayedJob = nil
    }

    func navigationStackController(_ controller: NavigationStackController, didShow viewController: NSViewController,
                                   operation: NavigationStackOperation, animated: Bool) {
        if transitioningRunStack === controller { transitioningRunStack = nil }
        if controller === runnerStack {
            let original = runnerTransition
            runnerTransition = nil
            guard controller === navigation else { return }
            // A swipe may have been cancelled, or the runner may have disappeared mid-transition.
            if original == model.selectedPane, let detail = viewController as? MacViewController,
               model.containsPane(detail.page) {
                model.select(detail.page)
            } else if original == model.selectedPane, viewController === controller.viewControllers.first {
                model.pane = .settings(.runners)
            } else {
                _ = selectedPage(in: controller)
            }
            if runObservation != nil { observeRunPage() }
            return
        }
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
        guard transitioningRunStack == nil, model.shownPane == .runs,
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
        displayedJob = pairing.clientJobs.jobs.first { $0.id == id }
        // A delivered notification can outlive the local job across launches.
        if displayedJob == nil, id.client == model.coordinator?.submitterID {
            pairing.clientJobs.notifications?.remove(for: id)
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

    private lazy var historyButtons: NSToolbarItemGroup = {
        let actions = [(label: "Back", symbol: "chevron.backward", action: #selector(goBack)),
                       (label: "Forward", symbol: "chevron.forward", action: #selector(goForward))]
        let item = NSToolbarItemGroup(itemIdentifier: .init("history"), titles: actions.map(\.label),
                                      selectionMode: .momentary, labels: actions.map(\.label), target: nil, action: nil)
        item.label = "Back and Forward"
        item.visibilityPriority = .high
        item.controlRepresentation = .expanded
        item.autovalidates = false
        for (button, action) in zip(item.subitems, actions) {
            button.autovalidates = false
            if let image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: action.label) {
                button.title = ""
                button.image = image
            }
            button.toolTip = action.label
            button.target = self
            button.action = action.action
        }
        return item
    }()
    private var back: NSToolbarItem { historyButtons.subitems[0] }
    private var forward: NSToolbarItem { historyButtons.subitems[1] }

    private lazy var runnerTitle: NSToolbarItem = {
        let item = NSToolbarItem(itemIdentifier: .init("runner-summary"))
        item.label = "Runners"
        item.isBordered = false
        item.visibilityPriority = .high
        item.autovalidates = false
        let title = NSHostingView(rootView: RunnerTitle(model: model))
        title.sizingOptions = [.intrinsicContentSize]
        item.view = title
        return item
    }()

    private lazy var addRunnerItem = button("add-mac", "Add Runner…", "plus", #selector(addRunner))
    private lazy var newRun = button("newRun", "New Run…", "plus", #selector(startRun))
    private lazy var expandRun = button("expandRun", "Open Run", "arrow.up.left.and.arrow.down.right", #selector(openSelectedRun))
    private lazy var openGitHub = button("openRunOnGitHub", "Open run on GitHub", "arrow.up.forward.square", #selector(openRunOnGitHub))
    private lazy var stop = button("stopRun", "Stop", "stop.fill", #selector(stopRun))
    private lazy var rerun = button("runAgain", "Run Again…", "play.fill", #selector(runAgain))
    private lazy var runnerSearch = searchItem("runner-search", label: "Search Runners")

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
        addRepositories.isHidden = pane?.coordinator.canAdminister != true
    }

    @objc private func filterOwner(_ sender: NSMenuItem) {
        if let owner = sender.representedObject as? String { repositoryPane?.owner = owner }
    }

    @objc private func addOnGitHub() { repositoryPane?.coordinator.addRepositories() }
    @objc private func addOrganization() { repositoryPane?.coordinator.addRepositories(organization: true) }

    @objc private func showPaneIssue() {
        (repositoryPane ?? environmentPane)?.showingIssue = true
    }

    private var environmentPane: OverviewModel? {
        switch model.shownPane {
        case .settings(.buildSettings), .settings(.repositories): model.panes?.environments
        default: nil
        }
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
    private lazy var signing = button("signing", "App Distribution", "signature", #selector(showSigning), priority: .low)

    private func updateEnvironmentTools(_ pane: OverviewModel?) {
        let environment = repositoryPane?.repositoryRows.contains(where: { $0.id == pane?.selectedRepositoryID }) == true
            ? pane?.selectedRepositoryEnvironment : nil
        let connected = pane?.connection == nil
        storage.isHidden = environment?.section != .entries
        entries.isHidden = environment?.section != .entries
        signing.isHidden = environment?.section != .entries
        signing.isEnabled = connected
        addEntry.isHidden = environment.map { $0.section != .entries } ?? (repositoryPane != nil || pane?.showsSave != true)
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
            addEntry.isEnabled = connected && environment.entries?.canEditEntries == true && (environment.actions || pane?.coordinator.canAdminister == true)
        } else {
            addEntry.label = pane?.sharedKind == .buildSettings ? "Add Build Setting…" : "Add Environment Variable…"
            addEntry.isEnabled = connected && pane?.coordinator.canAdminister == true && pane?.isSavingJobOptions == false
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
    @objc private func addEnvironmentEntry() {
        if repositoryPane != nil { environmentPane?.selectedRepositoryEnvironment?.entries?.editing = RepositoryEntry(name: "") }
        else { environmentPane?.editingOption = HostJobOptions.Entry() }
    }
    @objc private func showSigning() {
        guard let pane = environmentPane else { return }
        pane.selectedRepositoryEnvironment?.section = .distribution
    }

    override var navigationItems: [NSToolbarItem] { [historyButtons, runnerTitle] }
    override var listItems: [NSToolbarItem] {
        if repositoryPane != nil { return [ownerFilter, addRepositories] }
        return runs == nil ? [] : [filter, newRun]
    }
    override var actionItems: [NSToolbarItem] {
        [openGitHub, stop, rerun, expandRun, runnerSearch,
         storage, entries, signing, addEntry, paneWarning, addRunnerItem]
    }

    private var macRunActions: (stop: ClientJob?, runAgain: RunPlan?) {
        guard let id = selectedRunID, let coordinator = model.coordinator, id.client == coordinator.submitterID else {
            return (nil, nil)
        }
        let job = pairing.clientJobs.jobs.first { $0.id == id }
        if let job, job.task != nil { return (job.canStop ? job : nil, nil) }
        guard coordinator.acceptsSubmissions else { return (nil, nil) }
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
        if let navigation, transitioningRunStack === navigation || (runnerStack === navigation && runnerTransition != nil) {
            back.isEnabled = false
            forward.isEnabled = false
            return
        }
        let host = model.coordinator
        let showingRunners = navigation != nil && navigation === runnerStack
        if showingRunners, let navigation, let next = navigation.forwardViewControllers.first as? MacViewController,
           !model.containsPane(next.page), let root = navigation.viewControllers.first {
            navigation.setViewControllers([root], animated: false)
        }
        runnerTitle.isHidden = !model.showingRunnerList
        if showingRunners, let host, case .settings(let key) = model.shownPane, key != .runners {
            let runner = model.runnerCards(for: host)?.first { $0.id == key }
            let status = [key == .mac && host.managedBy == nil ? "Coordinator" : nil, runner?.jobSummary].compactMap { $0 }
            viewIfLoaded?.window?.subtitle = status.joined(separator: " · ")
        } else {
            viewIfLoaded?.window?.subtitle = runs != nil ? host?.name ?? "" : ""
        }
        back.isEnabled = navigation?.canGoBack == true
        forward.isEnabled = navigation?.canGoForward == true
        historyButtons.isHidden = !showingRunners && !back.isEnabled && !forward.isEnabled
        // Navigational items precede the window title, which belongs to the list when both columns are visible.
        let fullWidth = navigation?.canGoBack == true
        historyButtons.isNavigational = showingRunners || fullWidth
        updateColumns(showList: !fullWidth)
        openGitHub.isHidden = runURL == nil
        expandRun.isHidden = fullWidth || (selectedRunID == nil && selectedAction == nil)
        let actions = macRunActions
        stop.isHidden = actions.stop == nil
        rerun.isHidden = actions.runAgain == nil
        runnerSearch.isHidden = !model.showingRunnerList
        if runnerSearch.searchField.stringValue != model.runnerQuery {
            runnerSearch.searchField.stringValue = model.runnerQuery
        }
        addRunnerItem.isHidden = !model.showingRunnerList
        addRunnerItem.isEnabled = !addRunnerItem.isHidden && host?.runnerPairing != nil
        newRun.style = .prominent
        newRun.isEnabled = host?.acceptsSubmissions == true
        let repositories = repositoryPane.flatMap { $0.canManageRepositories ? $0 : nil }
        updateRepositoryTools(repositories)
        updateEnvironmentTools(environmentPane)
        let messages = model.paneMessages
        paneWarning.isHidden = messages.isEmpty
        paneWarning.toolTip = messages.joined(separator: "\n")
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
        model.runnerQuery = runnerSearch.searchField.stringValue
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
    var listSearch: NSSearchField? {
        guard splitViewItems.count == 3 else { return nil }
        return (splitViewItems[1].viewController as? ListColumn)?.search
    }

    @objc private func findInPane(_ sender: Any?) {
        if let listSearch { listSearch.selectText(sender) }
        else if !runnerSearch.isHidden { runnerSearch.beginSearchInteraction() }
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(goBack): back.isEnabled
        case #selector(goForward): forward.isEnabled
        case #selector(refreshPage): model.coordinator != nil
        case #selector(startRun): runs != nil && newRun.isEnabled && runSheet == nil
        case #selector(findInPane): listSearch != nil || !runnerSearch.isHidden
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

    private(set) var settingsWindow: NSWindowController?

    @objc func selectSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let controller = NSHostingController(rootView: ThisMacSettings(window: model))
            let window = NSWindow(contentViewController: controller)
            window.title = "Settings"
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = NSWindowController(window: window)
        }
        NSApplication.shared.activate()
        settingsWindow?.showWindow(sender)
    }

    func showRuns() {
        model.pane = .runs
        resetHistory()
        if runs != nil { updateToolbar() }
    }

    @objc func showMacOnClient(_ sender: Any?) {
        guard model.service == nil, !isAddingMac, pairing.macs.isEmpty else { return }
        presentAddMacSheet(for: pairing) { [model] _ in model.showPairedHost() }
    }

    @objc func addRunner() {
        guard !isAddingMac, let managed = model.coordinator?.runnerPairing else { return }
        presentAddMacSheet(for: managed) { [model] mac in model.pane = .settings(.managedMac(mac.id)) }
    }
}

/// The paired Mac's pane when no coordinator is selected.
@MainActor
final class NoMacsViewController: NSHostingController<NoMacsView> {
    init(model: ClientWindowModel) {
        super.init(rootView: NoMacsView(model: model))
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
                ?? "To reconnect to this coordinator, pair the Macs again."
            confirmation = (mac, [impact, pairingAgain].compactMap { $0 }.joined(separator: " "))
        }
    }
}

@MainActor
struct NoMacsView: View {
    let model: ClientWindowModel
    private enum Setup: String, Identifiable {
        case coordinator = "Set Up a Coordinator"
        case runner = "Add This Mac as a Runner"
        var id: Self { self }
    }
    @State private var setup: Setup?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 80, height: 80)
                Text("Welcome to XcodeHomeRunner").font(.largeTitle.bold())
                Text("Choose how you want to use this Mac.").foregroundStyle(.secondary)
                GroupBox {
                    VStack(spacing: 0) {
                        if model.pairing.macs.isEmpty {
                            WelcomeAction(title: "Pair with a Coordinator", detail: "Submit builds and tests from this Mac.",
                                          symbol: "link", action: model.pairHost)
                        }
                        if model.login?.setup != nil {
                            Divider()
                            WelcomeAction(title: Setup.coordinator.rawValue, detail: "Connect GitHub and manage a group of Macs.",
                                          symbol: "server.rack") { setup = .coordinator }
                            Divider()
                            WelcomeAction(title: Setup.runner.rawValue, detail: "Run jobs for an existing coordinator.",
                                          symbol: "desktopcomputer") { setup = .runner }
                        }
                    }
                }
                if let message = model.pairing.pairingMessage { ErrorText(message) }
                Button("Open Settings…", action: model.showSettings).buttonStyle(.link)
            }
            .frame(maxWidth: 550)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
        .sheet(item: $setup) { choice in
            if let installer = model.login?.setup {
                Form {
                    Section(choice.rawValue) {
                        ThisMacSetupRow(setup: installer, asCoordinator: choice == .coordinator, standalone: true)
                    }
                }
                .formStyle(.grouped)
                .safeAreaBar(edge: .bottom, alignment: .trailing) {
                    Button("Done") { setup = nil }.keyboardShortcut(.defaultAction).padding()
                }
                .presentationSizing(.form)
            }
        }
    }
}

private struct WelcomeAction: View {
    let title: String
    let detail: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.title2).foregroundStyle(.tint).frame(width: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(detail).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

@MainActor
struct DisconnectHostMenu: View {
    let pairing: PairedMacs
    @State private var removal = PairingRemoval()

    var body: some View {
        if let host = pairing.clientHost {
            Button("Disconnect Coordinator…", role: .destructive) { removal.check(host, in: pairing) }
                .disabled(removal.checking || pairing.disconnectingHost == host.id)
                .confirmationDialog("Disconnect \(host.name)?", isPresented: Binding(
                    get: { removal.confirmation != nil }, set: { if !$0 { removal.confirmation = nil } }
                ), presenting: removal.confirmation) { confirmation in
                    Button("Disconnect", role: .destructive) { Task { await pairing.remove(confirmation.mac.id) } }
                } message: { confirmation in
                    Text(confirmation.message)
                }
        }
    }
}

#if DEBUG
#Preview("Client") { HostPreview.client(hasHost: true) }
#Preview("Client Swift Build") { HostPreview.client(hasHost: true, pane: .swiftBuild) }
#Preview("Client Build Settings") { HostPreview.client(hasHost: true, pane: .buildSettings) }
#Preview("Client Coordinator") {
    HostPreview.client(hasHost: true, pane: .mac)
}
#Preview("Client Managed Runner") {
    HostPreview.client(hasHost: true, pane: .managedMac(HostPreview.hostManagedMac.id))
}
#Preview("Client Coordinator Not Found") {
    HostPreview.client(hasHost: true, notFound: true)
}
#Preview("Client Without Macs") {
    HostPreview.client(hasHost: false)
}
#endif
