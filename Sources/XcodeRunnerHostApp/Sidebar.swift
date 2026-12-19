import AppKit

/// A pane that a window's sidebar lists.
struct SidebarRow: Equatable {
    enum Icon: Equatable {
        case symbol(String)
        /// An image in the app's resources that is drawn in the sidebar's color, as symbols are.
        case template(String)
    }

    /// The pane that the window shows while the row is selected.
    let pane: DashboardPane
    let title: String
    let icon: Icon
    var status: RunnerStatus?
}

/// Rows of a sidebar under one heading, or at its top without one.
struct SidebarGroup: Equatable {
    let title: String?
    let rows: [SidebarRow]

    @MainActor static func runners(
        name: String, activity: RunnerActivity, managed: any MacList, pane: (HostPane) -> DashboardPane,
        runner: (ListedMac) -> RunnerActivity
    ) -> [SidebarGroup] {
        let repositories = SidebarGroup(title: "Repositories", rows: [
            SidebarRow(pane: pane(.repositories(.privateRunners)), title: "Private", icon: .symbol("lock")),
            SidebarRow(pane: pane(.repositories(.publicRunners)), title: "Public", icon: .symbol("globe")),
        ])
        let overview = SidebarRow(pane: pane(.runners), title: "All Runners", icon: HostPane.runners.icon)
        let first = SidebarRow(pane: pane(.mac), title: name, icon: HostPane.mac.icon, status: activity.sidebarStatus)
        let runners = managed.listedMacs.map { mac in
            SidebarRow(pane: pane(.managedMac(mac.id)), title: mac.name, icon: HostPane.mac.icon,
                       status: runner(mac).sidebarStatus)
        }
        return [repositories, SidebarGroup(title: "Runners", rows: [overview, first] + runners)]
    }
}

/// The sidebar of a window: an outline of the panes that the window can show, under headings that stay at the top
/// while their rows scroll.
@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private final class Node: NSObject {
        let heading: String?
        var pane: DashboardPane? { row?.pane }
        var row: SidebarRow?
        let children: [Node]

        init(heading: String? = nil, row: SidebarRow? = nil, children: [Node] = []) {
            self.heading = heading
            self.row = row
            self.children = children
        }
    }

    private let model: DashboardWindowModel
    private let outline = NSOutlineView()
    private var observation: WindowObservation?
    private var shownGroups: [SidebarGroup]?
    private var shownPane: DashboardPane?
    private var nodes: [Node] = []
    /// Whether this controller changes the selection, which is then not the person's choice.
    private var isUpdating = false

    init(model: DashboardWindowModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Pane"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowHeight = 28
        outline.intercellSpacing = NSSize(width: 0, height: 2)
        outline.dataSource = self
        outline.delegate = self
        outline.setAccessibilityLabel("Sidebar")
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = outline
        view = scroll
        observeSidebar()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        observeSidebar()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        observation = nil
    }

    private func observeSidebar() {
        guard observation == nil else { return }
        observation = WindowObservation { [weak self] in self?.update() }
    }

    /// Lists the current rows and selects the shown pane's row, then waits for either to change.
    private func update() {
        let groups = model.sidebarGroups
        let selection = model.selectedPane
        isUpdating = true
        defer { isUpdating = false }
        if groups != shownGroups {
            show(groups)
            shownGroups = groups
        }
        if selection != shownPane {
            if let selection, let parent = nodes.first(where: { $0.children.contains { $0.pane == selection } }) {
                outline.expandItem(parent)
            }
            shownPane = selection
        }
        let row = (nodes + nodes.flatMap(\.children)).first { $0.pane == selection }.map(outline.row(forItem:)) ?? -1
        if row != outline.selectedRow {
            outline.selectRowIndexes(row < 0 ? [] : [row], byExtendingSelection: false)
        }
    }

    /// Lists `groups`. Rows whose panes stay keep their views and take the new words, so that a state that changes
    /// does not redraw the list.
    private func show(_ groups: [SidebarGroup]) {
        let rows = groups.flatMap(\.rows)
        let shownRows = shownGroups?.flatMap(\.rows) ?? []
        guard groups.map(\.title) == shownGroups?.map(\.title), groups.map(\.rows.count) == shownGroups?.map(\.rows.count),
              rows.map(\.pane) == shownRows.map(\.pane) else {
            nodes = groups.flatMap { group in
                let rows = group.rows.map { Node(row: $0) }
                return group.title.map { [Node(heading: $0, children: rows)] } ?? rows
            }
            outline.reloadData()
            outline.expandItem(nil, expandChildren: true)
            return
        }
        // The rows are in the nodes' order, because their panes are.
        for (node, row) in zip(nodes.flatMap { $0.row == nil ? $0.children : [$0] }, rows) {
            node.row = row
            // A row that is scrolled out of view has no cell, and gets its words when it is made.
            let index = outline.row(forItem: node)
            if index >= 0 { (outline.view(atColumn: 0, row: index, makeIfNecessary: false) as? SidebarCellView)?.show(row) }
        }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Node)?.children.count ?? nodes.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Node)?.children[index] ?? nodes[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node)?.children.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        guard let node = item as? Node else { return false }
        return node.heading != nil
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? Node)?.pane != nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        if let heading = node.heading {
            let identifier = NSUserInterfaceItemIdentifier("Heading")
            let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView ?? Self.makeHeadingCell()
            cell.identifier = identifier
            cell.textField?.stringValue = heading
            cell.setAccessibilityLabel(heading)
            return cell
        }
        guard let row = node.row else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("Row")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? SidebarCellView ?? SidebarCellView()
        cell.identifier = identifier
        cell.show(row)
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdating, let pane = (outline.item(atRow: outline.selectedRow) as? Node)?.pane else { return }
        model.select(pane)
    }

    private static func makeHeadingCell() -> NSTableCellView {
        let cell = NSTableCellView()
        let text = NSTextField(labelWithString: "")
        text.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        text.textColor = .secondaryLabelColor
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

@MainActor
private final class SidebarCellView: NSTableCellView {
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let warning = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // The table gives its image and text views the sidebar's colors, also in a selected row.
        imageView = icon
        textField = title
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 17, weight: .regular)
        icon.imageScaling = .scaleProportionallyDown
        title.lineBreakMode = .byTruncatingTail
        warning.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        warning.setContentHuggingPriority(.required, for: .horizontal)
        warning.setContentCompressionResistancePriority(.required, for: .horizontal)
        let content = NSStackView(views: [title])
        content.addView(warning, in: .trailing)
        content.spacing = 6
        for view in [icon, content] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(lessThanOrEqualToConstant: 24),
            icon.heightAnchor.constraint(lessThanOrEqualToConstant: 24),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 34),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ row: SidebarRow) {
        title.stringValue = row.title
        switch row.icon {
        case .symbol(let name): icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        case .template(let name):
            let image = Bundle.module.image(forResource: name)
            image?.isTemplate = true
            image?.size = NSSize(width: 18, height: 18)
            icon.image = image
        }
        warning.image = row.status.flatMap { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) }
        warning.contentTintColor = row.status?.color
        warning.isHidden = row.status == nil
        toolTip = row.status?.warning
        setAccessibilityLabel([row.title, row.status?.warning].compactMap { $0 }.joined(separator: ", "))
    }
}
