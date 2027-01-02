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
    var capacity: String {
        let slots = limit == 0 ? "Off" : "\(active + (sharedVMJobs ?? 0)) of \(limit)"
        let policy = partialPauseSummary.map { "\(slots) · \($0)" } ?? slots
        return switch admission {
        case .paused: "Paused · \(slots)"
        case .unknown(let value): "\(value) · \(slots)"
        case .accepting, nil: policy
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

    var capacityDetail: String? {
        let detail = mac.slots.workloads?.isEmpty == false ? activity.serviceDetail : activity.runnerDetail
        return detail == status ? nil : detail
    }

    var status: String {
        guard isReporting else { return activity.relayIsOnline ? activity.connection.title : "Offline" }
        if let jobs = confirmedRunning, jobs > 0 {
            if nativeJobs == nil { return "\(jobs) running in VMs" }
            if vmJobs == nil { return jobs == 1 ? "1 native job running" : "\(jobs) native jobs running" }
            return "\(jobs) running"
        }
        if let service = activity.serviceDetail { return service }
        if mac.publicVM?.state == .offline { return "VM status unavailable" }
        if let vm = mac.publicVM, mac.isDedicatedVM || mac.slots.limit == 0 {
            return vm.readyCount > 0 ? "Idle" : vm.state.rawValue
        }
        return mac.slots.activity(includingSharedVMs: false, includingWaiters: false)
    }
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
                    count("desktopcomputer", "\(summary.online)", color: summary.online > 0 ? .green : .secondary,
                          help: summary.online == 1 ? "1 Mac online" : "\(summary.online) Macs online")
                    let running = summary.running.map { $0 == 1 ? "1 job running" : "\($0) jobs running" }
                    count("play.circle.fill", summary.running.map { "\($0)" + (summary.partial ? "+" : "") } ?? "—",
                          color: .accentColor, help: running.map { $0 + (summary.partial ? " (partial count)" : "") } ?? "Running count unavailable")
                    count("hourglass", summary.waiting.map(String.init) ?? "—", color: (summary.waiting ?? 0) > 0 ? .orange : .secondary,
                          help: summary.waiting.map { $0 == 1 ? "1 job waiting for a runner" : "\($0) jobs waiting for a runner" }
                            ?? "Some Macs could not report distinct waiting jobs.")
                    if summary.total > 0 {
                        count("square.3.layers.3d", "\(summary.ready)/\(summary.total)", color: .secondary,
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

    private func count(_ symbol: String, _ value: String, color: Color, help: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(color)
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
        Button(action: open) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Label(mac.name, systemImage: mac.isDedicatedVM ? "square.3.layers.3d" : "desktopcomputer")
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
                    HStack(spacing: 6) {
                        Circle().frame(width: 7, height: 7)
                        Text(runner.status).font(.callout.weight(.medium)).lineLimit(2).help(runner.status)
                    }
                    .foregroundStyle((runner.confirmedRunning ?? 0) > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .padding(.trailing, status?.warning == nil ? 0 : 28)
                if activity.isOnline {
                    RunnerResourceGraphs(history: pane.resourceHistory)
                    if let error = pane.activityError { Text(error).font(.callout).foregroundStyle(.red) }
                    if !mac.isDedicatedVM {
                        RunnerStorageBar(title: "Job storage", free: activity.report?.jobStorageFreeBytes,
                                         total: activity.report?.jobStorageTotalBytes)
                    }
                    if let disk = activity.separateVMStorage {
                        RunnerStorageBar(title: "VM storage", free: disk.volumeFreeBytes, total: disk.volumeTotalBytes)
                    }
                }
                if runner.isReporting, mac.slots.workloads?.isEmpty == false || mac.publicVM != nil || runner.capacityDetail != nil {
                    Spacer(minLength: 0)
                    Divider()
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
        .help("Open \(mac.name)")
        .overlay(alignment: .topTrailing) {
            if let status, let warning = status.warning {
                RunnerWarning(status: status, warning: warning)
                    .padding(16)
            }
        }
    }
}

private struct RunnerStorageBar: View {
    let title: String
    let free: Int64?
    let total: Int64?

    private var usage: (used: Int64, total: Int64)? {
        guard let total, total > 0, let free, (0...total).contains(free) else { return nil }
        return (total - free, total)
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(title).font(.body.weight(.semibold))
                if let usage {
                    Text("\(usage.used, format: .byteCount(style: .decimal, spellsOutZero: false)) of \(usage.total, format: .byteCount(style: .decimal)) used")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let free {
                    Text("\(free, format: .byteCount(style: .decimal, spellsOutZero: false)) free")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Unavailable")
                }
            }
            .font(.callout)
            if let usage {
                ProgressView(value: Double(usage.used), total: Double(usage.total))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .tint(.accentColor)
                    .accessibilityLabel("Space used")
            }
        }
    }
}

private struct RunnerCapacity: View {
    let runner: RunnerCardData

    var body: some View {
        let workloads = runner.mac.slots.workloads ?? []
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(workloads) { work in
                    capacity(work)
                }
                if let vm = runner.mac.publicVM {
                    availability(vm)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), alignment: .topLeading)]) {
                ForEach(workloads) { work in capacity(work) }
                if let vm = runner.mac.publicVM { availability(vm) }
            }
        }
        .monospacedDigit()
        if let detail = runner.capacityDetail {
            Text(detail).foregroundStyle(.secondary)
        }
    }

    private func capacity(_ work: RunnerSlots.Workload) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(work.name).font(.callout).foregroundStyle(.secondary)
            Group {
                if let reason = work.reason {
                    Label(work.capacity, systemImage: "exclamationmark.triangle").help(reason).accessibilityHint(reason)
                } else {
                    Text(work.capacity).help(work.capacity)
                }
            }
            .fontWeight(.semibold)
            .foregroundStyle(work.limit == 0 || work.admission == .paused ? .secondary : .primary)
            SlotMeter(count: work.active + (work.sharedVMJobs ?? 0), limit: work.limit,
                      color: work.admission == .paused ? .secondary : .accentColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func availability(_ vm: PublicRunnerStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Actions VMs").font(.callout).foregroundStyle(.secondary)
            Text(vm.availability ?? vm.state.rawValue).fontWeight(.semibold)
                .foregroundStyle(vm.details?.isPaused == true || vm.state == .offline ? .secondary : .primary)
            if let limit = vm.details?.vmCount, vm.state != .offline {
                SlotMeter(count: vm.readyCount, limit: limit, color: .green)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SlotMeter: View {
    let count: Int
    let limit: Int
    let color: Color

    var body: some View {
        Canvas { context, size in
            let slots = max(1, limit)
            let gap: CGFloat = 3
            let step = (size.width + gap) / CGFloat(slots)
            let available = Color.secondary.opacity(limit == 0 ? 0.1 : 0.3)
            if step < size.height + gap {
                let width = size.width * min(1, CGFloat(count) / CGFloat(slots))
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(available))
                context.fill(Path(CGRect(x: 0, y: 0, width: width, height: size.height)), with: .color(color))
            } else {
                for index in 0..<slots {
                    let rect = CGRect(x: CGFloat(index) * step, y: 0, width: step - gap, height: size.height)
                    context.fill(Capsule().path(in: rect), with: .color(index < min(limit, count) ? color : available))
                }
            }
        }
        .frame(height: 5)
        .clipShape(Capsule())
        .accessibilityHidden(true)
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
