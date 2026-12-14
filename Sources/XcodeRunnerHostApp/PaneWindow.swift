import AppKit
import Observation
import SwiftUI

/// What a window of panes shows: the panes that its sidebar lists, the one that is selected, and the window's title.
@MainActor
protocol PaneWindowModel: AnyObject, Observable {
    var pairing: PairedMacs { get }
    /// The panes that the sidebar lists, under their headings.
    var sidebarGroups: [SidebarGroup] { get }
    /// The pane that the window shows.
    var selectedPane: AnyHashable? { get }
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

    /// Shows the selected pane and observes changes to its name and selection.
    private func update() {
        let (pane, title, hasNotice) = withObservationTracking {
            (windowModel.selectedPane, windowModel.title, windowModel.pairing.removalNotice != nil)
        } onChange: { [weak self] in
            Task { @MainActor in self?.update() }
        }
        if pane != shownPane {
            shownPane = pane
            let controller = makePaneViewController()
            detail.show(controller, pairing: windowModel.pairing)
            saving = (controller as? any SavingPaneViewController)?.saving
            updateSaveItemStyle()
        }
        detail.makeRoomForNotice(hasNotice)
        self.title = detailTitle ?? title
    }

    /// Tints the toolbar's Save while the shown pane has a value to save and shows Revert while it has edits, then
    /// waits for either to change.
    private func updateSaveItemStyle() {
        guard let saving else {
            saveItem.isHidden = true
            saveItem.style = .plain
            revertItem.isHidden = true
            return
        }
        let watched = ObjectIdentifier(saving)
        let (showsSave, canSave, canRevert) = withObservationTracking {
            (saving.showsSave, saving.canSave, saving.hasEdits && !saving.isSaving)
        } onChange: { [weak self] in
            Task { @MainActor in
                // A pane that was replaced since is no longer watched.
                if let self, self.saving.map(ObjectIdentifier.init) == watched { self.updateSaveItemStyle() }
            }
        }
        saveItem.isHidden = !showsSave
        saveItem.isEnabled = canSave
        saveItem.style = canSave ? .prominent : .plain
        revertItem.isHidden = !canRevert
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
        update()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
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
