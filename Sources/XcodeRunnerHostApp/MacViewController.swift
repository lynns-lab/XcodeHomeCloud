import AppKit
import SwiftUI

/// A Mac's pane: its status, what its runners take, and its execution settings.
@MainActor
final class MacViewController: NSHostingController<MacPaneView>, SavingPaneViewController {
    let saving: any PaneSaving

    init(model: MacPaneModel) {
        saving = model
        super.init(rootView: MacPaneView(model: model))
        // The split view and the window decide the pane's size.
        sizingOptions = []
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
struct MacPaneView: View {
    let model: MacPaneModel

    var body: some View {
        content.task { await model.watch() }
    }

    @ViewBuilder
    private var content: some View {
        if model.isRemoved {
            ContentUnavailableView("This Mac was removed", systemImage: "desktopcomputer")
        } else {
            Form {
                if let vm = model.publicVM {
                    PublicRunnerSections(model: model, vm: vm)
                } else {
                    if model.report?.resourceSample != nil {
                        RunnerResourceGraphs(history: model.resourceHistory)
                            .task { await model.watchActivity() }
                    }
                    OverviewSection(model: model)
                    if let report = model.report, let draft = model.draft {
                        if let vm = report.publicVM {
                            PublicRunnerSections(model: model, vm: vm)
                                .id(vm.target?.session)
                        }
                        SimulatorsSection(model: model, report: report, draft: draft)
                        XcodeSection(model: model, report: report, draft: draft)
                        StorageSection(model: model, report: report, draft: draft)
                    }
                }
                if let mac = model.removalCandidate { RemovalSection(model: model, mac: mac) }
            }
            .formStyle(.grouped)
        }
    }
}

@MainActor
private struct PublicRunnerSections: View {
    let model: MacPaneModel
    let vm: PublicRunnerStatus
    private var hosted: Bool { vm.details?.hosted == true }
    @State private var destination = ""

    var body: some View {
        if !hosted, let details = vm.details, vm.state != .offline {
            RunnerResourceGraphs(history: model.resourceHistory, title: "Host Activity")
                .task(id: details.hostSample.clock?.session) { await model.watchActivity() }
        }
        Section(hosted ? "Public VMs" : "Public Runner") {
            LabeledContent("Status", value: vm.state.rawValue)
            if let connection = model.connection {
                if vm.state == .offline, connection.status != .notFound {
                    MacConnectionRows(connection: connection)
                } else if let message = connection.message {
                    ErrorText(message)
                }
            }
            if let paused = vm.details?.isPaused, let target = vm.target {
                Toggle(hosted ? "Take new public jobs" : "Take new jobs", isOn: Binding(get: { !paused }, set: { model.setPublicPaused(!$0, target: target) }))
                    .disabled(model.isChangingPause || model.savingPublicStorage || model.changingVMCount || vm.state == .offline)
                    .disabled(model.changingVM)
                    .accessibilityIdentifier(hosted ? "take-public-jobs" : "take-new-jobs")
                if paused {
                    Text("Active jobs finish before the runner pauses.").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Turn this off to let active jobs finish without taking new ones.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let error = hosted ? model.vmChangeError : model.pauseError { ErrorText(error) }
            }
            if let repositories = vm.details?.repositories {
                LabeledContent("Public repositories", value: repositories.count.formatted())
                ForEach(repositories) { repository in
                    Text(repository.fullName).textSelection(.enabled)
                    if let message = repository.error { ErrorText(message) }
                }
                Text("Select Public under Repositories to change the repositories this Mac serves.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                LabeledContent("Repository") { Text(vm.repositoryTitle).textSelection(.enabled) }
            }
            LabeledContent("Runner label") { Text(PublicRunnerStatus.label).textSelection(.enabled) }
            if hosted, let details = vm.details, let count = details.vmCount {
                if (1...2).contains(count), details.memoryBytes <= UInt64(Int64.max / Int64(count)) {
                    LabeledContent("Total guest memory") {
                        Text(Int64(details.memoryBytes) * Int64(count), format: .byteCount(style: .binary))
                    }
                }
                if model.report?.isPaused == true { Text("All jobs on this Mac are paused.").foregroundStyle(.secondary) }
            } else if let count = vm.details?.vmCount, let target = vm.target {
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
                if let details = vm.details, PublicRunnerStatus.supportedVMCounts.contains(count),
                   details.memoryBytes <= UInt64(Int64.max / Int64(count)) {
                    let bytes = Int64(details.memoryBytes) * Int64(count)
                    Text("Up to \(bytes, format: .byteCount(style: .binary)) of guest memory. Reducing the count lets active jobs finish.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                LabeledContent("Maximum concurrent jobs", value: "1")
            }
            if let details = vm.details, vm.state != .offline, let bytes = details.volumeFreeBytes {
                LabeledContent("Host storage available") { Text(bytes, format: .byteCount(style: .decimal)) }
            }
        }
        if let details = vm.details {
            if let slots = details.slots, !slots.isEmpty, vm.state != .offline {
                Section {
                    ForEach(slots) { slot in
                        LabeledContent("VM \(slot.number)", value: slot.state.rawValue)
                        if let name = slot.repository { LabeledContent("Repository", value: name) }
                        if let guest = slot.guest { LabeledContent("Preflight cache hits", value: guest.preflight.summary) }
                        if let error = slot.error { ErrorText(error) }
                    }
                } header: {
                    Text("Virtual Machines")
                } footer: {
                    if slots.contains(where: { $0.guest != nil }) { cacheExplanation }
                }
            }
            if let storage = details.storage, let target = vm.target {
                Section(hosted ? "VM Storage" : "Storage") {
                    ForEach(storage.volumes ?? []) { VolumeUsageRow(volume: $0) }
                    if hosted {
                        LabeledContent("Active folder", value: storage.directory.path)
                            .help(storage.directory.path)
                        if storage.pending == nil {
                            TextField("New folder", text: $destination, prompt: Text("/Volumes/…"))
                                .help(destination)
                                .disabled(model.changingVM)
                            Button("Move VM Storage") {
                                model.changeVM(.saveStorage(directory: destination), target: target)
                            }
                            .disabled(destination.isEmpty || destination == storage.directory.path || model.changingVM)
                        }
                    } else {
                        TextField("Storage folder", text: Binding(
                            get: { model.publicStoragePath },
                            set: { model.editPublicStorage($0, target: target) }
                        ))
                        .accessibilityIdentifier("storage-folder")
                        .help(model.publicStoragePath)
                        .disabled(!model.canEditPublicStorage)
                    }
                    if let pending = storage.pending {
                        LabeledContent("New folder") { Text(pending.path).textSelection(.enabled) }.help(pending.path)
                        Text(storage.copying ? "Copying and verifying the template…" : "Waiting for active jobs to finish…")
                            .foregroundStyle(.secondary)
                    } else {
                        if !hosted && model.hasEdits {
                            LabeledContent("Active folder", value: storage.directory.path).help(storage.directory.path)
                        }
                        Text("Enter a new folder on a local APFS volume with ownership enabled. After active jobs finish, the runner copies and verifies the template. The original stays in place.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let error = model.storageSaveError ?? storage.error { ErrorText(error) }
                }
            }
            Section {
                if let guest = details.guest {
                    if let os = guest.macOS { LabeledContent("macOS", value: os) }
                    if let version = guest.xcode { LabeledContent("Xcode", value: version) }
                    if let runtimes = guest.iOSRuntimes {
                        LabeledContent("iOS Simulators", value: runtimes.isEmpty ? "None" : runtimes.joined(separator: ", "))
                    }
                }
                LabeledContent("Virtual CPUs", value: details.cpuCount.formatted())
                LabeledContent("Allocated memory") { Text(Int64(clamping: details.memoryBytes), format: .byteCount(style: .binary)) }
                LabeledContent("Network", value: "GitHub HTTPS proxy")
                if let guest = details.guest, details.slots == nil {
                    LabeledContent("Preflight cache hits", value: guest.preflight.summary)
                }
            } header: {
                Text("Per-VM Settings")
            } footer: {
                if details.guest != nil, details.slots == nil { cacheExplanation }
                if vm.state == .offline {
                    Text("Last reported \(details.hostSample.time, format: .dateTime).")
                }
            }
        } else {
            Section("Environment") { Text("Single-use macOS VM") }
        }
    }

    private var cacheExplanation: Text {
        Text("The cache hit rate comes from the build that checks the VM before it accepts a job.")
    }
}

/// The Mac's status, whether it takes new jobs and how many at once, the labels of its runners, and its runner
/// services.
@MainActor
private struct OverviewSection: View {
    let model: MacPaneModel

    var body: some View {
        Section("Overview") {
            if let connection = model.connection { MacConnectionRows(connection: connection) }
            if let report = model.report {
                HostStatusRows(settings: report)
                Toggle("Take new jobs", isOn: Binding(get: { !report.isPaused }, set: { model.setPaused(!$0) }))
                    .disabled(model.isChangingPause)
                    .accessibilityIdentifier("take-new-jobs")
                if report.isPaused {
                    Text("\(model.mac.subject) is paused. Its runner services stop after the jobs that they run, and its runners stay registered and appear offline on GitHub.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Turn this off to let active jobs finish without taking new ones. Queued dashboard runs need another eligible Mac or they fail.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let error = model.pauseError { ErrorText(error) }
            }
        }
        if let report = model.report, let draft = model.draft {
            @Bindable var draft = draft
            Section("Runners") {
                LabeledContent("GitHub runners", value: report.runnerServiceSummary)
                ForEach(report.runners.filter(\.needsAttention)) { runner in
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(runner.name, value: runner.state.rawValue)
                        if runner.state == .individualService {
                            Text("This runner uses its individual service. The host does not start another service for it.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        if let error = runner.configurationError { ErrorText(error) }
                    }
                }
                if let error = report.runnerScanError { ErrorText(error) }
                if let labels = report.environmentLabels, !labels.isEmpty {
                    DisclosureGroup("Environment labels (\(labels.count))") {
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
                if let error = draft.errors[.runnerLabels] { ErrorText(error) }
            }
            Section("Concurrency") {
                TextField("Simulator jobs", text: $draft.pool.capacityInput)
                    .disabled(model.isSaving(.pool))
                    .accessibilityIdentifier("execution-limit")
                TextField("macOS builds and tests", text: $draft.pool.macOSInput)
                    .disabled(model.isSaving(.pool))
                TextField("Short checks", text: $draft.pool.checksInput)
                    .disabled(model.isSaving(.pool))
                if let setup = report.vmSetup, (report.poolStatus?.configuration.vmCount ?? 0) == 0 {
                    VMSetupRow(model: model, status: setup)
                } else if let maximum = report.maximumVMCount {
                    Picker("Public VMs", selection: $draft.pool.vmCount) {
                        ForEach(0...max(maximum, draft.pool.vmCount), id: \.self) { count in
                            Text(count == 0 ? "Off" : String(count)).tag(count)
                        }
                    }
                    .disabled(model.isSaving(.pool) || (maximum == 0 && draft.pool.vmCount == 0))
                    .accessibilityIdentifier("public-vm-count")
                    if maximum > 0 || draft.pool.shareSimulatorSlots || draft.pool.base.shareSimulatorSlots == true {
                        Toggle("Share Simulator slots with public VMs", isOn: $draft.pool.shareSimulatorSlots)
                            .disabled(model.isSaving(.pool))
                        if draft.pool.shareSimulatorSlots {
                            Text("The Simulator job limit applies to both queues. Idle VMs stop when a Simulator needs a slot and restart when one is free.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    if let error = report.vmError { ErrorText(error) }
                    else if report.vmSetup != nil {
                        Text("Set Public VMs to Off and save before setting up a new image.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if maximum == 0 {
                        Text("VM setup requires Apple silicon, macOS 27 or later and an updated runner app.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let error = report.defaultPoolError { ErrorText(error) }
                if let error = draft.errors[.pool] { ErrorText(error) }
                if let error = report.configurationCleanupError { ErrorText(error) }
            }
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
        default: "\(count) \(rawValue)"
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
        Section {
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
        } header: {
            Text("Simulators")
        } footer: {
            Text("Idle Simulators stay booted for reuse until their retention ends.")
        }
    }
}

/// The Xcode that the Mac's jobs use when they name none.
@MainActor
private struct XcodeSection: View {
    @State private var showsRuntimes = false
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
            Button("Simulator Runtimes…") { showsRuntimes = true }
                .sheet(isPresented: $showsRuntimes) { SimulatorRuntimesView(model: model) }
            if let problem = model.savedXcodeProblem { ErrorText(problem) }
            if let error = report.xcodeError { ErrorText(error) }
            if let error = draft.errors[.xcode] { ErrorText(error) }
            TextField("Build service", text: $draft.buildService, prompt: Text("None"))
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
            if let error = draft.errors[.buildService] { ErrorText(error) }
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
        // A restart would end the host before it saved the values that a save has still to save.
        let isSaving = model.isSaving
        let isRestarting = model.isRestarting
        let canEdit = model.canEditStorageDirectory
        Section("Storage") {
            if let volumes = report.externalVolumes {
                if volumes.isEmpty {
                    LabeledContent("External volumes", value: "None mounted")
                }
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
            Text(report.storageMessage).foregroundStyle(.secondary)
            // A host that launchd did not start is restarted by whoever started it.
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
            if let error = draft.errors[.storage] { ErrorText(error) }
            if let error = model.restartError { ErrorText(error) }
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
            if let total = volume.totalBytes, total > 0, let free = volume.availableBytes, (0...total).contains(free) {
                let used = total - free
                Gauge(value: Double(used), in: 0...Double(total)) {
                    EmptyView()
                }
                .gaugeStyle(.linearCapacity)
                .tint(.accentColor)
                .accessibilityLabel("Space used")
                HStack {
                    Text("\(used, format: .byteCount(style: .decimal)) used")
                    Spacer()
                    Text("\(free, format: .byteCount(style: .decimal)) free")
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
    let mac: ListedMac
    @State private var checking = false
    @State private var consequence: String?

    var body: some View {
        // A settings refresh can lose contact with the host while we check for runs.
        if model.canRemove || checking || consequence != nil { section }
    }

    private var section: some View {
        Section {
            HStack {
                Spacer()
                if checking { ProgressView("Checking runs…").controlSize(.small) }
                Button(model.isRemoving ? "Removing…" : "Remove Mac…", role: .destructive) { checking = true }
                    .disabled(checking || model.isRemoving)
                    .accessibilityIdentifier("remove-mac")
            }
        } footer: {
            Text("If \(mac.name) can’t be reached, finish disconnecting on that Mac. Runner services on \(mac.name) keep running.")
        }
        .task(id: checking) {
            guard checking else { return }
            let message = await model.removalConsequence()
            guard !Task.isCancelled else { return }
            checking = false
            consequence = message
        }
        .confirmationDialog("Remove \(mac.name)?", isPresented: Binding(
            get: { consequence != nil }, set: { if !$0 { consequence = nil } }
        ), presenting: consequence) { _ in
            Button("Remove", role: .destructive) { model.remove() }
        } message: { message in
            Text(message)
        }
    }
}
