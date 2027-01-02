import AppKit
import SwiftUI
import XcodeRunnerKit

/// A Mac's pane: its status, what its runners take, and its execution settings.
@MainActor
final class MacViewController: NSHostingController<MacPaneView>, SavingPaneViewController {
    let saving: any PaneSaving
    let page: ClientPane

    init(model: MacPaneModel, page: ClientPane) {
        saving = model
        self.page = page
        super.init(rootView: MacPaneView(model: model))
        // The split view and the window decide the pane's size.
        sizingOptions = []
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
struct MacPaneView: View {
    let model: MacPaneModel
    private enum Tab: String, CaseIterable {
        case jobs = "Status & Jobs"
        case xcode = "Xcode & Simulators"
        case vms = "Actions VMs"
        case storage = "Storage"
    }
    @State private var tab = Tab.jobs

    var body: some View {
        if model.isRemoved {
            ContentUnavailableView("This Mac was removed", systemImage: "desktopcomputer")
        } else {
            settings.safeAreaBar(edge: .top, spacing: 0) {
                if model.publicVM == nil, model.report != nil, model.draft != nil {
                    ViewThatFits(in: .horizontal) {
                        tabs.pickerStyle(.segmented).fixedSize()
                        tabs.pickerStyle(.menu)
                    }
                    .padding()
                }
            }
        }
    }

    private var tabs: some View {
        Picker("Runner Settings", selection: $tab) {
            ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
        }
        .labelsHidden()
    }

    private var settings: some View {
        Form {
            Group {
                if let vm = model.publicVM {
                    Section("Status") {
                        if let connection = model.connection { MacConnectionRows(connection: connection) }
                        LabeledContent("Service", value: vm.state.rawValue)
                        TakeJobsToggle(model: model, vm: vm)
                    }
                    Section("Actions VMs") {
                        if let count = vm.details?.vmCount, let target = vm.target {
                            Picker("Concurrent VMs", selection: Binding(
                                get: { count },
                                set: { model.setVMCount($0, target: target) }
                            )) {
                                ForEach(PublicRunnerStatus.supportedVMCounts, id: \.self) { number in
                                    Text(number.formatted()).tag(number)
                                }
                            }
                            .accessibilityIdentifier("public-vm-count")
                            .disabled(model.isChangingPause || model.savingPublicStorage || model.changingVMCount || vm.state == .offline)
                            if let error = model.vmCountError { ErrorText(error) }
                        }
                        VMRows(vm: vm)
                    }
                    VMImageSection(model: model, vm: vm)
                } else {
                    let report = model.report
                    Section("Status") {
                        if let connection = model.connection { MacConnectionRows(connection: connection) }
                        if let report {
                            HostStatusRows(settings: report)
                            if let warning = report.xcodeStorageWarning {
                                XcodeStorageWarning(message: warning, mac: model.mac)
                            }
                            TakeJobsToggle(model: model, vm: nil)
                            if let draft = model.draft {
                                ForEach(RunnerSetting.allCases, id: \.self) { field in
                                    if let error = draft.errors[field] {
                                        LabeledContent(field.title) { ErrorText(error) }
                                    }
                                }
                            }
                        }
                    }
                    if let report, let draft = model.draft {
                        switch tab {
                        case .jobs:
                            JobsSection(model: model, report: report, draft: draft)
                            GitHubRunnersSection(model: model, report: report, draft: draft)
                        case .xcode:
                            XcodeSection(model: model, report: report, draft: draft)
                            SimulatorsSection(model: model, report: report, draft: draft)
                        case .vms:
                            PublicVMSection(model: model, report: report, draft: draft)
                            if let vm = report.publicVM {
                                VMImageSection(model: model, vm: vm).id(vm.target?.session)
                            }
                        case .storage:
                            StorageSection(model: model, report: report, draft: draft)
                        }
                    }
                }
            }
            .disabled(!model.isOnline || !model.canAdminister)
            if tab == .storage || model.publicVM != nil || model.report == nil || model.draft == nil, let removal = model.removal { RemovalSection(model: model, removal: removal) }
        }
        .formStyle(.grouped)
    }
}

private extension RunnerSetting {
    var title: String {
        switch self {
        case .pool: "Execution Pool"
        case .runnerLabels: "Runner Labels"
        case .xcode: "Xcode"
        case .buildService: "Build Service"
        case .storage: "Storage"
        }
    }
}

private struct JobsSection: View {
    let model: MacPaneModel
    let report: HostSettingsReport
    @Bindable var draft: RunnerSettingsDraft

    private var shared: Bool {
        report.poolStatus.map { $0.configuration.macOSJobs == nil && $0.configuration.checkJobs == nil } == true
    }

    var body: some View {
        Section {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
                GridRow {
                    Text("Workload").frame(maxWidth: .infinity, alignment: .leading)
                    Text("In use")
                    Text("Limit")
                    if report.pausedWorkloads != nil { Text("Take new jobs") }
                }
                .font(.callout).foregroundStyle(.secondary)
                Divider()
                row(.simulator, name: shared ? "Shared native jobs" : "Simulator jobs", input: $draft.pool.capacityInput,
                    toggle: "Take new Simulator jobs", status: report.poolStatus)
                Divider()
                row(.macOS, name: "macOS builds and tests", input: $draft.pool.macOSInput,
                    toggle: "Take new macOS jobs", status: report.workloadStatuses[RunnerWorkload.macOS.rawValue])
                Divider()
                row(.checks, name: "Short checks", input: $draft.pool.checksInput,
                    toggle: "Take new short checks", status: report.workloadStatuses[RunnerWorkload.checks.rawValue])
            }
            if let error = report.poolError { ErrorText(error) }
            if let error = report.defaultPoolError { ErrorText(error) }
            if let error = report.configurationCleanupError { ErrorText(error) }
        } header: {
            Text("Jobs")
        } footer: {
            if report.hasLoadedPoolStatus && report.isNewPool { Text(HostSettingsReport.poolSetupMessage) }
            if report.isPaused && report.pausedWorkloads != nil {
                Text("This Mac is paused. The queue switches are remembered and apply when the Mac resumes taking jobs.")
            }
        }
    }

    private func row(_ workload: RunnerWorkload, name: LocalizedStringKey, input: Binding<String>,
                     toggle: LocalizedStringKey, status: HostExecutionPool.Status?) -> some View {
        GridRow {
            Text(name)
            let usage = report.runnerSlots.active == nil ? nil : status?.usedSlots
            Text(usage.map(String.init) ?? "—")
                .monospacedDigit()
                .gridColumnAlignment(.center)
            HStack(spacing: 4) {
                TextField(name, text: input)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.center)
                    .frame(width: 52)
                    .accessibilityIdentifier(workload == .simulator ? "execution-limit" : "\(workload.commandName)-limit")
                Stepper(name, onIncrement: {
                    if let value = Int(input.wrappedValue), value < Int.max { input.wrappedValue = String(value + 1) }
                }, onDecrement: {
                    if let value = Int(input.wrappedValue), value > 0 { input.wrappedValue = String(value - 1) }
                }).labelsHidden()
            }
            .disabled(model.isSaving(.pool))
            .gridColumnAlignment(.center)
            if let paused = report.pausedWorkloads {
                HStack {
                    if let error = model.workloadPauseError(workload) {
                        StatusDetails(title: error, messages: [error])
                    }
                    VStack(spacing: 3) {
                        Toggle(toggle, isOn: Binding(get: { !paused.contains(workload) }, set: { model.setWorkloadPaused(!$0, workload: workload) }))
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .disabled(model.isChangingPause)
                            .accessibilityIdentifier("take-\(workload.commandName)-jobs")
                        if shared && workload == .simulator {
                            Text("Simulator only").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .gridColumnAlignment(.center)
            }
        }
    }
}

private struct PublicVMSection: View {
    let model: MacPaneModel
    let report: HostSettingsReport
    @Bindable var draft: RunnerSettingsDraft

    var body: some View {
        Section {
            if let setup = report.vmReplacement ?? report.vmSetup {
                VMSetupRow(model: model, status: setup)
                    .disabled(report.vmSetupWarning != nil)
            }
            if let maximum = report.maximumVMCount,
               maximum > 0 || report.vmSetup == nil || (report.poolStatus?.configuration.vmCount ?? 0) > 0 ||
               draft.pool.shareSimulatorSlots || draft.pool.base.shareSimulatorSlots == true {
                Picker("Concurrent VMs", selection: $draft.pool.vmCount) {
                    ForEach(0...max(maximum, draft.pool.vmCount), id: \.self) { count in
                        Text(count == 0 ? "Off" : String(count)).tag(count)
                    }
                }
                .disabled(model.isSaving(.pool) || (maximum == 0 && draft.pool.vmCount == 0))
                .accessibilityIdentifier("public-vm-count")
                if maximum > 0 || draft.pool.shareSimulatorSlots || draft.pool.base.shareSimulatorSlots == true {
                    Toggle("Share Simulator slots with VMs", isOn: $draft.pool.shareSimulatorSlots)
                        .disabled(model.isSaving(.pool))
                }
            }
            if let error = report.vmError { ErrorText(error) }
            if let vm = report.publicVM {
                TakeJobsToggle(model: model, vm: vm)
                VMRows(vm: vm)
            }
        } header: {
            Text("Actions VMs")
        } footer: {
            if report.vmError == nil {
                if let warning = report.vmSetupWarning {
                    Text(warning)
                } else if report.vmSetup == nil && report.vmReplacement == nil && report.maximumVMCount == 0 {
                    Text("VM setup requires Apple silicon, macOS 27 or later and an updated runner app.")
                }
            }
        }
    }
}

private struct TakeJobsToggle: View {
    let model: MacPaneModel
    let vm: PublicRunnerStatus?

    var body: some View {
        if let vm {
            if let paused = vm.details?.isPaused, let target = vm.target {
                toggle(paused: paused, publicOnly: vm.details?.hosted == true) {
                    model.setPublicPaused($0, target: target)
                }
                .disabled(model.savingPublicStorage || model.changingVMCount || vm.state == .offline || model.changingVM)
            }
        } else if let report = model.report {
            toggle(paused: report.savedPaused ?? report.isPaused, publicOnly: false, setPaused: model.setPaused)
        }
    }

    private func toggle(paused: Bool, publicOnly: Bool, setPaused: @escaping (Bool) -> Void) -> some View {
        let title: LocalizedStringKey = publicOnly ? "Take new VM jobs" : "Take new jobs"
        return LabeledContent(title) {
            if let error = publicOnly ? model.vmPauseError : model.pauseError {
                StatusDetails(title: error, messages: [error])
            }
            Toggle(title, isOn: Binding(get: { !paused }, set: { setPaused(!$0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(model.isChangingPause)
                .accessibilityIdentifier(publicOnly ? "take-public-jobs" : "take-new-jobs")
        }
    }
}

private struct VMRows: View {
    let vm: PublicRunnerStatus

    var body: some View {
        if vm.repositoryID != PublicRunnerStatus.poolTarget {
            LabeledContent("Repository") { Text(vm.repositoryTitle).textSelection(.enabled) }
        }
        ForEach(vm.details?.repositories ?? []) { repository in
            if let error = repository.error {
                LabeledContent(repository.fullName) { ErrorText(error) }
            }
        }
        if vm.state != .offline, let slots = vm.details?.slots, !slots.isEmpty {
            ForEach(slots) { slot in
                let name = vm.repositoryID == PublicRunnerStatus.poolTarget ? slot.repository : nil
                LabeledContent("VM \(slot.number)", value: [slot.state.rawValue, name].compactMap { $0 }.joined(separator: " · "))
                if let error = slot.error { ErrorText(error) }
            }
        } else if vm.details?.hosted == true {
            LabeledContent("Service", value: vm.state.rawValue)
        }
    }
}

private struct VMImageSection: View {
    let model: MacPaneModel
    let vm: PublicRunnerStatus
    @State private var destination = ""

    var body: some View {
        if let details = vm.details {
            Section {
                if let guest = details.guest {
                    if let os = guest.macOS { LabeledContent("macOS", value: os) }
                    if let version = guest.xcode { LabeledContent("Xcode", value: version) }
                    if let runtimes = guest.iOSRuntimes {
                        LabeledContent("iOS Simulators", value: runtimes.isEmpty ? "None" : runtimes.joined(separator: ", "))
                    }
                }
                if model.isOnline, vm.state != .offline, let usage = details.storageUsage {
                    LabeledContent("VM storage") { usage.detail }
                }
                if let storage = details.storage, let target = vm.target {
                    let hosted = details.hosted == true
                    if !hosted {
                        ForEach(storage.volumes ?? []) { VolumeUsageRow(volume: $0) }
                        TextField(model.hasEdits ? "New folder" : "Active folder", text: Binding(
                            get: { model.publicStoragePath },
                            set: { model.editPublicStorage($0, target: target) }
                        ))
                        .accessibilityIdentifier("storage-folder")
                        .help(model.publicStoragePath)
                        .disabled(!model.canEditPublicStorage)
                    }
                    if hosted || model.hasEdits {
                        LabeledContent("Active folder") {
                            Text(storage.directory.path).textSelection(.enabled).help(storage.directory.path)
                        }
                    }
                    if hosted {
                        if storage.pending == nil {
                            TextField("New folder", text: $destination, prompt: Text("/Volumes/…"))
                                .help(destination)
                                .disabled(model.changingVM)
                            Button("Move VM Storage") {
                                model.changeVM(.saveStorage(directory: destination), target: target)
                            }
                            .disabled(destination.isEmpty || destination == storage.directory.path || model.changingVM)
                        }
                        if let error = model.vmStorageError { ErrorText(error) }
                    }
                    if let pending = storage.pending {
                        LabeledContent("New folder") { Text(pending.path).textSelection(.enabled) }.help(pending.path)
                        Text(storage.copying ? "Copying and verifying the template…" : "Waiting for active jobs to finish…")
                            .foregroundStyle(.secondary)
                    }
                    if let error = model.storageSaveError ?? storage.error { ErrorText(error) }
                }
            } header: {
                Text("VM Image")
            } footer: {
                if let storage = details.storage, storage.pending == nil, vm.target != nil {
                    Text("Use a new folder on a local APFS volume with ownership enabled. The original stays in place.")
                }
            }
        }
    }
}

private struct GitHubRunnersSection: View {
    let model: MacPaneModel
    let report: HostSettingsReport
    @Bindable var draft: RunnerSettingsDraft

    var body: some View {
        Section("GitHub Runners") {
            Text(report.runnerServiceSummary)
            ForEach(report.runners.filter(\.needsAttention)) { runner in
                LabeledContent(runner.name, value: runner.state.rawValue)
                if let error = runner.configurationError { ErrorText(error) }
            }
            if let error = report.runnerScanError { ErrorText(error) }
            if let labels = report.environmentLabels, !labels.isEmpty {
                DisclosureGroup("Environment labels") {
                    Text(labels.joined(separator: ", "))
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                }
            }
            TextField("Additional labels", text: $draft.runnerLabels, prompt: Text("None"))
                .disabled(model.isSaving(.runnerLabels))
                .accessibilityIdentifier("runner-labels")
                .help("Separate multiple labels with commas.")
            if let error = report.runnerLabelsReadError { ErrorText(error) }
        }
    }
}

extension HostSettingsReport {
    var runnerServiceSummary: String {
        if runners.isEmpty {
            if hostState == .stillPreparingStorage { return "Start after storage preparation" }
            return storageError == nil ? "None" : "Not started because storage needs attention"
        }
        var states: [RunnerServiceState] = []
        for runner in runners where !states.contains(runner.state) { states.append(runner.state) }
        return states.map { state in state.summary(count: runners.count { $0.state == state }) }
            .joined(separator: " · ")
    }
}

private extension RunnerServiceState {
    func summary(count: Int) -> String {
        switch self {
        case .starting: "\(count) starting"
        case .listening: "\(count) listening for GitHub jobs"
        case .running: "\(count) running"
        case .stopped: "\(count) stopped"
        case .failed: count == 1 ? "1 needs attention" : "\(count) need attention"
        case .individualService: count == 1 ? "1 individual service" : "\(count) individual services"
        case .paused: "\(count) paused"
        case .finishing: count == 1 ? "1 finishing a job" : "\(count) finishing jobs"
        case .preparingVM, .waitingForSlot, .waitingForMemory, .waitingForJob, .waitingForCoordinator, .startingJob, .offline,
             .movingStorage, .off, .waitingForRepositories, .unknown: "\(count) \(rawValue)"
        }
    }
}

/// How long the Mac keeps idle Simulators.
@MainActor
private struct SimulatorsSection: View {
    let model: MacPaneModel
    let report: HostSettingsReport
    @Bindable var draft: RunnerSettingsDraft

    var body: some View {
        let isApplying = model.isSaving(.pool)
        Section("Simulators") {
            Picker("Idle Simulators", selection: $draft.pool.keepsSimulatorsForever) {
                Text("Remove after an idle period").tag(false)
                Text("Keep indefinitely").tag(true)
            }
            .disabled(isApplying)
            .accessibilityIdentifier("simulator-retention-mode")
            if !draft.pool.keepsSimulatorsForever {
                TextField("Idle retention (minutes)", text: $draft.pool.simulatorIdleRetentionInput)
                    .disabled(isApplying)
                    .accessibilityIdentifier("simulator-idle-retention")
            }
            if let error = report.simulatorPoolError { ErrorText(error) }
        }
    }
}

/// The Xcode that the Mac's jobs use when they name none.
@MainActor
private struct XcodeSection: View {
    @State private var runtimes: SimulatorRuntimesModel?
    let model: MacPaneModel
    let report: HostSettingsReport
    @Bindable var draft: RunnerSettingsDraft

    var body: some View {
        Section("Xcode") {
            Picker("Xcode for jobs", selection: $draft.selectedXcode) {
                Text("System selection").tag(MacPaneModel.XcodeChoice.ID?.none)
                ForEach(model.xcodeChoices) { xcode in Text(xcode.title).tag(Optional(xcode.id)) }
            }
            .disabled(model.isSaving(.xcode))
            .accessibilityIdentifier("xcode-for-jobs")
            Button("Simulator Runtimes…") { runtimes = SimulatorRuntimesModel(pane: model) }
                .sheet(item: $runtimes) { SimulatorRuntimesView(model: $0) }
            if let problem = model.savedXcodeProblem { ErrorText(problem) }
            if let error = report.xcodeError { ErrorText(error) }
            if let version = report.jobOptions?.swiftBuild?.version {
                LabeledContent("Coordinator Swift Build", value: version)
                if report.swiftBuildInstalled != true { ErrorText("Waiting for the Swift Build package.") }
            }
            TextField("Default build service", text: $draft.buildService, prompt: Text("None"))
                .help(draft.buildService)
                .disabled(model.isSaving(.buildService))
                .accessibilityIdentifier("build-service")
            if model.canChooseFiles {
                HStack {
                    Spacer()
                    Button("Choose…") { model.chooseBuildService() }
                        .disabled(model.isSaving(.buildService))
                        .accessibilityIdentifier("choose-build-service")
                }
            }
            if let problem = model.savedBuildServiceProblem { ErrorText(problem) }
            if let error = report.buildServiceError { ErrorText(error) }
        }
    }
}

/// The folder for runner checkouts, build results, and the compiler cache.
@MainActor
private struct StorageSection: View {
    let model: MacPaneModel
    let report: HostSettingsReport
    @Bindable var draft: RunnerSettingsDraft
    @State private var isConfirmingRestart = false

    var body: some View {
        // Restarting during a save could interrupt pending changes.
        let isSaving = model.isSaving
        let isRestarting = model.isRestarting
        let canEdit = model.canEditStorageDirectory
        Section {
            if model.isOnline, let usage = report.jobStorageUsage,
               report.externalVolumes?.contains(where: { $0.containsJobStorage && $0.usage?.used != nil }) != true {
                LabeledContent("Job storage") { usage.detail }
            }
            if let volumes = report.externalVolumes {
                ForEach(volumes) { volume in
                    VolumeUsageRow(volume: volume)
                }
            }
            TextField("Storage folder", text: $draft.storageDirectory, prompt: Text("Not chosen"))
                .help(draft.storageDirectory)
                .accessibilityIdentifier("storage-folder")
                .disabled(!canEdit)
            // A panel on this Mac cannot choose a folder of another Mac.
            if model.canChooseFiles {
                HStack {
                    Spacer()
                    Button("Choose…") { model.chooseStorageDirectory() }
                        .disabled(!canEdit)
                        .accessibilityIdentifier("choose-storage-folder")
                }
            }
            // A service that launchd did not start is restarted by whoever started it.
            if report.storageChangeIsPending, report.canRestart || isRestarting || isSaving {
                HStack {
                    Spacer()
                    Button(isRestarting ? "Restarting…" : "Restart to Apply…") { isConfirmingRestart = true }
                        .disabled(isRestarting || isSaving || !report.canRestart)
                        .accessibilityIdentifier("restart-host")
                }
            }
            if let error = report.storageError { ErrorText(error) }
            if let error = report.storageReadError { ErrorText(error) }
            if let error = model.restartError { ErrorText(error) }
        } header: {
            Text("Storage")
        } footer: {
            Text("Above 70% disk usage, the runner removes compilation caches unused for at least 24 hours, oldest first, aiming for 50% usage.")
            Text(report.storageMessage)
        }
        .confirmationDialog("Restart XcodeHomeRunner on \(model.mac.object)?", isPresented: $isConfirmingRestart) {
            Button("Restart", role: .destructive) { model.restart() }
        } message: {
            Text("\(runningJobs) Restarting stops \(model.mac.possessive) runner services and their jobs, then applies the saved folder.")
        }
    }

    /// The Xcode jobs counted at the last read. The count includes jobs that other tools started in the same
    /// execution pool, which a restart leaves running, and a job can have started since.
    private var runningJobs: String {
        let mac = model.mac.object
        return switch report.activeJobsForRestart {
        case nil: "The Xcode jobs running on \(mac) are unknown."
        case 0?: "No Xcode jobs were running on \(mac) at the last read."
        case 1?: "1 Xcode job was running on \(mac) at the last read."
        case let count?: "\(count) Xcode jobs were running on \(mac) at the last read."
        }
    }
}

private extension RunnerVolume {
    var usage: RunnerStorageUsage? {
        availableBytes.map { RunnerStorageUsage(free: $0, total: totalBytes) }
    }
}

private struct VolumeUsageRow: View {
    let volume: RunnerVolume

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent {
                if let total = volume.totalBytes, total >= 0 {
                    Text("\(total, format: .byteCount(style: .decimal)) total")
                }
            } label: {
                Label(volume.name, systemImage: "externaldrive.fill")
                if volume.containsJobStorage { Text("Job storage") }
            }
            if let usage = volume.usage, let used = usage.used, let total = usage.total {
                Gauge(value: Double(used), in: 0...Double(total)) {
                    EmptyView()
                }
                .gaugeStyle(.linearCapacity)
                .tint(.accentColor)
                .accessibilityLabel("Space used")
                HStack {
                    Text("\(used, format: .byteCount(style: .decimal)) used")
                    Spacer()
                    Text("\(usage.free, format: .byteCount(style: .decimal)) free")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Text("Space usage unavailable").foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Ends the pairing with a paired Mac.
@MainActor
private struct RemovalSection: View {
    let model: MacPaneModel
    let removal: MacPaneModel.Removal

    var body: some View {
        // A settings refresh can lose contact with the service while we check for runs.
        if model.canRemove || model.checkingRemoval || model.removalMessage != nil || model.removalError != nil { section }
    }

    private var section: some View {
        Section {
            HStack {
                Spacer()
                if model.checkingRemoval { ProgressView("Checking runs…").controlSize(.small) }
                Button(removal.button, role: .destructive) { model.checkRemoval() }
                    .disabled(!model.canRemove || model.checkingRemoval || model.isRemoving)
                    .accessibilityIdentifier("remove-mac")
            }
            if let error = model.removalError { ErrorText(error) }
        } footer: {
            Text("If \(removal.mac.name) can’t be reached, finish disconnecting on that Mac. Runner services on \(removal.mac.name) keep running.")
        }
        .onDisappear { model.cancelRemovalCheck() }
        .confirmationDialog(removal.question, isPresented: Binding(
            get: { model.removalMessage != nil }, set: { if !$0 { model.removalMessage = nil } }
        ), presenting: model.removalMessage) { _ in
            Button(removal.action, role: .destructive) { model.remove() }
        } message: { message in
            Text(message)
        }
    }
}
