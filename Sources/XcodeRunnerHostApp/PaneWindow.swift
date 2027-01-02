import AppKit
import Observation
import ObservationBridge
import SwiftUI
import XcodeRunnerGitHub

/// ObservationBridge delivers the initial pass inline and can deliver a pending change
/// after cancellation. Only the observation that still owns this callback may run it.
@MainActor
final class WindowObservation {
    private var token: PortableObservationTracking.Token?
    let update: @MainActor () -> Void

    init(_ update: @escaping @MainActor () -> Void) {
        self.update = update
        token = withPortableContinuousObservation { [weak self] _ in self?.update() }
    }
}

/// Each source has one reader. A new selection waits for the previous read to finish cancelling.
/// Refresh wakes a sleeping poll. Refreshes during a read trigger one more read as soon as it finishes.
@MainActor @Observable
final class RefreshTask {
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var delay: Task<Void, any Error>?
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var completions: [@MainActor () -> Void] = []
    private(set) var isRunning = false

    isolated deinit { stop() }

    func stop() {
        task?.cancel()
        delay?.cancel()
        isRunning = false
        let pending = completions
        completions.removeAll()
        for finish in pending { finish() }
    }

    func stopAndWait() async {
        stop()
        await task?.value
    }

    func start(_ read: @escaping @MainActor () async -> Void) {
        stop()
        isRunning = true
        task = Task { [weak self, previous = task] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await read()
            if !Task.isCancelled { self?.isRunning = false }
        }
    }

    func poll(every interval: Duration = PairedMacs.settingsInterval, _ read: @escaping @MainActor () async -> Void) {
        start { [weak self] in
            while !Task.isCancelled {
                self?.refreshPending = false
                let pending = self?.completions ?? []
                self?.completions.removeAll()
                await read()
                for finish in pending { finish() }
                guard !Task.isCancelled, self != nil else { return }
                if self?.refreshPending == true { continue }
                let delay = Task { try await Task.sleep(for: interval) }
                self?.delay = delay
                _ = await delay.result
                self?.delay = nil
            }
        }
    }

    func refresh(completion: (@MainActor () -> Void)? = nil) {
        if let completion {
            guard isRunning else { completion(); return }
            completions.append(completion)
        }
        if let delay { delay.cancel() }
        else { refreshPending = true }
    }
}

/// The settings models stay with their window, even when AppKit detaches their views.
@MainActor @Observable
final class WindowPanes {
    let id = UUID()
    let environments: OverviewModel
    let swiftBuild: SwiftBuildModel
    let idleJobs: IdleJobsModel
    let github: OverviewModel
    let mac: MacPaneModel
    let coordinator: CoordinatorSource
    var localRunner: UUID?
    var visibleRunnerCards: [HostPane] = []
    private let localPane: MacPaneModel?
    private let selectPage: @MainActor (ClientPage) -> Void
    @ObservationIgnored private var repositories: [RepositoryScope: OverviewModel] = [:]
    @ObservationIgnored private var runners: [UUID: MacPaneModel] = [:]
    @ObservationIgnored private var activity: [MacPaneModel] = []
    @ObservationIgnored private var repositoryLogin: String?
    @ObservationIgnored private var repositoryScope: RepositoryScope?
    private var needsRepositoryRefresh = false
    private let repositoryRead = RefreshTask()
    private let rotation = RefreshTask()
    @ObservationIgnored private var selectedRunner: (id: UUID, updates: RefreshTask)?
    @ObservationIgnored private var reads: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextRunner = 0

    /// A slot sample omits storage warnings, configuration and connection status.
    /// A slow background read must not set the pace of the selected runner.
    func startRotation() {
        let managed = coordinator.managedMacs
        rotation.poll { [weak self] in
            guard let self else { return }
            let others = managed.listedMacs.filter {
                $0.id != localRunner && $0.id != selectedRunner?.id && managed.settings(of: $0.id)?.publicVM == nil
            }
            guard !others.isEmpty else { return }
            nextRunner %= others.count
            let id = others[nextRunner].id
            nextRunner += 1
            await readRunner(id, in: managed)
        }
    }

    func refreshRunners() {
        rotation.refresh()
        selectedRunner?.updates.refresh()
    }

    /// A runner can move between the rotation and its own pane during a read.
    private func readRunner(_ id: UUID, in managed: any MacList) async {
        if let read = reads[id] { return await read.value }
        let read = Task {
            defer { if !Task.isCancelled { reads[id] = nil } }
            await managed.refresh(id)
        }
        reads[id] = read
        await read.value
    }

    init(coordinator: CoordinatorSource, localPane: MacPaneModel?, localRunner: UUID?,
         select: @escaping @MainActor (ClientPage) -> Void) {
        self.coordinator = coordinator
        self.localRunner = localRunner
        self.localPane = localPane
        selectPage = select
        mac = coordinator.macPane(local: localPane) { select(.runs) }
        github = OverviewModel(coordinator: coordinator, pane: .github)
        environments = OverviewModel(coordinator: coordinator, pane: .buildSettings)
        swiftBuild = SwiftBuildModel(coordinator: coordinator)
        idleJobs = IdleJobsModel(coordinator: coordinator)
        environments.windowPanes = self
    }

    func open(_ pane: HostPane) {
        selectPage(.settings(pane))
    }

    var repositoryScopes: [RepositoryScope] {
        var scopes: [RepositoryScope] = [.privateRunners, .publicRunners]
        if coordinator.github?.hasOtherRepositories == true { scopes.append(.other) }
        return scopes
    }

    func contains(_ page: ClientPage) -> Bool {
        switch page {
        case .settings(.managedMac(let id)): coordinator.managedMacs.listedMacs.contains { $0.id == id }
        case .settings(.repositories(.other)): coordinator.github?.hasOtherRepositories == true
        default: true
        }
    }

    func repositories(_ scope: RepositoryScope) -> OverviewModel {
        if let model = repositories[scope] { return model }
        let model = OverviewModel(coordinator: coordinator, pane: .repositories(scope))
        repositories[scope] = model
        return model
    }

    func updateRepositoryAccount() {
        let login = coordinator.github?.accountLogin
        guard login != repositoryLogin else { return }
        repositoryLogin = login
        environments.selectedRepositoryID = nil
        for model in repositories.values {
            model.query = ""
            model.owner = ""
        }
    }

    func refresh(_ pane: HostPane?) {
        switch pane {
        case .repositories(let scope):
            needsRepositoryRefresh = true
            updateRepositoryDetail(scope, refresh: true)
        case .idleJobs: idleJobs.refresh()
        case .buildSettings, .swiftBuild:
            coordinator.localSettings?.refreshJobOptions()
        case .releaseKeys:
            environments.updateEnvironment(repositoryVisible: false, releaseKeysVisible: true, refresh: true)
        default: break
        }
    }

    private func updateRepositoryDetail(_ scope: RepositoryScope, refresh: Bool = false) {
        let candidates = repositories(scope).repositoryRows
        if !candidates.isEmpty, !candidates.contains(where: { $0.id == environments.selectedRepositoryID }) {
            let selected = coordinator.github?.savedRepositoryIDs ?? []
            environments.selectedRepositoryID = (candidates.first { selected.contains($0.id) } ?? candidates.first)?.id
        }
        environments.updateEnvironment(repositoryVisible: !candidates.isEmpty, refresh: refresh)
    }

    private func updateRepositories(_ pane: HostPane?) {
        guard case .repositories(let scope) = pane else {
            repositoryScope = nil
            needsRepositoryRefresh = false
            return
        }
        if repositoryScope != scope {
            repositoryScope = scope
            needsRepositoryRefresh = true
        }
        // A save or registration can temporarily block a read. Keep one refresh pending.
        guard coordinator.canAdminister, needsRepositoryRefresh, !repositoryRead.isRunning, coordinator.connection == nil,
              let github = coordinator.github, github.coordinatorName == nil, github.canReloadRepositories,
              !coordinator.isWaitingForGitHub else { return }
        needsRepositoryRefresh = false
        repositoryRead.start { [coordinator] in await coordinator.reloadRepositories() }
    }

    func runner(_ id: UUID) -> MacPaneModel {
        if id == localRunner, let localPane { return localPane }
        if let model = runners[id] { return model }
        let model = coordinator.runnerPane(id, select: selectPage)
        runners[id] = model
        return model
    }

    func select(_ pane: HostPane?) {
        let managed = coordinator.managedMacs
        let ids = Set(managed.listedMacs.map(\.id))
        for id in reads.keys where !ids.contains(id) { reads.removeValue(forKey: id)?.cancel() }
        if case .managedMac(let id) = pane, id != localRunner, ids.contains(id), managed.settings(of: id)?.publicVM == nil {
            if selectedRunner?.id != id {
                let updates = RefreshTask()
                selectedRunner = (id, updates)
                updates.poll { [weak self] in await self?.readRunner(id, in: managed) }
            }
        } else {
            selectedRunner = nil
        }
        runners = runners.filter { ids.contains($0.key) }
        let visible = pane == .runners ? visibleRunnerCards : []
        watchActivity(visible.compactMap { item in
            switch item {
            case .mac: mac
            case .managedMac(let id) where ids.contains(id): runner(id)
            default: nil
            }
        })
        updateRepositories(pane)
        if case .repositories(let scope) = pane {
            updateRepositoryDetail(scope)
        } else {
            environments.updateEnvironment(repositoryVisible: false, releaseKeysVisible: pane == .releaseKeys)
        }
    }

    private func watchActivity(_ selected: [MacPaneModel]) {
        for model in activity where !selected.contains(where: { $0 === model }) { model.stopActivity() }
        for model in selected where !activity.contains(where: { $0 === model }) { model.startActivity() }
        activity = selected
    }

    func stop() {
        rotation.stop()
        selectedRunner = nil
        for read in reads.values { read.cancel() }
        reads.removeAll()
        updateRepositories(nil)
        environments.updateEnvironment(repositoryVisible: false)
        watchActivity([])
    }
}

/// What a pane saves when the person chooses Save in the window's toolbar: the values that were edited in it.
@MainActor
protocol PaneSaving: AnyObject, Observable {
    var showsSave: Bool { get }
    /// Whether the pane has a value to save now: an edited one, or one whose last save failed.
    var canSave: Bool { get }
    /// Completed and total writes for the current save, or nil while idle.
    var saveProgress: (completed: Int, total: Int)? { get }
    /// Whether a value in the pane differs from the saved one.
    var hasEdits: Bool { get }
    /// Shows the saved values again in place of the edited ones.
    func revert()
    /// Saves those values. Each value that could not be saved shows why in the pane.
    func save()
}

extension PaneSaving {
    var showsSave: Bool { true }
    var isSaving: Bool { saveProgress != nil }
}

private struct SaveProgress: View {
    let saving: (any PaneSaving)?

    var body: some View {
        if let saving, saving.showsSave, let progress = saving.saveProgress {
            ProgressView(value: progress.total > 1 ? Double(progress.completed) : nil, total: Double(progress.total))
                .progressViewStyle(.linear)
                .controlSize(.mini)
                .accessibilityLabel("Saving")
        }
    }
}

struct StatusDetails: View {
    let title: String
    let messages: [String]
    @State private var showing = false

    var body: some View {
        let text = Text(messages.joined(separator: "\n\n"))
            .font(.body).foregroundStyle(.primary).lineLimit(nil).textSelection(.enabled)
        Button(title) { showing.toggle() }
            .lineLimit(1)
            .buttonStyle(.link)
            .help(messages.joined(separator: "\n"))
            .popover(isPresented: $showing) {
                ViewThatFits(in: .vertical) {
                    text.fixedSize(horizontal: false, vertical: true)
                    ScrollView { text }
                }
                .frame(width: 320).frame(maxHeight: 220)
                .padding()
            }
    }
}

private struct WindowStatus: View {
    let model: ClientWindowModel

    var body: some View {
        let pairing = model.noticePairing
        let removal = pairing.removalNotice
        let issues = model.issues
        VStack(alignment: .leading, spacing: 4) {
            messages(pairing, removal: removal, issues: issues)
            connection
        }
    }

    private func messages(_ pairing: PairedMacs, removal: String?, issues: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if removal == nil, let waiting = model.coordinator?.waitingForGroup, issues == [waiting] {
                Text(waiting).lineLimit(3).foregroundStyle(.secondary).help(waiting)
            } else if let message = removal ?? issues.first {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    let title = if removal != nil { "Check disconnection" }
                        else if model.connectionFailure != nil { "Coordinator unavailable" }
                        else { message }
                    StatusDetails(title: title, messages: [removal].compactMap { $0 } + issues)
                }
                HStack {
                    if removal == nil, let date = model.lastUpdate {
                        Text("As of \(date.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                            .help(date.formatted())
                    }
                    Spacer(minLength: 0)
                    if removal != nil {
                        Button("Dismiss") { pairing.dismissRemovalNotice() }
                    } else {
                        Button("Try Again") { model.refresh() }
                    }
                }
            }
        }
        .lineLimit(1).controlSize(.small).font(.callout)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var connection: some View {
        if let coordinator = model.coordinator {
            Divider()
            Button(action: model.showSettings) {
                HStack(spacing: 9) {
                    Image(systemName: "circle.fill")
                        .font(.caption2)
                        .foregroundStyle(model.connectionFailure != nil ? Color.orange : model.waitingForCoordinator ? .gray : .green)
                    VStack(alignment: .leading) {
                        Text(coordinator.name).fontWeight(.medium)
                        ViewThatFits(in: .horizontal) {
                            Text(coordinator.accessReport.map { "Coordinator · " + $0.access.title } ?? "Coordinator")
                                .fixedSize()
                            Text(coordinator.accessReport?.access.title ?? "Coordinator")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "gearshape").foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("Settings…")
            .padding(.vertical, 8)
        }
    }
}

/// A pane's view controller whose pane has values to save.
@MainActor
protocol SavingPaneViewController: NSViewController {
    var saving: any PaneSaving { get }
}

/// The detail side of a window: the view controller of the pane that is selected in the sidebar.
@MainActor
final class PaneContainerViewController: NSViewController {
    private let status = NSHostingView(rootView: SaveProgress(saving: nil))

    override func loadView() {
        view = NSView()
        status.sizingOptions = [.intrinsicContentSize]
        status.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(status)
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            status.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        ])
    }

    /// Shows a pane in place of the one shown before, with the progress of its saves under the toolbar.
    func show(_ pane: NSViewController, saving: (any PaneSaving)?) {
        status.rootView = SaveProgress(saving: saving)
        guard children.first !== pane else { return }
        for child in children {
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        addChild(pane)
        pane.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane.view, positioned: .below, relativeTo: status)
        NSLayoutConstraint.activate([
            pane.view.topAnchor.constraint(equalTo: view.topAnchor),
            pane.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pane.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pane.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }
}

/// A window's content: a sidebar of panes beside the selected pane. It gives its window the toolbar that hides the
/// sidebar, so that every window that shows it has one, a preview's window included.
///
/// A subclass makes the view controllers of its window's panes and pairs with Macs.
@MainActor
class PaneSplitViewController: NSSplitViewController, NSToolbarDelegate, NSMenuItemValidation {
    let model: ClientWindowModel
    private let detail = PaneContainerViewController()
    /// The pane that `detail` shows. Nothing is shown before the view loads.
    private var shownPane: ClientPane??
    private var controllers: [ClientPane: (detail: NSViewController, list: NSSplitViewItem?)] = [:]
    private var listItem: NSSplitViewItem?
    private let status = NSSplitViewItemAccessoryViewController()
    private lazy var showIssue: NSToolbarItem = {
        let item = NSToolbarItem(itemIdentifier: .init("show-window-status"))
        item.label = "Show Issue in Sidebar"
        item.visibilityPriority = .high
        item.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: item.label)
        item.target = self
        item.action = #selector(toggleSidebar)
        item.autovalidates = false
        item.isBordered = true
        return item
    }()
    private let listSeparator = NSToolbarItem.Identifier("list-tracking-separator")
    private var sidebarObservation: NSKeyValueObservation?
    private var paneObservation: WindowObservation?
    private var saveObservation: WindowObservation?
    /// What the toolbar's Save button saves: the shown pane's values, when it has any.
    private var saving: (any PaneSaving)?
    private let saveItem = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier("save-pane"))
    /// Drops the shown pane's edits. The toolbar shows it only while the pane has any.
    private let revertItem = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier("revert"))

    init(model: ClientWindowModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: SidebarViewController(model: model))
        sidebarItem.minimumThickness = 196
        sidebarItem.canCollapseFromWindowResize = true
        sidebarItem.maximumThickness = 320
        sidebarItem.preferredThicknessFraction = 0.18
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 300
        let accessory = NSHostingView(rootView: WindowStatus(model: model))
        accessory.sizingOptions = [.intrinsicContentSize]
        status.view = accessory
        sidebarItem.addBottomAlignedAccessoryViewController(status)
        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)
        sidebarObservation = sidebarItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.updateSidebarItems() }
        }
    }

    required init?(coder: NSCoder) { nil }

    /// Makes the view controller of the pane that the window's model has selected.
    func makePaneViewController() -> NSViewController { NSViewController() }

    func makeListViewController() -> NSViewController? { nil }

    var navigationItems: [NSToolbarItem] { [] }
    var listItems: [NSToolbarItem] { [] }
    var actionItems: [NSToolbarItem] { [] }

    func didSelect(_ controller: NSViewController) {}

    func selectedPage(in controller: NSViewController) -> NSViewController { controller }

    func cachedDetail(for pane: ClientPane, make: () -> NSViewController) -> NSViewController {
        if let cached = controllers[pane] { return cached.detail }
        let controller = make()
        controllers[pane] = (controller, nil)
        return controller
    }

    private func update() {
        let pane = model.selectedPane
        for id in controllers.keys where !model.containsPane(id) { controllers[id] = nil }
        if pane != shownPane {
            let wasWelcome = shownPane == .some(nil)
            shownPane = pane
            if pane == nil || wasWelcome { splitViewItems[0].isCollapsed = pane == nil }
            let key = model.selectedSidebarPane
            let pair = key.flatMap { controllers[$0] } ?? (detail: makePaneViewController(), list: makeListItem())
            if let key { controllers[key] = pair }
            listItem = pair.list
            saving = (selectedPage(in: pair.detail) as? any SavingPaneViewController)?.saving
            detail.show(pair.detail, saving: saving)
            saveObservation = nil
            didSelect(pair.detail)
        }
        if saveObservation == nil {
            saveObservation = WindowObservation { [weak self] in self?.updateSaveItemStyle() }
        }
        let hidden = model.noticePairing.removalNotice == nil && model.issues.isEmpty
        status.isHidden = model.coordinator == nil && hidden
        updateSidebarItems()
        title = model.title
    }

    private func makeListItem() -> NSSplitViewItem? {
        guard let controller = makeListViewController() else { return nil }
        let item = NSSplitViewItem(contentListWithViewController: controller)
        item.minimumThickness = 262
        item.maximumThickness = 460
        item.preferredThicknessFraction = 0.26
        return item
    }

    private func updateSidebarItems() {
        // When the sidebar is closed the window controls share the list's toolbar section.
        let collapsed = splitViewItems[0].isCollapsed
        let hideTitle = model.showingRunnerList || (splitViewItems.count == 3 && collapsed)
        viewIfLoaded?.window?.titleVisibility = hideTitle ? .hidden : .visible
        showIssue.isHidden = !collapsed || (model.noticePairing.removalNotice == nil && model.issues.isEmpty)
        showIssue.toolTip = model.noticePairing.removalNotice ?? model.issues.first
    }

    // Keep the toolbar toggle usable if the user explicitly reveals the sidebar in a compact window.
    private var compactColumns = false
    private var restoreSidebar = false

    override func viewDidLayout() {
        super.viewDidLayout()
        guard let sidebar = splitViewItems.first, splitView.bounds.width > 0 else { return }
        let listWidth = splitViewItems.count == 3 ? splitViewItems[1].minimumThickness : 0
        let minimum = sidebar.minimumThickness + listWidth + 420 + splitView.dividerThickness * 2
        let compact = listWidth > 0 && splitView.bounds.width < minimum
        guard compact != compactColumns else { return }
        compactColumns = compact
        if compact {
            restoreSidebar = !sidebar.isCollapsed
            sidebar.isCollapsed = true
        } else if restoreSidebar {
            restoreSidebar = false
            if model.selectedPane != nil { sidebar.isCollapsed = false }
        }
    }

    func updateColumns(showList: Bool) {
        let list = showList ? listItem : nil
        let current = splitViewItems.count == 3 ? splitViewItems[1] : nil
        guard current !== list else { return }
        // Two- and three-column layouts have different sets of dividers.
        let sidebar = splitViewItems[0]
        let collapsed = sidebar.isCollapsed
        let width = sidebar.viewController.viewIfLoaded?.frame.width
        splitView.autosaveName = nil
        if let current {
            view.window?.toolbar?.removeItem(identifier: listSeparator)
            removeSplitViewItem(current)
        }
        if let list { insertSplitViewItem(list, at: 1) }
        splitView.autosaveName = model.autosaveName + (list == nil ? "" : "Columns")
        guard let window = view.window else { return }
        // Keep the visible sidebar when changing layouts, including after a user resize.
        sidebar.isCollapsed = collapsed || compactColumns && list != nil
        if !sidebar.isCollapsed, let width, width > 0 {
            splitView.layoutSubtreeIfNeeded()
            splitView.setPosition(width, ofDividerAt: 0)
        }
        updateSidebarItems()
        if let toolbar = window.toolbar {
            let identifiers = toolbarDefaultItemIdentifiers(toolbar)
            if identifiers != toolbar.itemIdentifiers { toolbar.itemIdentifiers = identifiers }
        }
    }

    private func updateSaveItemStyle() {
        let showsSave = saving?.showsSave == true
        let canSave = showsSave && saving?.canSave == true
        saveItem.isHidden = !showsSave
        saveItem.isEnabled = canSave
        saveItem.style = canSave ? .prominent : .plain
        revertItem.isHidden = !showsSave || saving?.hasEdits != true || saving?.isSaving == true
    }

    static func saveCommand() -> NSMenuItem { .init(title: "Save", action: #selector(savePane), keyEquivalent: "s") }
    static func sidebarCommand() -> NSMenuItem {
        let item = NSMenuItem(title: "Show Sidebar", action: #selector(toggleSidebar), keyEquivalent: "s")
        item.keyEquivalentModifierMask = [.command, .control]
        return item
    }

    var windowCommands: [NSMenuItem] { [Self.saveCommand(), Self.sidebarCommand()] }

    fileprivate lazy var shortcuts: NSMenu = {
        let menu = NSMenu()
        for command in windowCommands {
            command.target = self
            menu.addItem(command)
        }
        menu.addItem(hostQuitCommand())
        return menu
    }()

    /// Saves the shown pane's edited values, for the File menu's Save command.
    @objc func savePane(_ sender: Any?) { saving?.save() }

    @objc private func revertPane(_ sender: Any?) {
        guard let saving, !saving.isSaving else { return }
        saving.revert()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(savePane) ? saving?.canSave == true : true
    }

    /// Whether the sheet that pairs with a Mac is open. One sheet pairs at a time.
    var isAddingMac: Bool { presentedViewControllers?.contains { $0 is AddMacViewController } == true }

    /// Opens the sheet that pairs with a Mac for `macs`.
    ///
    /// - Parameter paired: Called with the Mac after the sheet closed, unless the person cancelled.
    func presentAddMacSheet(for macs: any MacList, paired: @escaping @MainActor (ListedMac) -> Void) {
        let model = AddMacModel(macs: macs, thisMac: macs.role == .coordinator ? self.model.login?.setup : nil)
        let sheet = AddMacViewController(model: model)
        model.onFinish = { [weak self, weak sheet] mac in
            if let sheet { self?.dismiss(sheet) }
            if let mac { paired(mac) }
        }
        presentAsSheet(sheet)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The size of a window that opens for the first time, and of a preview's window. A preferred content size
        // would keep the window at that size.
        view.setFrameSize(NSSize(width: 1176, height: 736))
        splitView.autosaveName = model.autosaveName
        observePane()
    }

    private func observePane() {
        guard paneObservation == nil else { return }
        paneObservation = WindowObservation { [weak self] in self?.update() }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        paneObservation = nil
        saveObservation = nil
        model.stop()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        model.start()
        observePane()
        guard let window = view.window, window.toolbar?.delegate !== self else { return }
        let toolbar = NSToolbar(identifier: model.autosaveName)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.styleMask.insert(.fullSizeContentView)
        window.toolbarStyle = .unified
        window.toolbar = toolbar
        updateSidebarItems()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var items: [NSToolbarItem.Identifier] = [.toggleSidebar, .sidebarTrackingSeparator]
        if splitViewItems.count == 3 {
            items += [.flexibleSpace] + listItems.map(\.itemIdentifier) + [listSeparator]
        }
        items += navigationItems.map(\.itemIdentifier)
        return items + [.flexibleSpace, showIssue.itemIdentifier] + actionItems.map(\.itemIdentifier)
            + [revertItem.itemIdentifier, saveItem.itemIdentifier]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        if itemIdentifier == showIssue.itemIdentifier { return showIssue }
        if itemIdentifier == listSeparator {
            return NSTrackingSeparatorToolbarItem(identifier: itemIdentifier, splitView: splitView, dividerIndex: 1)
        }
        if itemIdentifier == revertItem.itemIdentifier {
            revertItem.label = "Revert"
            revertItem.title = "Revert"
            revertItem.toolTip = "Show the saved values again"
            revertItem.isBordered = true
            // The shown pane shows and hides the item. Validation would ask the responder chain.
            revertItem.autovalidates = false
            revertItem.target = self
            revertItem.action = #selector(revertPane)
            return revertItem
        }
        guard itemIdentifier == saveItem.itemIdentifier else {
            return (navigationItems + listItems + actionItems).first { $0.itemIdentifier == itemIdentifier }
        }
        saveItem.label = "Save"
        saveItem.title = "Save"
        saveItem.toolTip = "Save the changes in this pane"
        saveItem.isBordered = true
        saveItem.autovalidates = false
        saveItem.target = self
        saveItem.action = #selector(savePane)
        return saveItem
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
}

/// The service runs as a menu bar accessory, so its windows have no main menu to dispatch shortcuts.
private final class PaneWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if NSApp.activationPolicy() == .accessory, let content = contentViewController as? PaneSplitViewController,
           content.shortcuts.performKeyEquivalent(with: event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Creates a window for panes, which keeps its frame under `autosaveName`.
@MainActor
func makePaneWindowController(content: PaneSplitViewController, autosaveName: String) -> NSWindowController {
    let window = PaneWindow(contentViewController: content)
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    window.isReleasedWhenClosed = false
    window.tabbingMode = .disallowed
    window.contentMinSize = NSSize(width: 760, height: 420)
    window.center()
    window.setFrameAutosaveName(autosaveName)
    return NSWindowController(window: window)
}
