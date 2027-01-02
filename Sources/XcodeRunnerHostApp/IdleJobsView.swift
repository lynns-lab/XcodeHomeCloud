import AppKit
import SwiftUI
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol

@MainActor @Observable
final class IdleJobsModel: PaneSaving {
    let coordinator: CoordinatorSource
    var schedule = IdleSchedule()
    var entries: [Entry] = []
    private var original: IdleSchedule?
    private(set) var report: IdleJobReport?
    private var login: String?
    private(set) var error: String?
    private(set) var saveProgress: (completed: Int, total: Int)?
    private let reader = RefreshTask()

    init(coordinator: CoordinatorSource) {
        self.coordinator = coordinator
    }

    struct Entry: Identifiable {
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
            if labels != (job.runsOn?.joined(separator: ", ") ?? "") {
                let runsOn = labels.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                value.runsOn = runsOn.isEmpty && job.runsOn == nil ? nil : runsOn
            }
            do { value.inputs = try JSONDecoder().decode([String: String].self, from: Data(inputs.utf8)) }
            catch { throw HostSettingsError("Enter inputs for \(job.file) as a JSON object with string values.") }
            return value
        }
    }

    var repositories: [GitHubRepository] {
        guard let github = coordinator.github else { return [] }
        return github.environmentRepositories(in: .privateRunners) + github.environmentRepositories(in: .publicRunners)
    }

    func addWorkflow() {
        guard let repo = repositories.first else { return }
        do { entries.append(try Entry(.init(repository: repo.id, file: "", ref: "main", inputs: [:]))) }
        catch { self.error = error.localizedDescription }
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

    private func editedSchedule() throws -> IdleSchedule {
        var value = schedule
        value.workflows = try entries.map { try $0.workflow() }
        return value
    }

    var hasEdits: Bool {
        guard let report else { return false }
        return (try? editedSchedule()) != report.state.schedule
    }

    var hasConflict: Bool { original != report?.state.schedule }

    var canSave: Bool {
        guard let report, !isSaving, !hasConflict, coordinator.canAdminister,
              login == coordinator.github?.accountLogin else { return false }
        // Older coordinators can require a new account to save an enabled schedule without flagging it.
        return hasEdits || (report.requiresAuthorization ?? report.state.schedule.enabled)
    }

    private func load(_ saved: IdleSchedule) throws {
        entries = try saved.workflows.map(Entry.init)
        original = saved
        schedule = saved
        error = nil
    }

    func revert() {
        guard let report, !isSaving else { return }
        do { try load(report.state.schedule) }
        catch { self.error = error.localizedDescription }
    }

    private func receive(_ current: IdleJobReport, didSave: Bool = false) throws {
        let saved = current.state.schedule
        if didSave || (!hasEdits && saved != report?.state.schedule) { try load(saved) }
        report = current
        if !hasEdits { original = saved }
        error = nil
    }

    func refresh() {
        guard !isSaving else { return }
        let account = coordinator.github?.accountLogin
        if login != account {
            login = account
            report = nil
            original = nil
            entries = []
            error = nil
        }
        reader.start { [weak self] in
            guard let self, let account, coordinator.canAdminister else { return }
            do {
                let current = try await request(nil)
                guard !Task.isCancelled, account == coordinator.github?.accountLogin else { return }
                try receive(current)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func save() {
        guard canSave else { return }
        do { try apply(schedule: editedSchedule()) }
        catch { self.error = error.localizedDescription }
    }

    func clearDispatch(_ id: UUID) { apply(acknowledge: id) }

    private func apply(schedule: IdleSchedule? = nil, acknowledge: UUID? = nil) {
        guard !isSaving, let login, login == coordinator.github?.accountLogin, coordinator.canAdminister else { return }
        reader.stop()
        let edit = IdleJobEdit(login: login, schedule: schedule, acknowledge: acknowledge,
                               original: schedule == nil ? nil : original)
        saveProgress = (0, 1)
        Task {
            defer {
                saveProgress = nil
                if login != coordinator.github?.accountLogin { refresh() }
            }
            do {
                let current = try await request(edit)
                guard login == coordinator.github?.accountLogin else { return }
                try receive(current, didSave: schedule != nil)
            } catch {
                let failure = error.localizedDescription
                self.error = failure
                guard let schedule, login == coordinator.github?.accountLogin else { return }
                do {
                    let latest = try await request(nil)
                    guard login == coordinator.github?.accountLogin else { return }
                    let authorized = report?.requiresAuthorization == true && latest.requiresAuthorization == false
                    let saved = latest.state.schedule == schedule && (schedule != original || authorized)
                    try receive(latest)
                    if !saved && !hasConflict { self.error = failure }
                } catch {
                    self.error = "\(failure) Could not reload the schedule. \(error.localizedDescription)"
                }
            }
        }
    }
}

@MainActor
final class IdleJobsController: NSHostingController<IdleJobsView>, SavingPaneViewController {
    let saving: any PaneSaving

    init(model: IdleJobsModel) {
        saving = model
        super.init(rootView: IdleJobsView(model: model))
        sizingOptions = []
    }

    required init?(coder: NSCoder) { nil }
}

struct IdleJobsView: View {
    @Bindable var model: IdleJobsModel
    @State private var confirming = false

    var body: some View {
        Form {
            if let error = model.error {
                ErrorText(error)
                Button("Refresh Idle Jobs") { model.refresh() }
            }
            if let report = model.report {
                if model.hasConflict {
                    Section {
                        Text("Another administrator saved a new schedule. Your edits haven’t been saved. Load the saved schedule to discard your edits and start again.")
                        Button("Load Saved Schedule", action: model.revert)
                    }
                }
                Section("Schedule") {
                    Toggle("Run workflows when all runners are idle", isOn: $model.schedule.enabled)
                        .toggleStyle(.switch)
                    hour("Start at", value: $model.schedule.startHour, range: 0...23)
                    hour("Stop submitting at", value: $model.schedule.endHour, range: 0...24)
                    LabeledContent("Quiet period") {
                        TextField("Quiet period in minutes", value: $model.schedule.quietMinutes, format: .number)
                            .labelsHidden().multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 56)
                        Text("minutes")
                    }
                }
                Section("Status") {
                    LabeledContent("Current status", value: report.status)
                    if report.requiresAuthorization == true, let login = model.coordinator.github?.accountLogin {
                        Text("Save the schedule to run workflows with the GitHub account \(login).")
                    }
                    if let last = report.state.last {
                        let run = last.runID.map { " #\($0)" } ?? ""
                        LabeledContent("Last result", value: "\(last.workflow.file)\(run) · \(report.state.result ?? "unknown")")
                    }
                    if let active = report.state.active {
                        LabeledContent("Current workflow", value: active.workflow.file)
                        Button("Clear Dispatch…", role: .destructive) { confirming = true }
                            .confirmationDialog("Have you verified that this run is no longer active on GitHub?", isPresented: $confirming) {
                                Button("Clear Dispatch", role: .destructive) { model.clearDispatch(active.id) }
                            }
                    }
                }
                Section {
                    ForEach($model.entries) { $entry in
                        IdleWorkflowEditor(entry: $entry, repositories: model.repositories) {
                            let id = entry.id
                            model.entries.removeAll { $0.id == id }
                        }
                    }
                } header: {
                    HStack {
                        Text("Workflows")
                        Spacer()
                        Button("Add Workflow", systemImage: "plus", action: model.addWorkflow)
                            .disabled(model.repositories.isEmpty)
                    }
                } footer: {
                    Text("Workflows run one at a time in list order. Inputs are stored in plain text. Keep secrets in GitHub.")
                }
            } else if model.error == nil { ProgressView() }
        }
        .formStyle(.grouped)
        .disabled(model.isSaving)
        .task(id: model.coordinator.github?.accountLogin) { model.refresh() }
    }

    private func hour(_ label: LocalizedStringKey, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        LabeledContent(label) {
            Text(String(format: "%02d:00", value.wrappedValue)).monospacedDigit()
            Stepper(label, value: value, in: range).labelsHidden()
            Text("JST").foregroundStyle(.secondary)
        }
    }
}

private struct IdleWorkflowEditor: View {
    @Binding var entry: IdleJobsModel.Entry
    let repositories: [GitHubRepository]
    let remove: () -> Void
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Picker("Repository", selection: $entry.job.repository) {
                ForEach(repositories) { repo in Text(repo.fullName).tag(repo.id) }
                if !repositories.contains(where: { $0.id == entry.job.repository }) {
                    Text("Unavailable (\(entry.job.repository))").tag(entry.job.repository)
                }
            }
            TextField("Workflow file", text: $entry.job.file, prompt: Text("checks.yml"))
            TextField("Git ref", text: $entry.job.ref)
            DisclosureGroup("Runs-on labels and inputs") {
                TextField("Runs-on labels", text: $entry.labels, prompt: Text("Private queues, comma-separated"))
                TextField("Inputs (JSON)", text: $entry.inputs, axis: .vertical)
            }
        } label: {
            HStack {
                Text(entry.job.file.isEmpty ? "New workflow" : entry.job.file)
                Spacer()
                Button("Remove Workflow", role: .destructive, action: remove)
            }
        }
    }
}
