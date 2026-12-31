import ComputeKit
import SwiftUI
import XcodeRunnerKit
import XcodeRunnerHostProtocol
import XcodeRunnerGitHub

struct RunnersView: View {
    let model: ClientWindowModel
    let coordinator: CoordinatorSource
    @State private var showingIdleJobs = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let inventory = model.inventory(for: coordinator.pairingID)
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Runner capacity").font(.title.bold())
                    if let inventory {
                        let waiting = inventory.compactMap(\.slots.waiting).reduce(0, +)
                        let count = inventory.count == 1 ? "1 Mac" : "\(inventory.count) Macs"
                        Text(waiting > 0 ? "\(count) · \(waiting) waiting" : count).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if coordinator.canAdminister, coordinator.github?.accountLogin != nil {
                    Button("Idle Jobs…") { showingIdleJobs = true }
                }
                Button("Refresh", systemImage: "arrow.clockwise") { model.refresh() }.labelStyle(.iconOnly)
            }
            if let inventory {
                let query = model.runnerQuery
                let visible = inventory.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
                RunnerTable(model: model, coordinator: coordinator, inventory: visible)
                    .overlay {
                        if visible.isEmpty { ContentUnavailableView.search(text: query) }
                    }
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
                Text("Slots include GitHub Actions jobs. Open a Mac to review its queues, Xcode and storage.")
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
        .padding(20)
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

private struct RunnerTable: View {
    let model: ClientWindowModel
    let coordinator: CoordinatorSource
    let inventory: [RunnerMacStatus]
    @State private var selection: RunnerMacStatus.ID?

    var body: some View {
        Table(inventory, selection: $selection) {
            TableColumn("Runner") { mac in
                let activity = mac.id.map { model.runnerActivity($0, sample: mac, managed: coordinator.managedMacs) }
                    ?? coordinator.activity(sample: mac)
                HStack {
                    Button {
                        model.pane = .settings(mac.id.map(HostPane.managedMac) ?? .mac)
                    } label: {
                        Label {
                            Text(mac.name)
                            if let detail = activity.runnerDetail { Text(detail) }
                        } icon: {
                            Image(systemName: mac.isDedicatedVM ? "square.3.layers.3d" : "desktopcomputer")
                                .foregroundStyle(.tint)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Open \(mac.name)")
                    Spacer(minLength: 0)
                    if let status = activity.sidebarStatus, let warning = status.warning,
                       mac.id != nil || model.connectionFailure == nil {
                        RunnerWarning(status: status, warning: warning)
                    }
                }
            }
            .width(min: 150, ideal: 195)
            if inventory.contains(where: { $0.slots.workloads?.contains(where: { $0.sharedWorkloads != nil }) == true }) {
                TableColumn("Shared native") { mac in
                    if let work = mac.slots.workloads?.first(where: { $0.sharedWorkloads != nil }) {
                        capacity(work)
                    }
                }
                .width(min: 78)
            }
            TableColumn("Simulator") { capacity($0, .simulator) }.width(min: 63)
            TableColumn("macOS") { capacity($0, .macOS) }.width(min: 48)
            TableColumn("Short checks") { capacity($0, .checks) }.width(min: 78)
            TableColumn("Actions VMs") { mac in
                if let vm = mac.publicVM, let value = vm.availability {
                    Text(value).monospacedDigit()
                        .foregroundStyle(vm.details?.isPaused == true ? .secondary : .primary)
                }
            }
            .width(min: 78)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .environment(\.defaultMinListRowHeight, 46)
        .contextMenu(forSelectionType: RunnerMacStatus.ID.self) { _ in } primaryAction: { ids in
            if let id = ids.first { model.pane = .settings(id.map(HostPane.managedMac) ?? .mac) }
        }
    }

    @ViewBuilder private func capacity(_ mac: RunnerMacStatus, _ kind: RunnerWorkload) -> some View {
        if let work = mac.slots.workloads?.first(where: { $0.sharedWorkloads == nil && $0.id == kind.rawValue }) {
            capacity(work)
        }
    }

    @ViewBuilder private func capacity(_ work: RunnerSlots.Workload) -> some View {
        if let reason = work.reason {
            Label(work.capacity, systemImage: "exclamationmark.triangle").monospacedDigit().help(reason)
                .accessibilityHint(reason)
        } else {
            Text(work.capacity).monospacedDigit().help(work.capacity)
                .foregroundStyle(work.limit == 0 || work.admission == .paused ? .secondary : .primary)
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
