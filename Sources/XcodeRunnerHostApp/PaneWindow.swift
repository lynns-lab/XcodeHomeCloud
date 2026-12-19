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
    private(set) var isRunning = false

    isolated deinit { stop() }

    func stop() {
        task?.cancel()
        delay?.cancel()
        isRunning = false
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
                await read()
                guard !Task.isCancelled, self != nil else { return }
                if self?.refreshPending == true { continue }
                let delay = Task { try await Task.sleep(for: interval) }
                self?.delay = delay
                _ = await delay.result
                self?.delay = nil
            }
        }
    }

    func refresh() {
        if let delay { delay.cancel() }
        else { refreshPending = true }
    }
}

/// The settings models stay with their window, even when AppKit detaches their views.
@MainActor
final class WindowPanes {
    let environments: OverviewModel
    let overview: OverviewModel
    let mac: MacPaneModel
    private let makeOverview: (RepositoryScope) -> OverviewModel
    private let makeRunner: (UUID) -> MacPaneModel
    private var repositories: [RepositoryScope: OverviewModel] = [:]
    private var runners: [UUID: MacPaneModel] = [:]
    private var activity: MacPaneModel?
    private let rotation = RefreshTask()
    private var selectedRunner: (id: UUID, updates: RefreshTask)?
    private var reads: [UUID: Task<Void, Never>] = [:]
    private var nextRunner = 0

    /// A slot sample omits storage warnings, configuration and connection status.
    /// A slow background read must not set the pace of the selected runner.
    func startRotation(in managed: any MacList) {
        rotation.poll { [weak self] in
            guard let self else { return }
            let others = managed.listedMacs.filter {
                $0.id != selectedRunner?.id && managed.settings(of: $0.id)?.publicVM == nil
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

    init(mac: MacPaneModel, overview: OverviewModel, makeOverview: @escaping (RepositoryScope) -> OverviewModel,
         makeRunner: @escaping (UUID) -> MacPaneModel) {
        self.mac = mac
        self.overview = overview
        self.makeOverview = makeOverview
        self.makeRunner = makeRunner
        environments = makeOverview(.other)
        environments.editsEnvironment = true
    }

    func repositories(_ scope: RepositoryScope) -> OverviewModel {
        if let model = repositories[scope] { return model }
        let model = makeOverview(scope)
        repositories[scope] = model
        return model
    }

    func runner(_ id: UUID) -> MacPaneModel {
        if let model = runners[id] { return model }
        let model = makeRunner(id)
        runners[id] = model
        return model
    }

    func select(_ pane: HostPane?, managed: any MacList) {
        let ids = Set(managed.listedMacs.map(\.id))
        for id in reads.keys where !ids.contains(id) { reads.removeValue(forKey: id)?.cancel() }
        if case .managedMac(let id) = pane, ids.contains(id), managed.settings(of: id)?.publicVM == nil {
            if selectedRunner?.id != id {
                let updates = RefreshTask()
                selectedRunner = (id, updates)
                updates.poll { [weak self] in await self?.readRunner(id, in: managed) }
            }
        } else {
            selectedRunner = nil
        }
        runners = runners.filter { ids.contains($0.key) }
        let selected: MacPaneModel? = switch pane {
        case .mac: mac
        case .managedMac(let id) where ids.contains(id): runner(id)
        default: nil
        }
        environments.updateEnvironment(visible: pane == .environments)
        guard selected !== activity else { return }
        activity?.stopActivity()
        activity = selected
        selected?.startActivity()
    }

    func stop() {
        rotation.stop()
        selectedRunner = nil
        for read in reads.values { read.cancel() }
        reads.removeAll()
        environments.updateEnvironment(visible: false)
        activity?.stopActivity()
        activity = nil
    }
}

/// What a window of panes shows: the panes that its sidebar lists, the one that is selected, and the window's title.
@MainActor
protocol PaneWindowModel: AnyObject, Observable {
    func start()
    func stop()
    var pairing: PairedMacs { get }
    /// The panes that the sidebar lists, under their headings.
    var sidebarGroups: [SidebarGroup] { get }
    /// The pane that the window shows.
    var selectedPane: AnyHashable? { get }
    func containsPane(_ pane: AnyHashable) -> Bool
    /// Shows the pane of the row that the person selected.
    func select(_ pane: AnyHashable)
    /// The name of the shown pane, which names the window.
    var title: String { get }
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

private struct PaneStatus: View {
    let saving: (any PaneSaving)?
    let pairing: PairedMacs?

    var body: some View {
        VStack(spacing: 0) {
            if let progress = saving?.saveProgress {
                ProgressView(value: progress.total > 1 ? Double(progress.completed) : nil, total: Double(progress.total))
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .accessibilityLabel("Saving")
            }
            if let pairing, let notice = pairing.removalNotice {
                HStack {
                    ErrorText(notice)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss") { pairing.dismissRemovalNotice() }
                }
                .padding()
            }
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
    private let status = NSHostingView(rootView: PaneStatus(saving: nil, pairing: nil))
    private var paneTop: NSLayoutConstraint?
    private var showsNotice = false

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
    func show(_ pane: NSViewController, pairing: PairedMacs) {
        status.rootView = PaneStatus(saving: (pane as? any SavingPaneViewController)?.saving, pairing: pairing)
        paneTop?.isActive = false
        for child in children {
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        addChild(pane)
        pane.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane.view, positioned: .below, relativeTo: status)
        NSLayoutConstraint.activate([
            pane.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pane.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pane.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    func makeRoomForNotice(_ visible: Bool) {
        guard paneTop?.isActive != true || visible != showsNotice else { return }
        showsNotice = visible
        paneTop?.isActive = false
        paneTop = children.first?.view.topAnchor.constraint(equalTo: visible ? status.bottomAnchor : view.topAnchor)
        paneTop?.isActive = true
    }
}

/// A window's content: a sidebar of panes beside the selected pane. It gives its window the toolbar that hides the
/// sidebar, so that every window that shows it has one, a preview's window included.
///
/// A subclass makes the view controllers of its window's panes and pairs with Macs.
@MainActor
class PaneSplitViewController: NSSplitViewController, NSToolbarDelegate, NSMenuItemValidation {
    private let windowModel: any PaneWindowModel
    private let detail = PaneContainerViewController()
    private let autosaveName: String
    /// The pane that `detail` shows. Nothing is shown before the view loads.
    private var shownPane: AnyHashable??
    private var controllers: [AnyHashable: NSViewController] = [:]
    private var paneObservation: WindowObservation?
    private var saveObservation: WindowObservation?
    /// What the toolbar's Save button saves: the shown pane's values, when it has any.
    private var saving: (any PaneSaving)?
    private let saveItem = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier("save-pane"))
    /// Drops the shown pane's edits. The toolbar shows it only while the pane has any.
    private let revertItem = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier("revert"))

    /// - Parameter autosaveName: Names the saved sidebar width and the toolbar.
    init(model: any PaneWindowModel, autosaveName: String) {
        windowModel = model
        self.autosaveName = autosaveName
        super.init(nibName: nil, bundle: nil)
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: SidebarViewController(model: model))
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 320
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 560
        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)
    }

    required init?(coder: NSCoder) { nil }

    /// Makes the view controller of the pane that the window's model has selected.
    func makePaneViewController() -> NSViewController { NSViewController() }

    var detailTitle: String? { nil }
    var navigationItems: [NSToolbarItem] { [] }
    var actionItems: [NSToolbarItem] { [] }

    func didSelect(_ controller: NSViewController) {}

    private func update() {
        let pane = windowModel.selectedPane
        for id in controllers.keys where !windowModel.containsPane(id) { controllers[id] = nil }
        if pane != shownPane {
            shownPane = pane
            let controller = pane.flatMap { controllers[$0] } ?? makePaneViewController()
            if let pane { controllers[pane] = controller }
            detail.show(controller, pairing: windowModel.pairing)
            saving = (controller as? any SavingPaneViewController)?.saving
            saveObservation = nil
            didSelect(controller)
        }
        if saveObservation == nil {
            saveObservation = WindowObservation { [weak self] in self?.updateSaveItemStyle() }
        }
        detail.makeRoomForNotice(windowModel.pairing.removalNotice != nil)
        title = detailTitle ?? windowModel.title
    }

    private func updateSaveItemStyle() {
        let canSave = saving?.canSave == true
        saveItem.isHidden = saving?.showsSave != true
        saveItem.isEnabled = canSave
        saveItem.style = canSave ? .prominent : .plain
        revertItem.isHidden = saving?.hasEdits != true || saving?.isSaving == true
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
        let model = AddMacModel(macs: macs, thisMac: .forSheet(role: macs.role))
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
        view.setFrameSize(NSSize(width: 760, height: 620))
        splitView.autosaveName = autosaveName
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
        windowModel.stop()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        windowModel.start()
        observePane()
        guard let window = view.window, window.toolbar?.delegate !== self else { return }
        let toolbar = NSToolbar(identifier: autosaveName)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.styleMask.insert(.fullSizeContentView)
        window.toolbarStyle = .unified
        window.toolbar = toolbar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator] + navigationItems.map(\.itemIdentifier)
            + [.flexibleSpace] + actionItems.map(\.itemIdentifier) + [revertItem.itemIdentifier, saveItem.itemIdentifier]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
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
            return (navigationItems + actionItems).first { $0.itemIdentifier == itemIdentifier }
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

/// The host runs as a menu bar accessory, so its windows have no main menu to dispatch shortcuts.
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
