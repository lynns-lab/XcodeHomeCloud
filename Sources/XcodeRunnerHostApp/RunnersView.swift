import ComputeKit
import SwiftUI
import XcodeRunnerKit
import XcodeRunnerHostProtocol

struct RunnersView: View {
    let model: ClientWindowModel
    let panes: WindowPanes
    private var coordinator: CoordinatorSource { panes.coordinator }
    private let cardSpacing: CGFloat = 14

    var body: some View {
        let runners = model.runnerCards(for: coordinator)
        if let runners {
            let query = model.runnerQuery
            let visible = runners.filter { query.isEmpty || $0.mac.name.localizedStandardContains(query) }
            let access = coordinator.accessReport
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 400), spacing: cardSpacing, alignment: .top)], spacing: cardSpacing) {
                    ForEach(visible) { runner in
                        RunnerCard(runner: runner, pane: runner.mac.id.map(panes.runner) ?? panes.mac,
                                   access: runner.access(in: access, coordinator: coordinator)) {
                            model.pane = .settings(runner.id)
                        }
                    }
                }
                .scrollTargetLayout()
                .background {
                    if #available(macOS 27, *) { RunnerRefresh(model: model) }
                }
            }
            .contentMargins(cardSpacing, for: .scrollContent)
            .onScrollTargetVisibilityChange(idType: HostPane.self, threshold: 0.01) { panes.visibleRunnerCards = $0 }
            .scrollBounceBehavior(.always, axes: .vertical)
            .overlay { if visible.isEmpty { ContentUnavailableView.search(text: query) } }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                let warnings = model.runnerRows.filter { $0.status != nil }
                if !warnings.isEmpty {
                    DisclosureGroup("Needs attention (\(warnings.count))") {
                        ScrollView {
                            ForEach(warnings, id: \.pane) { entry in
                                LabeledContent {
                                    Button("View Runner") { model.select(entry.pane) }
                                } label: {
                                    Text(entry.title)
                                    if let reason = entry.status?.warning { Text(reason) }
                                }
                            }
                        }
                        .frame(maxHeight: 112)
                    }
                    .padding()
                    .background(.bar)
                }
            }
        } else if model.waitingForCoordinator {
            ContentUnavailableView("Waiting for \(coordinator.name)", systemImage: "network")
        } else if model.loadingInventory {
            ProgressView("Reading runner capacity…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                ContentUnavailableView("Runner status unavailable", systemImage: "network.slash",
                    description: Text("Check the coordinator connection and refresh."))
                List(model.runnerRows, id: \.pane) { entry in
                    Button(entry.title) { model.select(entry.pane) }
                }
                .listStyle(.inset)
            }
        }
    }
}

@available(macOS 27, *)
private struct RunnerRefresh: NSViewRepresentable {
    let model: ClientWindowModel

    func makeNSView(context: Context) -> Attachment { Attachment(model: model) }
    func updateNSView(_ view: Attachment, context: Context) {}

    final class Attachment: NSView {
        let model: ClientWindowModel
        private let refresh = NSRefreshController()
        private weak var scroll: NSScrollView?

        init(model: ClientWindowModel) {
            self.model = model
            super.init(frame: .zero)
            refresh.target = self
            refresh.action = #selector(reload)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if scroll?.refreshController === refresh { scroll?.refreshController = nil }
            scroll = window == nil ? nil : enclosingScrollView
            // SwiftUI configures the scroll view during attachment, clearing any earlier controller.
            Task { [weak self] in
                guard let self else { return }
                scroll?.refreshController = refresh
            }
        }

        @objc private func reload() {
            model.refresh { [weak refresh] in refresh?.endRefreshing() }
        }
    }
}

extension RunnerSlots.Workload {
    fileprivate var capacityNote: String? {
        switch admission {
        case .paused: "Paused"
        case .unknown(let value): value
        case .accepting, nil: partialPauseSummary
        }
    }

    var capacity: String {
        let slots = limit == 0 ? "Off" : "\(active + (sharedVMJobs ?? 0)) of \(limit)"
        guard let capacityNote else { return slots }
        switch admission {
        case .paused, .unknown: return "\(capacityNote) · \(slots)"
        case .accepting, nil: return "\(slots) · \(capacityNote)"
        }
    }
}

enum RunnerIndicatorStyle: ShapeStyle {
    case neutral, starting, running, ready, preparingVM, unused

    static let animation = Animation.easeInOut(duration: 0.22)

    func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        switch self {
        case .neutral: AnyShapeStyle(Color.secondary)
        case .starting: AnyShapeStyle(.yellow)
        case .running: AnyShapeStyle(.blue)
        case .ready: AnyShapeStyle(.green)
        case .preparingVM: AnyShapeStyle(.green.secondary)
        case .unused: AnyShapeStyle(Color.secondary.opacity(0.3))
        }
    }
}

@MainActor
struct RunnerCardData: Identifiable {
    let mac: RunnerMacStatus
    let activity: RunnerActivity
    var hasSlotSample = false
    nonisolated var id: HostPane { mac.id.map(HostPane.managedMac) ?? .mac }

    func access(in report: AccessReport?, coordinator: CoordinatorSource) -> MacAccess? {
        guard let id = mac.id else {
            if case .remote = coordinator, coordinator.github == nil { return nil }
            return coordinator.managedBy == nil ? .admin : nil
        }
        guard !mac.isDedicatedVM else { return nil }
        return report?.macs.first { $0.runnerID == id }?.access
    }

    // Slot probes can still answer while the independent settings request times out.
    var isReporting: Bool {
        if activity.isOnline { return true }
        guard hasSlotSample, !mac.isDedicatedVM else { return false }
        switch activity.connection {
        case .online, .checking, .unreachable:
            if let vm = mac.publicVM, vm.state != .offline { return true }
            return mac.slots.active != nil || mac.slots.waiting != nil || mac.slots.workloads != nil
        case .notFound, .incompatible, .rejected: return false
        }
    }

    private var nativeJobs: Int? { mac.isDedicatedVM ? 0 : mac.slots.active }

    private var vmJobs: Int? {
        // Shared simulator reservations also cover VM image verification. Count only actual jobs here.
        guard mac.publicVM?.state != .offline else { return nil }
        return mac.publicVM?.occupiedCount() ?? 0
    }

    var running: Int? {
        guard isReporting, let nativeJobs, let vmJobs else { return nil }
        return nativeJobs + vmJobs
    }

    // A partial count can confirm activity, but cannot establish that the Mac is idle.
    var confirmedRunning: Int? {
        guard isReporting else { return nil }
        if let running { return running }
        guard let known = nativeJobs ?? vmJobs, known > 0 else { return nil }
        return known
    }

    var jobSummary: String? {
        guard let running else { return confirmedRunning == nil ? nil : status }
        return running == 1 ? "1 job running" : "\(running) jobs running"
    }

    var waiting: Int? {
        guard isReporting else { return nil }
        return mac.isDedicatedVM ? 0 : mac.slots.waiting
    }

    var storage: (source: String, usage: RunnerStorageUsage)? {
        guard activity.isOnline else { return nil }
        if !mac.isDedicatedVM, let usage = activity.report?.jobStorageUsage { return ("Job storage", usage) }
        return activity.onlineVM?.details?.storageUsage.map { ("VM storage", $0) }
    }

    var capacityDetail: String? {
        let detail = mac.slots.workloads?.isEmpty == false ? activity.serviceDetail : activity.runnerDetail
        return detail == status ? nil : detail
    }

    var status: String { indicator.status }

    var systemImage: String {
        let family = mac.slots.macFamily ?? mac.publicVM?.details?.macFamily
        switch family.flatMap(RunnerMacFamily.init(rawValue:)) ?? .macBook {
        case .macBook: return "macbook"
        case .macMini: return "macmini"
        case .macStudio: return "macstudio"
        case .macPro: return "macpro.gen3"
        case .iMac: return "desktopcomputer"
        }
    }

    var indicator: (status: String, style: RunnerIndicatorStyle, showsLabel: Bool) {
        guard isReporting else { return (activity.relayIsOnline ? activity.connection.title : "Offline", .neutral, true) }
        if let jobs = confirmedRunning, jobs > 0 {
            if nativeJobs == nil { return ("\(jobs) running in VMs", .running, false) }
            if vmJobs == nil { return (jobs == 1 ? "1 native job running" : "\(jobs) native jobs running", .running, false) }
            return ("\(jobs) running", .running, false)
        }
        if let service = activity.serviceDetail {
            switch activity.report?.hostState {
            case .starting, .preparingStorage, .stillPreparingStorage: return (service, .starting, true)
            default: return (service, .neutral, true)
            }
        }
        if mac.publicVM?.state == .offline { return ("VM status unavailable", .neutral, true) }
        if let vm = mac.publicVM, mac.isDedicatedVM || mac.slots.limit == 0 {
            if vm.readyCount > 0 { return ("Idle", .neutral, false) }
            return (vm.state.rawValue, vm.state.isPreparing ? .preparingVM : .neutral, true)
        }
        let text = mac.slots.activity(includingSharedVMs: false, includingWaiters: false)
        return (text, .neutral, text != "Idle")
    }
}

private extension RunnerServiceState {
    var isPreparing: Bool { self == .preparingVM || self == .starting }
}

@MainActor
struct RunnerSummary {
    let online: Int
    let running: Int?
    let partial: Bool
    let waiting: Int?
    let ready: Int
    let total: Int

    init(_ runners: [RunnerCardData]) {
        let reporting = runners.filter(\.isReporting)
        online = reporting.count
        let counts = reporting.compactMap(\.confirmedRunning)
        running = counts.isEmpty ? nil : counts.reduce(0, +)
        partial = reporting.contains { $0.running == nil }
        let queues = reporting.filter { ($0.waiting ?? 0) > 0 }
        if reporting.isEmpty || reporting.contains(where: { $0.waiting == nil }) {
            waiting = nil
        } else if queues.count <= 1 {
            waiting = queues.first?.waiting ?? 0
        } else if queues.allSatisfy({ $0.mac.slots.waitingJobIDs != nil }) {
            waiting = Set(queues.flatMap { $0.mac.slots.waitingJobIDs ?? [] }).count
        } else {
            // Older hosts only report counts. Adding them can count the same request several times.
            waiting = nil
        }
        let vms = reporting.compactMap(\.mac.publicVM).filter { $0.state != .offline && $0.details?.vmCount != nil }
        total = vms.compactMap(\.details?.vmCount).reduce(0, +)
        ready = vms.map(\.readyCount).reduce(0, +)
    }
}

struct RunnerTitle: View {
    let model: ClientWindowModel

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Runners").font(.headline)
            if let coordinator = model.coordinator, let cards = model.runnerCards(for: coordinator) {
                let summary = RunnerSummary(cards)
                HStack(spacing: 13) {
                    count("desktopcomputer", "\(summary.online)",
                          help: summary.online == 1 ? "1 Mac online" : "\(summary.online) Macs online")
                    let running = summary.running.map { $0 == 1 ? "1 job running" : "\($0) jobs running" }
                    count("play.circle.fill", summary.running.map { "\($0)" + (summary.partial ? "+" : "") } ?? "—",
                          help: running.map { $0 + (summary.partial ? " (partial count)" : "") } ?? "Running count unavailable")
                    count("hourglass", summary.waiting.map(String.init) ?? "—",
                          help: summary.waiting.map { $0 == 1 ? "1 job waiting for a runner" : "\($0) jobs waiting for a runner" }
                            ?? "Some Macs could not report distinct waiting jobs.")
                    if summary.total > 0 {
                        count("square.3.layers.3d", "\(summary.ready)/\(summary.total)",
                              help: "\(summary.ready) of \(summary.total) VMs ready")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
        }
        .fixedSize()
    }

    private func count(_ symbol: String, _ value: String, help: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(value)
        }
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(help)
    }
}

private struct RunnerCard: View {
    let runner: RunnerCardData
    let pane: MacPaneModel
    let access: MacAccess?
    let open: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let mac = runner.mac
        let activity = runner.activity
        let status = activity.sidebarStatus
        let indicator = runner.indicator
        Button(action: open) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Label {
                        Text(mac.name).help("Open \(mac.name)")
                    } icon: {
                        Image(systemName: runner.systemImage)
                            .symbolVariant(.fill)
                            .foregroundStyle(indicator.style)
                            .animation(RunnerIndicatorStyle.animation, value: indicator.style)
                            .frame(width: 26)
                            .help(indicator.status)
                    }
                    .font(.title2.weight(.semibold))
                    if let access {
                        Text(access.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(access == .admin ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background((access == .admin ? Color.accentColor : .secondary).opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 6))
                    }
                    Spacer(minLength: 0)
                    if indicator.showsLabel {
                        Text(indicator.status).font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(2)
                            .help(indicator.status)
                    }
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .padding(.trailing, status?.warning == nil ? 0 : 28)
                if activity.isOnline {
                    RunnerResourceGraphs(history: pane.resourceHistory)
                    if let error = pane.activityError { Text(error).font(.callout).foregroundStyle(.red) }
                    RunnerStorageBar(storage: runner.storage)
                }
                if runner.isReporting, mac.slots.workloads?.isEmpty == false || mac.publicVM != nil || runner.capacityDetail != nil {
                    Divider().frame(maxHeight: .infinity, alignment: .bottom)
                    RunnerCapacity(runner: runner)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.white.opacity(colorScheme == .dark ? 0.065 : 1), in: RoundedRectangle(cornerRadius: 15))
            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.separator, lineWidth: 0.5) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(indicator.status, isEnabled: !indicator.showsLabel)
        .accessibilityHint("Open \(mac.name)")
        .overlay(alignment: .topTrailing) {
            if let status, let warning = status.warning {
                RunnerWarning(status: status, warning: warning)
                    .padding(16)
            }
        }
    }
}

private struct RunnerStorageBar: View {
    let storage: (source: String, usage: RunnerStorageUsage)?

    var body: some View {
        let detail = storage.map { Text("\($0.source) · \($0.usage.detail)") } ?? Text("Storage unavailable")
        Group {
            if let usage = storage?.usage, let used = usage.used, let total = usage.total {
                ProgressView(value: Double(used), total: Double(total)) {
                    Text("Storage").padding(.vertical, 4)
                }
                .progressViewStyle(.linear)
                .controlSize(.small)
                .tint(.accentColor)
            } else {
                LabeledContent("Storage", value: storage == nil ? "Unavailable" : "—")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
        .help(detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail)
    }
}

private struct RunnerCapacity: View {
    let runner: RunnerCardData

    var body: some View {
        let workloads = runner.mac.slots.workloads ?? []
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(workloads) { work in
                    SlotMeter(work)
                }
                if let vm = runner.mac.publicVM {
                    SlotMeter(vm)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), alignment: .topLeading)]) {
                ForEach(workloads) { work in SlotMeter(work) }
                if let vm = runner.mac.publicVM { SlotMeter(vm) }
            }
        }
        .monospacedDigit()
        if let detail = runner.capacityDetail {
            Text(detail).foregroundStyle(.secondary)
        }
    }
}

struct SlotMeter: View {
    let title: String
    let label: String
    let detail: String
    let note: String?
    let isDisabled: Bool
    let isPaused: Bool
    let hasWarning: Bool
    let limit: Int
    let inUse: Int
    let ready: Int
    let preparing: Int

    init(_ work: RunnerSlots.Workload) {
        title = work.sharedWorkloads == nil && work.id == RunnerWorkload.checks.rawValue ? "Checks" : work.name
        label = work.name
        limit = work.limit
        inUse = work.active + (work.sharedVMJobs ?? 0)
        let draining = limit == 0 && inUse > 0 ? "\(inUse) in use" : nil
        detail = [work.capacity, draining, work.reason].compactMap { $0 }.joined(separator: " · ")
        isDisabled = limit == 0
        isPaused = !isDisabled && work.admission == .paused
        note = work.admission == .paused ? nil : work.capacityNote
        hasWarning = work.reason != nil
        ready = 0
        preparing = 0
    }

    init(_ vm: PublicRunnerStatus) {
        title = "VM"
        label = "Actions VMs"
        let count = vm.state == .offline ? 0 : vm.details?.vmCount ?? 0
        limit = count
        // A VM removed from the pool can still be finishing a job.
        let retired = Set((vm.details?.slots ?? []).filter { $0.number > count }.map(\.number))
        inUse = count > 0 ? vm.occupiedCount(excluding: retired) : 0
        ready = vm.readyCount
        if count == 0 || vm.details?.isPaused == true {
            preparing = 0
        } else if let slots = vm.details?.slots {
            preparing = slots.count { $0.number <= count && $0.state.isPreparing }
        } else {
            preparing = vm.state.isPreparing ? 1 : 0
        }
        let availability = vm.availability ?? vm.state.rawValue
        let jobs = vm.state == .offline ? 0 : vm.occupiedCount()
        detail = [availability, jobs > 0 ? "\(jobs) running" : nil, preparing > 0 ? "\(preparing) preparing" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        isDisabled = vm.state != .offline && vm.details?.vmCount == 0
        isPaused = limit > 0 && vm.details?.isPaused == true
        note = limit == 0 && !isDisabled ? availability : nil
        hasWarning = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text(title).opacity(isDisabled ? 0.56 : 1)
                if isPaused { Image(systemName: "pause.fill").font(.caption) }
                if hasWarning { Image(systemName: "exclamationmark.triangle") }
            }
            if limit > 0 || isDisabled { bar }
            if let note { Text(note) }
        }
        .font(.callout).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label), \(detail)")
    }

    private var bar: some View {
        let counts = [ready, inUse, preparing, limit]
        // Blend the canvases in isolation so unchanged slots keep their brightness on any background.
        return ZStack {
            slots.blendMode(.plusLighter).id(counts).transition(.opacity)
        }
        .drawingGroup()
        .animation(RunnerIndicatorStyle.animation, value: counts)
        .frame(height: 5)
        .clipShape(Capsule())
    }

    private var slots: some View {
        Canvas { context, size in
            guard limit > 0 else { return }
            let gap: CGFloat = 3
            let step = (size.width + gap) / CGFloat(limit)
            let groups: [(Int, RunnerIndicatorStyle)] = [
                (ready, .ready), (inUse, .running), (preparing, .preparingVM), (limit, .unused)
            ]
            var start = 0
            for (count, style) in groups where count > 0 && start < limit {
                let end = start + min(count, limit - start)
                if step < size.height + gap {
                    let unit = size.width / CGFloat(limit)
                    let rect = CGRect(x: unit * CGFloat(start), y: 0, width: unit * CGFloat(end - start), height: size.height)
                    context.fill(Path(rect), with: .style(style))
                } else {
                    for index in start..<end {
                        let rect = CGRect(x: CGFloat(index) * step, y: 0, width: step - gap, height: size.height)
                        context.fill(Capsule().path(in: rect), with: .style(style))
                    }
                }
                start = end
            }
        }
    }
}

private struct RunnerWarning: View {
    let status: RunnerStatus
    let warning: String
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: status.symbol).foregroundStyle(Color(nsColor: status.color))
        }
        .buttonStyle(.plain)
        .help(warning)
        .accessibilityLabel(warning)
        .popover(isPresented: $showing) {
            Text(warning).textSelection(.enabled).frame(width: 300).padding()
        }
    }
}
