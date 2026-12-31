import ComputeKit
import SwiftUI
import XcodeRunnerKit
import XcodeRunnerHostProtocol
import XcodeRunnerGitHub

struct RunnersView: View {
    let model: ClientWindowModel
    let panes: WindowPanes
    private var coordinator: CoordinatorSource { panes.coordinator }
    @State private var showingIdleJobs = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let runners = model.runnerCards(for: coordinator)
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Runner capacity").font(.title.bold())
                    if let runners { RunnerSummary(runners: runners) }
                }
                Spacer()
                if coordinator.canAdminister, coordinator.github?.accountLogin != nil {
                    Button("Idle Jobs…") { showingIdleJobs = true }
                }
                Button("Refresh", systemImage: "arrow.clockwise") { model.refresh() }.labelStyle(.iconOnly)
            }
            if let runners {
                let query = model.runnerQuery
                let visible = runners.filter { query.isEmpty || $0.mac.name.localizedStandardContains(query) }
                let access = coordinator.accessReport
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 400), spacing: 14, alignment: .top)], spacing: 14) {
                        ForEach(visible) { runner in
                            RunnerCard(runner: runner, pane: runner.mac.id.map(panes.runner) ?? panes.mac,
                                       access: runner.access(in: access, coordinator: coordinator)) {
                                model.pane = .settings(runner.id)
                            }
                        }
                    }
                    .scrollTargetLayout()
                }
                .onScrollTargetVisibilityChange(idType: HostPane.self, threshold: 0.01) { panes.visibleRunnerCards = $0 }
                .overlay { if visible.isEmpty { ContentUnavailableView.search(text: query) } }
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
                }
                HStack {
                    Label("CPU and memory over the last 2 minutes", systemImage: "clock")
                    Spacer()
                    Text("Slots include GitHub Actions jobs.")
                }
                .font(.callout).foregroundStyle(.secondary)
            } else if model.waitingForCoordinator {
                ContentUnavailableView("Waiting for \(coordinator.name)", systemImage: "network")
            } else if model.loadingInventory {
                ProgressView("Reading runner capacity…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Runner status unavailable", systemImage: "network.slash",
                    description: Text("Check the coordinator connection and refresh."))
                List(model.runnerRows, id: \.pane) { entry in
                    Button(entry.title) { model.select(entry.pane) }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .sheet(isPresented: $showingIdleJobs) {
            IdleJobsView(coordinator: coordinator)
        }
    }
}

extension RunnerSlots.Workload {
    var capacity: String {
        let slots = limit == 0 ? "Off" : "\(active + (sharedVMJobs ?? 0)) of \(limit)"
        let usage = waiting > 0 ? "\(slots) · \(waiting) waiting" : slots
        let policy = partialPauseSummary.map { "\(usage) · \($0)" } ?? usage
        return switch admission {
        case .paused: "Paused · \(usage)"
        case .unknown(let value): "\(value) · \(usage)"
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
        return mac.slots.activity(includingSharedVMs: false)
    }
}

private struct RunnerSummary: View {
    let runners: [RunnerCardData]

    var body: some View {
        let online = runners.filter(\.isReporting)
        let active = online.compactMap(\.confirmedRunning)
        let queued = online.compactMap(\.waiting)
        let running = active.reduce(0, +)
        let vms = online.compactMap(\.mac.publicVM).filter { $0.state != .offline && $0.details?.vmCount != nil }
        let total = vms.compactMap(\.details?.vmCount).reduce(0, +)
        let ready = vms.map(\.readyCount).reduce(0, +)
        let count = runners.count == 1 ? "1 Mac" : "\(runners.count) Macs"
        let jobs = active.isEmpty ? "Running count unavailable" : running == 1 ? "1 job running" : "\(running) jobs running"
        let waiting = queued.isEmpty ? "Queue unavailable" : "\(queued.reduce(0, +)) waiting"
        let partial = (!active.isEmpty && online.contains { $0.running == nil }) || (!queued.isEmpty && queued.count < online.count)
        HStack(spacing: 7) {
            Circle().fill(online.count == runners.count ? Color.green : .secondary).frame(width: 7, height: 7)
            let status = online.count == runners.count ? "\(count) online" : "\(online.count) of \(count) online"
            let availability = total > 0 ? " · \(ready) of \(total) VMs ready" : ""
            Text("\(status) · \(jobs) · \(waiting)\(partial ? " (partial counts)" : "")\(availability)")
        }
        .foregroundStyle(.secondary)
        .monospacedDigit()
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
                        Text(runner.status).font(.callout.weight(.medium))
                    }
                    .foregroundStyle((runner.confirmedRunning ?? 0) > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .padding(.trailing, status?.warning == nil ? 0 : 28)
                if activity.isOnline {
                    RunnerResourceGraphs(history: pane.resourceHistory, compact: true)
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
                    Divider()
                    RunnerCapacity(runner: runner)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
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
                    if work.id != workloads.first?.id { Divider() }
                    capacity(work)
                }
                if let vm = runner.mac.publicVM {
                    if !workloads.isEmpty { Divider() }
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
        VStack(alignment: .leading, spacing: 2) {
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func availability(_ vm: PublicRunnerStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Actions VMs").font(.callout).foregroundStyle(.secondary)
            Text(vm.availability ?? vm.state.rawValue).fontWeight(.semibold)
                .foregroundStyle(vm.details?.isPaused == true || vm.state == .offline ? .secondary : .primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

private struct IdleJobsView: View {
    let coordinator: CoordinatorSource
    @Environment(\.dismiss) private var dismiss
    @State private var schedule = IdleSchedule()
    @State private var original: IdleSchedule?
    @State private var entries: [Entry] = []
    @State private var report: IdleJobReport?
    @State private var login: String?
    @State private var error: String?
    @State private var saving = false
    @State private var confirming = false

    private struct Entry: Identifiable {
        let id = UUID()
        var job: IdleWorkflow
        var inputs: String
        var labels: String

        init(_ job: IdleWorkflow) throws {
            self.job = job
            labels = job.runsOn?.joined(separator: ", ") ?? ""
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            inputs = String(decoding: try encoder.encode(job.inputs), as: UTF8.self)
        }

        func workflow() throws -> IdleWorkflow {
            var value = job
            let runsOn = labels.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            value.runsOn = runsOn.isEmpty && job.runsOn == nil ? nil : runsOn
            do { value.inputs = try JSONDecoder().decode([String: String].self, from: Data(inputs.utf8)) }
            catch { throw HostSettingsError("Enter inputs for \(job.file) as a JSON object with string values.") }
            return value
        }
    }

    private var repositories: [GitHubRepository] {
        guard let github = coordinator.github else { return [] }
        return github.environmentRepositories(in: .privateRunners) + github.environmentRepositories(in: .publicRunners)
    }

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let report {
                Section("Idle Jobs") {
                    Toggle("Run workflows when all runners are quiet", isOn: $schedule.enabled)
                    Stepper("Start at \(schedule.startHour):00 JST", value: $schedule.startHour, in: 0...23)
                    Stepper("Stop submitting at \(schedule.endHour):00 JST", value: $schedule.endHour, in: 0...24)
                    TextField("Quiet period (minutes)", value: $schedule.quietMinutes, format: .number)
                    LabeledContent("Status", value: report.status)
                    if let last = report.state.last {
                        let run = last.runID.map { " #\($0)" } ?? ""
                        LabeledContent("Last result", value: "\(last.workflow.file)\(run) · \(report.state.result ?? "unknown")")
                    }
                    if let active = report.state.active {
                        LabeledContent("Current workflow", value: active.workflow.file)
                        Button("Clear Dispatch…", role: .destructive) { confirming = true }
                            .confirmationDialog("Have you verified that this run is no longer active on GitHub?", isPresented: $confirming) {
                                Button("Clear Dispatch", role: .destructive) { save(acknowledge: active.id) }
                            }
                    }
                    Button("Refresh Status") { Task { await read() } }
                }
                ForEach($entries) { $entry in
                    Section("Workflow") {
                        Picker("Repository", selection: $entry.job.repository) {
                            ForEach(repositories) { repo in Text(repo.fullName).tag(repo.id) }
                            if !repositories.contains(where: { $0.id == entry.job.repository }) {
                                Text("Unavailable (\(entry.job.repository))").tag(entry.job.repository)
                            }
                        }
                        TextField("Workflow file", text: $entry.job.file, prompt: Text("checks.yml"))
                        TextField("Git ref", text: $entry.job.ref)
                        TextField("Runs-on labels", text: $entry.labels, prompt: Text("Private queues, comma-separated"))
                        TextField("Inputs (JSON)", text: $entry.inputs, axis: .vertical)
                        Button("Remove Workflow", role: .destructive) {
                            let id = entry.id
                            entries.removeAll { $0.id == id }
                        }
                    }
                }
                Section {
                    Button("Add Workflow") {
                        guard let repo = repositories.first else { return }
                        do { entries.append(try Entry(.init(repository: repo.id, file: "", ref: "main", inputs: [:]))) }
                        catch { self.error = error.localizedDescription }
                    }
                    .disabled(repositories.isEmpty)
                } footer: {
                    Text("The coordinator runs one workflow at a time in list order. Inputs are stored in plain text. Keep secrets in GitHub.")
                }
            } else if error == nil { ProgressView() }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 560)
        .disabled(saving)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
            ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(saving || report == nil) }
        }
        .task { await read() }
    }

    private func request(_ edit: IdleJobEdit?) async throws -> IdleJobReport {
        switch coordinator {
        case .local(let settings): return try settings.github.idleJobs(edit)
        case .remote(let hosts, let host):
            guard case .github(let response) = try await hosts.clientReply(.github(.idleJobs(edit)), from: host),
                  let current = response.idleJobs else { throw HostLinkError.unexpectedReply }
            return current
        }
    }

    private func read() async {
        do {
            let current = try await request(nil)
            if report == nil {
                login = coordinator.github?.accountLogin
                original = current.state.schedule
                schedule = current.state.schedule
                entries = try schedule.workflows.map(Entry.init)
            }
            report = current
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func save(acknowledge: UUID? = nil) {
        saving = true
        Task {
            defer { saving = false }
            do {
                guard let login else { throw GitHubError.notSignedIn }
                if let acknowledge {
                    report = try await request(IdleJobEdit(login: login, schedule: nil, acknowledge: acknowledge))
                    error = nil
                } else {
                    schedule.workflows = try entries.map { try $0.workflow() }
                    _ = try await request(IdleJobEdit(login: login, schedule: schedule, original: original))
                    dismiss()
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}
