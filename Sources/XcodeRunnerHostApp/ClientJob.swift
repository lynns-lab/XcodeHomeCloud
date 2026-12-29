import AppKit
import CryptoKit
import Foundation
import Network
import RunnerBuildKit
import SwiftUI
import Synchronization
import XcodeRunnerHostSupport

struct RunPlan: Codable, Sendable {
    enum Action: String, CaseIterable, Codable { case build, test, workflow, archive }
    var action: Action = .build
    var archiveRepository: Int?
    var repositoryEnvironment: RepositoryEnvironmentSelection?
    var source: URL?
    var scheme = ""
    var destination = "platform=macOS"
    var configuration = ""
    var testPlan = ""
    var onlyTesting = ""
    var event = "workflow_dispatch"
    var base = ""

    func invocation() throws -> (directory: URL, command: [String]) {
        guard action != .archive else { throw RemoteOperationFailure("Use a signed archive plan.") }
        guard let source else { throw RemoteOperationFailure("Select a file in a Git checkout.") }
        let directory = source.deletingLastPathComponent()
        if action == .workflow {
            guard ["yml", "yaml"].contains(source.pathExtension) else {
                throw RemoteOperationFailure("Choose a workflow YAML file.")
            }
            return (directory, ["workflow", source.lastPathComponent, event, event == "pull_request" ? base : "", "concise"])
        }
        var request = CloudBuildRequest(source: source, scheme: scheme, action: action == .test ? .test : .build,
                                        destination: destination)
        request.configuration = configuration
        request.testPlan = testPlan
        request.onlyTesting = onlyTesting
        return try request.invocation()
    }
}

/// A local index into the submitting Mac's results. No file names from the coordinator's shared history are opened.
struct LocalRun: Codable, Sendable {
    static let indexed = Notification.Name("lynnpd.xcodehomerunner.results-indexed")
    let folders: [URL]?
    let plan: RunPlan?

    // The command-line process writes its record only after receiving results.
    var usedCommandLine: Bool { plan == nil && folders != nil }

    static func file(for id: HostRun.ID, in installation: HostInstallation) -> URL {
        installation.homeDirectory.appending(path: "Library/Caches/XcodeHomeRunner/Runs")
            .appending(component: id.client.uuidString).appending(component: id.submission.uuidString + ".json")
    }

    static func read(from url: URL) throws -> LocalRun? {
        do {
            return try JSONDecoder().decode(LocalRun.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}

/// The pairing owns the jobs across pane changes and window closures.
@MainActor @Observable
final class ClientJobs: NSObject {
    private(set) var jobs: [ClientJob] = []
    private(set) var indexRevision = 0
    @ObservationIgnored var notifications: RunNotifications?
    weak var localService: HostManagement?

    override init() {
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(indexedByCLI), name: LocalRun.indexed, object: nil
        )
    }

    @objc private func indexedByCLI(_ notification: Notification) { indexRevision += 1 }

    @discardableResult
    func submit(_ plan: RunPlan, to host: PairedMac, installation: HostInstallation = .init(),
                endpoint: @escaping @Sendable (PairedMac) async throws -> NWEndpoint = RemoteOperationClient.find) -> ClientJob {
        let job = ClientJob(plan: plan, host: host, notifications: notifications)
        jobs.insert(job, at: 0)
        job.start(installation: installation, endpoint: endpoint)
        return job
    }

    @discardableResult
    func submit(_ plan: RunPlan, on settings: HostSettingsModel) throws -> ClientJob {
        try settings.management.prepareLocalSubmission()
        let id = settings.management.hostID
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let host = PairedMac(pairing: HostPairing(id: id, name: settings.management.name, key: key), hostID: id)
        let job = ClientJob(plan: plan, host: host, notifications: notifications)
        jobs.insert(job, at: 0)
        job.start(installation: settings.installation, local: settings)
        return job
    }

    func keepJobs(for submitters: Set<UUID>) {
        removeJobs { !submitters.contains($0.id.client) && $0.task == nil }
        for job in jobs where !submitters.contains(job.id.client) {
            job.stop()
            Task { [weak self] in
                await job.finish()
                self?.dismiss(job)
            }
        }
    }

    struct QuitConfirmation {
        let runMessage: String

        var message: String {
            runMessage + "\n\nRuns started from the command line, GitHub Actions jobs and archives the coordinator has accepted keep going."
        }

        init?(stages: [RemoteOperationProgress.ResultStage?]) {
            guard !stages.isEmpty else { return nil }
            func runs(_ count: Int) -> String { count == 1 ? "1 run" : "\(count) runs" }
            let stopping = stages.count { $0 == nil }
            let receiving = stages.count { $0 == .receiving }
            let saving = stages.count { $0 == .unpacking }
            var lines: [String] = []
            if stopping > 0 {
                lines.append("\(runs(stopping)) you started will stop.")
            }
            if receiving > 0 {
                let seconds = RemoteOperation.keepaliveTimeout.components.seconds
                lines.append("Results for \(runs(receiving)) are still downloading. Incomplete downloads are discarded after \(seconds) seconds.")
            }
            if saving > 0 {
                lines.append("XcodeHomeRunner will finish saving results for \(runs(saving)) before quitting.")
            }
            runMessage = lines.joined(separator: "\n\n")
        }
    }

    var activeJobs: [ClientJob] { jobs.filter { $0.task != nil } }

    var quitConfirmation: QuitConfirmation? {
        QuitConfirmation(stages: activeJobs.map(\.stage))
    }

    func shutDown() async {
        let pending = jobs.map { job in Task { await job.finish() } }
        for task in pending { await task.value }
        jobs.removeAll()
    }

    func trimCompleted(for submitter: UUID, report: RunReport) {
        let ids = Set(report.runs.map(\.id))
        removeJobs { job in
            guard job.id.client == submitter else { return false }
            if ids.contains(job.id) {
                job.appeared = true
                return false
            }
            return job.task == nil && job.appeared
        }
    }

    func dismiss(_ job: ClientJob) {
        removeJobs { $0.id == job.id && $0.task == nil }
    }

    private func removeJobs(where shouldRemove: (ClientJob) -> Bool) {
        jobs.removeAll { job in
            guard shouldRemove(job) else { return false }
            notifications?.remove(for: job.id)
            return true
        }
    }
}

@MainActor @Observable
final class ClientJob: Identifiable {
    let id: HostRun.ID
    let submittedAt = Date.now
    let plan: RunPlan
    let host: PairedMac
    private let notifications: RunNotifications?
    fileprivate var appeared = false
    private(set) var isUnopenedFailure = false
    @ObservationIgnored var isDetailVisible = false {
        didSet {
            guard isDetailVisible else { return }
            isUnopenedFailure = false
            if task == nil { notifications?.remove(for: id) }
        }
    }

    enum Phase: Sendable {
        case running(String)
        case finished(Int32, skipped: Bool)
        case failed(String, exitCode: Int32?)
        case stopped(exitCode: Int32?, skipped: Bool)
    }

    private(set) var phase = Phase.running("Preparing checkout…")
    var status: String { MacRunStatus(phase).summary }
    var exitCode: Int32? {
        if case .finished(let code, _) = phase { return code }
        return nil
    }
    var issue: String? {
        if case .failed(let issue, _) = phase { return issue }
        return nil
    }
    private(set) var task: Task<Void, Never>?
    private(set) var warning: String?
    private(set) var stage: RemoteOperationProgress.ResultStage?
    var collecting: Bool { stage != nil }
    var canStop: Bool { !collecting && task?.isCancelled == false }
    private let console = Mutex(Data())

    init(plan: RunPlan, host: PairedMac, notifications: RunNotifications?) {
        self.plan = plan
        self.host = host
        self.notifications = notifications
        id = HostRun.ID(client: host.id, submission: UUID())
    }

    var output: String { console.withLock { String(decoding: $0, as: UTF8.self) } }

    var title: String {
        let target = plan.action == .workflow ? plan.source?.lastPathComponent : plan.scheme
        return HostRun.title(action: plan.action.rawValue, target: target)
    }

    var projectName: String? {
        plan.action == .workflow ? nil : plan.source?.lastPathComponent
    }

    func stop() {
        guard canStop else { return }
        phase = .running("Stopping…")
        task?.cancel()
    }

    // After disconnection or quit there is no longer a window in which to cancel a stalled transfer.
    func finish() async {
        guard let task else { return }
        if !collecting { stop() }
        let deadline = Task {
            do { try await Task.sleep(for: RemoteOperation.keepaliveTimeout) } catch { return }
            cancelTransfer()
        }
        defer { deadline.cancel() }
        await task.value
    }

    func cancelTransfer() {
        guard stage == .receiving else { return }
        task?.cancel()
    }

    /// The monitor and dispatch use separate connections, scoped to this submission and its ephemeral key.
    private func listen(on settings: HostSettingsModel, ready: AsyncThrowingStream<NWEndpoint, any Error>.Continuation) async {
        do {
            try await HostLink.listen(
                key: host.pairing.symmetricKey, identity: id.client.uuidString, advertising: nil,
                localEndpoint: .hostPort(host: "127.0.0.1", port: .any),
                ready: { ready.yield(.hostPort(host: "127.0.0.1", port: $0)) },
                waiting: { ready.finish(throwing: $0) }, connected: { _ in }
            ) { [id] request, reply, next in
                guard await settings.management.coordinator == nil, await settings.management.hostID == id.client else {
                    return try await reply(.refused("The coordinator changed."))
                }
                let operation: RemoteOperation
                let download: Bool
                switch request {
                case .operation(.monitorSubmission(let submission, let token)) where submission == id.submission:
                    return try await settings.operations.holdSubmission(submission, from: id.client, token: token, next: next, reply: reply)
                case .operation(.dispatch(let build, let allowDownload)) where build.submission?.id == id.submission:
                    guard case .xcode = build.command else { throw HostLinkError.unexpectedReply }
                    operation = build
                    download = allowDownload
                case .operation(.workflow(let workflow, true)) where workflow.submission?.id == id.submission:
                    guard case .workflow = workflow.command else { throw HostLinkError.unexpectedReply }
                    operation = workflow
                    download = false
                default:
                    return try await reply(.refused("This connection accepts only the local run."))
                }
                try await settings.dispatch(operation, from: id.client, includingManagedMacs: true,
                                            allowRuntimeDownload: download, next: next, reply: reply)
            }
            ready.finish()
        } catch { ready.finish(throwing: error) }
    }

    func start(installation: HostInstallation = .init(), local: HostSettingsModel? = nil,
               endpoint: @escaping @Sendable (PairedMac) async throws -> NWEndpoint = RemoteOperationClient.find) {
        do {
            guard try !installation.isUpdatingHost() else { throw HostAvailability.busy }
        } catch {
            phase = .failed(error.localizedDescription, exitCode: nil)
            return
        }
        task = Task {
            // Receiving or saving results can fail after the command has exited.
            var commandExit: (code: Int32, workflowSkipped: Bool?)?
            let completion: Phase
            var listener: Task<Void, Never>?
            do {
                let input = try plan.invocation()
                if let source = plan.source { _ = try source.checkResourceIsReachable() }
                let checkout = try await Checkout.containing(input.directory)
                if plan.action != .workflow, let source = plan.source { try await checkout.requireBuildSource(source) }
                try Task.checkCancellation()
                let file = LocalRun.file(for: id, in: installation)
                do { try LocalRun(folders: nil, plan: plan).save(to: file) }
                catch { warning = "Could not save the options for Run Again. " + error.localizedDescription }
                let destination: @Sendable (PairedMac) async throws -> NWEndpoint
                if let local {
                    let (addresses, ready) = AsyncThrowingStream<NWEndpoint, any Error>.makeStream()
                    listener = Task { await listen(on: local, ready: ready) }
                    let address = try await HostLink.within(HostLink.requestTimeout) {
                        var iterator = addresses.makeAsyncIterator()
                        guard let address = try await iterator.next() else { throw CancellationError() }
                        return address
                    }
                    destination = { _ in address }
                } else {
                    destination = endpoint
                }
                let code = try await RemoteOperationClient.run(
                    input.command, in: checkout, host: host,
                    outputDirectory: checkout.root.appending(path: "XcodeRunnerOutput"),
                    repositoryEnvironment: plan.repositoryEnvironment, endpoint: destination,
                    submissionID: id.submission,
                    exited: { commandExit = ($0, $1) },
                    resultStage: { stage in
                        self.stage = stage
                        self.phase = .running(stage == .receiving ? "Receiving results…" : "Saving results…")
                    },
                    received: { [plan] folders in try LocalRun(folders: folders, plan: plan).save(to: file) },
                    progress: { text in
                        Task { @MainActor in
                            if text.hasPrefix("Warning:") { self.warning = text }
                            else if !self.collecting, self.task?.isCancelled == false { self.phase = .running(text) }
                        }
                    }, output: { bytes in
                        self.console.withLock { buffer in
                            buffer.append(bytes.suffix(32_768))
                            if buffer.count > 32_768 { buffer.removeFirst(buffer.count - 32_768) }
                        }
                    })
                completion = .finished(code, skipped: commandExit?.workflowSkipped == true)
            } catch {
                completion = Task.isCancelled
                    ? .stopped(exitCode: commandExit?.code, skipped: commandExit?.workflowSkipped == true)
                    : .failed(error.localizedDescription, exitCode: commandExit?.code)
            }
            listener?.cancel()
            await listener?.value
            phase = completion
            task = nil
            let status = MacRunStatus(completion)
            isUnopenedFailure = status.failed && !Task.isCancelled && !isDetailVisible && plan.action != .archive
            if let notifications, let notification = RunNotification(
                preference: notifications.preference, id: id, title: title, action: plan.action,
                exitCode: commandExit?.code, workflowSkipped: commandExit?.workflowSkipped == true, hasIssue: issue != nil,
                isCancelled: Task.isCancelled, isDetailVisible: isDetailVisible
            ) {
                await notifications.post(notification)
            }
        }
    }
}

struct NewRunView: View {
    @State var plan: RunPlan
    let archive: ArchiveModel
    let archived: (UUID) -> Void
    let finish: (RunPlan?) throws -> Void
    @State private var busy = false
    @State private var error: String?

    private var environments: [RepositoryEnvironmentSelection] {
        let repositories = archive.coordinator.currentGitHub?.environmentRepositories(in: .privateRunners) ?? []
        return repositories.map(RepositoryEnvironmentSelection.init)
    }

    private var unavailable: RepositoryEnvironmentSelection? {
        guard let selected = plan.repositoryEnvironment, !environments.contains(selected) else { return nil }
        return selected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text("New Run").font(.title2.bold())
                    Text(plan.action == .archive ? "Use a commit from the private repository." : "Run on a Mac managed by \(archive.coordinator.name).")
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: plan.action == .archive ? "shippingbox" : plan.action == .test ? "testtube.2" :
                        plan.action == .workflow ? "arrow.triangle.branch" : "hammer")
                    .font(.title2).foregroundStyle(.tint)
            }
            Picker("Action", selection: $plan.action) {
                ForEach(RunPlan.Action.allCases, id: \.self) { Text($0.rawValue.capitalized) }
            }
            .pickerStyle(.segmented).labelsHidden().disabled(busy)
            .onChange(of: plan.action) { previous, current in
                error = nil
                if previous == .workflow || current == .workflow { plan.source = nil }
            }
            if plan.action == .archive {
                ArchiveComposer(model: archive, finish: { id in
                    if let id { archived(id) } else { cancel() }
                }, busy: $busy, initial: plan.archiveRepository)
            } else {
                Form {
                    LabeledContent(plan.action == .workflow ? "Workflow" : "Project") {
                        Text(plan.source.map { ($0.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath } ?? (plan.action == .workflow ? "Choose a YAML file" : "Workspace, project or Package.swift"))
                            .truncationMode(.middle).lineLimit(1).help(plan.source?.path ?? "")
                        Button("Choose…") { chooseSource() }.padding(.leading, 8)
                    }
                    if plan.action == .workflow {
                        Picker("Event", selection: $plan.event) {
                            Text("workflow_dispatch").tag("workflow_dispatch")
                            Text("push").tag("push")
                            Text("pull_request").tag("pull_request")
                        }
                        if plan.event == "pull_request" {
                            TextField("Base branch", text: $plan.base, prompt: Text("Default branch"))
                        }
                    } else {
                        TextField("Scheme", text: $plan.scheme, prompt: Text("Shared scheme"))
                        TextField("Destination", text: $plan.destination, prompt: Text("platform=macOS"))
                        TextField("Configuration", text: $plan.configuration, prompt: Text("Scheme default"))
                        if plan.action == .test {
                            TextField("Test plan", text: $plan.testPlan, prompt: Text("Scheme default"))
                            TextField("Only testing", text: $plan.onlyTesting, prompt: Text("TestTarget/TestClass/testName"))
                        }
                    }
                    Picker("Repository environment", selection: $plan.repositoryEnvironment) {
                        Text("Off").tag(RepositoryEnvironmentSelection?.none)
                        if let unavailable {
                            Text("\(unavailable.name) (Unavailable)").tag(Optional(unavailable)).disabled(true)
                        }
                        ForEach(environments, id: \.self) { option in
                            Text(option.name).tag(Optional(option))
                        }
                    }
                }
                if plan.repositoryEnvironment != nil {
                    Text("Only use trusted code. The runner and checkout get this repository’s XcodeHomeRunner values. Runs with secrets return logs only, without result bundles or artifacts.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("This sends the current Git checkout, including uncommitted changes and unignored new files, to a runner managed by \(archive.coordinator.name).")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { cancel() }.keyboardShortcut(.cancelAction)
                    Button("Start \(plan.action.rawValue.capitalized)") {
                        do {
                            _ = try plan.invocation()
                            try finish(plan)
                        } catch { self.error = error.localizedDescription }
                    }.keyboardShortcut(.defaultAction).disabled(plan.source == nil || unavailable != nil)
                }
            }
        }.padding(24).frame(width: 566)
    }

    private func cancel() {
        do { try finish(nil) } catch { self.error = error.localizedDescription }
    }

    private func chooseSource() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.showsHiddenFiles = plan.action == .workflow
        panel.allowsMultipleSelection = false
        panel.message = plan.action == .workflow ? "Choose a workflow YAML file in a Git checkout." :
            "Choose an .xcworkspace, .xcodeproj or Package.swift in a Git checkout."
        panel.directoryURL = plan.source?.deletingLastPathComponent()
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        error = nil
        plan.source = file
        if plan.action != .workflow {
            plan.scheme = file.lastPathComponent == "Package.swift"
                ? file.deletingLastPathComponent().lastPathComponent : file.deletingPathExtension().lastPathComponent
        }
    }
}

struct JobStatusView: View {
    let job: ClientJob
    let run: HostRun?
    @State private var confirmingCancellation = false

    @ViewBuilder private var transferAction: some View {
        if job.stage == .receiving {
            Button("Cancel Transfer…") { confirmingCancellation = true }
                .confirmationDialog("Discard the incomplete results?", isPresented: $confirmingCancellation) {
                    Button("Cancel Transfer", role: .destructive) { job.cancelTransfer() }
                } message: {
                    Text("The runner has finished. Cancelling the transfer discards the partial download.")
                }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let task = job.task {
                if let run, run.state != .running || job.collecting || task.isCancelled {
                    LabeledContent(job.status) { transferAction }
                } else {
                    transferAction
                }
            }
            if let issue = job.issue { Text(issue).foregroundStyle(.red) }
            if let warning = job.warning { Text(warning).foregroundStyle(.orange) }
            DisclosureGroup("Console") {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    ScrollView {
                        Text(job.output).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .defaultScrollAnchor(.bottom).frame(height: 140)
                }
            }
        }
    }
}

extension HostRun {
    func submittingMac(for pairingID: HostPairing.ID) -> String {
        guard id.client != pairingID else { return client }
        // HostPane.macName uses "This Mac" when the submitting Mac has no name.
        let name = client.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "This Mac" ? "another Mac" : client
    }

    func stopInstructions(for pairingID: HostPairing.ID, hasClientJob: Bool, local: LocalRun?) -> String? {
        guard !hasClientJob, finishedAt == nil, state != .collecting else { return nil }
        if id.client != pairingID {
            return "This run started from \(submittingMac(for: pairingID)). To stop it, use that Mac."
        }
        // A saved plan identifies a paired Mac run. Results can arrive before the next history update.
        guard local == nil else { return nil }
        return "This run started outside the app on this Mac. To stop it, cancel the original command or task."
    }
}

@MainActor @Observable
final class RunResults {
    private let index: URL
    private(set) var local: LocalRun?
    private(set) var error: String?
    private(set) var folders: [ResultFolder] = []
    private struct State: Equatable {
        let failed: Bool
        let finished: Bool
        let running: Bool
        let revision: Int
    }
    @ObservationIgnored private var state: State?

    init(id: HostRun.ID, installation: HostInstallation = .init()) {
        index = LocalRun.file(for: id, in: installation)
    }

    func update(failed: Bool, finished: Bool, running: Bool, revision: Int) {
        let next = State(failed: failed, finished: finished, running: running, revision: revision)
        guard state != next else { return }
        state = next
        refresh()
    }

    func refresh() {
        guard let state else { return }
        do {
            local = try LocalRun.read(from: index)
            error = nil
            folders = (local?.folders ?? []).map { url in
                let folder = folders.first { $0.folder == url && $0.failed == state.failed }
                    ?? ResultFolder(folder: url, failed: state.failed)
                folder.refresh()
                return folder
            }
        } catch {
            for folder in folders { folder.stop() }
            folders = []
            local = nil
            self.error = error.localizedDescription
        }
    }

    func stop() {
        state = nil
        for folder in folders { folder.stop() }
    }
}

@MainActor @Observable
final class ResultFolder {
    let folder: URL
    let failed: Bool
    private(set) var result: Result<ResultFolderView.Contents, ResultFolderView.ReadFailure>?
    private(set) var openFailure: String?
    private let read = RefreshTask()
    var isLoading: Bool { result == nil && read.isRunning }

    init(folder: URL, failed: Bool) {
        self.folder = folder
        self.failed = failed
    }

    func stop() { read.stop() }

    func open(_ file: URL, using openFile: (URL) -> Bool = NSWorkspace.shared.open) {
        if !openFile(file) { openFailure = "Could not open \(file.lastPathComponent)." }
    }

    func refresh() {
        read.start { [weak self, folder, failed] in
            do {
                let contents = try await ResultFolderView.contents(of: folder, failed: failed)
                try Task.checkCancellation()
                self?.openFailure = nil
                self?.result = .success(contents)
            } catch {
                if !Task.isCancelled { self?.result = .failure(.init(error)) }
            }
        }
    }
}

struct RunResultsView: View {
    let run: HostRun
    let submitter: UUID
    let job: ClientJob?
    let result: RunResults?
    let transferStopped: Bool
    private var local: LocalRun? { result?.local }
    private var error: String? { result?.error }

    var body: some View {
        Section("Results") {
            if transferStopped { Text("Transfer stopped") }
            if error == nil, let instructions = run.stopInstructions(for: submitter, hasClientJob: job != nil, local: local) {
                Text(instructions).foregroundStyle(.secondary)
            }
            if run.id.client != submitter {
                Text("Logs and result files stay on \(run.submittingMac(for: submitter)).").foregroundStyle(.secondary)
            } else {
                if let job {
                    JobStatusView(job: job, run: run)
                } else if error == nil, local?.usedCommandLine == true {
                    Text("This run started from the command line. To run it again, repeat the command.")
                        .foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(.secondary) }
                if let folders = local?.folders {
                    if folders.isEmpty {
                        Text("The runner returned no result files.").foregroundStyle(.secondary)
                    }
                    ForEach(result?.folders ?? [], id: \.folder) { folder in
                        ResultFolderView(model: folder)
                    }
                } else if !transferStopped, run.finishedAt != nil && job?.task == nil && job?.issue == nil && error == nil {
                    Text("No results were found for this run. In Finder, check XcodeRunnerOutput in your checkout or the output folder you chose.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct ResultFolderView: View {
    let model: ResultFolder
    private var folder: URL { model.folder }
    typealias Contents = (files: [URL], issues: [String], workflow: WorkflowSummary?)

    enum ReadFailure: Error, Equatable {
        case missing
        case unreadable(String)

        init(_ error: any Error) {
            switch error {
            case CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile:
                self = .missing
            case CocoaError.fileReadNoPermission:
                self = .unreadable("You don’t have permission to view its contents.")
            default:
                self = .unreadable((error as NSError).localizedFailureReason ?? error.localizedDescription)
            }
        }
    }

    var body: some View {
        if case .success(let contents) = model.result {
            if let openFailure = model.openFailure { Text(openFailure) }
            if let workflow = contents.workflow {
                LabeledContent("Workflow", value: workflow.status.capitalized)
                ForEach(workflow.jobs.enumerated(), id: \.offset) { _, job in
                    let status = Self.jobStatus(job)
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(job.name) {
                            Label(status.title, systemImage: status.symbol).foregroundStyle(status.tint)
                        }
                        if job.status == "failure" {
                            if let step = job.step { Text(step).fontWeight(.medium) }
                            if let message = job.message {
                                Text(message).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                        if let cache = job.compilationCache {
                            LabeledContent("\(job.name) cache hits", value: cache.summary).monospacedDigit()
                        }
                    }
                }
            }
            ForEach(contents.issues.indices, id: \.self) { index in
                Label(contents.issues[index], systemImage: "xmark.circle").foregroundStyle(.red)
            }
            ForEach(contents.files, id: \.self) { file in
                Button(file.lastPathComponent, systemImage: file.pathExtension == "log" ? "doc.text" : "folder") {
                    if file.lastPathComponent == "artifacts" { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    else { model.open(file) }
                }
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            if case .failure(.missing) = model.result {
                Text("The result files are no longer on this Mac.")
                Text(folder.path(percentEncoded: false)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } else if model.result != nil {
                if case .failure(.unreadable(let reason)) = model.result {
                    Text("Couldn’t read the results folder. \(reason)")
                }
                Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            } else if model.isLoading {
                ProgressView().controlSize(.small)
            }
            if case .failure = model.result {
                Button("Check Again") { model.refresh() }
            }
        }
    }

    static func jobStatus(_ job: WorkflowSummary.Job) -> (title: String, symbol: String, tint: Color) {
        switch job.status {
        case "success": ("Succeeded", HostRun.State.succeeded.symbol, HostRun.State.succeeded.tint)
        case "failure" where job.allowedFailure == true: ("Allowed failure", "exclamationmark.triangle", .orange)
        case "failure": ("Failed", HostRun.State.failed.symbol, HostRun.State.failed.tint)
        case "skipped": ("Skipped", "forward.end.circle", .secondary)
        default: ("Incomplete", HostRun.State.interrupted.symbol, HostRun.State.interrupted.tint)
        }
    }

    @concurrent nonisolated static func contents(of folder: URL, failed: Bool) async throws -> Contents {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { ["log", "xcresult"].contains($0.pathExtension) || ["summary.json", "artifacts"].contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var issues: [String] = []
        var workflow: WorkflowSummary?
        do {
            if let summary = files.first(where: { $0.lastPathComponent == "summary.json" }) {
                let report = try JSONDecoder().decode(WorkflowSummary.self, from: Data(contentsOf: summary))
                workflow = report
                if let message = report.message { issues.append(message) }
            } else if failed, let log = files.first(where: { $0.lastPathComponent == "xcodebuild.log" }) {
                for try await line in log.lines {
                    try Task.checkCancellation()
                    if line.hasPrefix("error:") || line.contains(" error: ") ||
                        (line.contains("Test Case ") && line.contains(" failed")) || line.contains("✘ Test ") {
                        issues.append(String(line.prefix(512)))
                        if issues.count == 5 { break }
                    }
                }
            }
        } catch {
            issues.append("Could not read diagnostics. " + error.localizedDescription)
        }
        return (files, issues, workflow)
    }
}
