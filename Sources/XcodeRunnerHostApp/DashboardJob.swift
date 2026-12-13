import AppKit
import Foundation
import Network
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
        let selector: String
        switch source.pathExtension {
        case "xcworkspace": selector = "--workspace=" + source.lastPathComponent
        case "xcodeproj": selector = "--project=" + source.lastPathComponent
        default:
            guard source.lastPathComponent == "Package.swift" else {
                throw RemoteOperationFailure("Choose an Xcode project, workspace or Package.swift.")
            }
            selector = "--package=."
        }
        guard !scheme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RemoteOperationFailure("Enter a shared scheme.")
        }
        var arguments = [action.rawValue, selector, "--scheme=" + scheme]
        if !destination.isEmpty { arguments.append("--destination=" + destination) }
        var xcode: [String] = []
        if !configuration.isEmpty { xcode += ["-configuration", configuration] }
        if action == .test {
            if !testPlan.isEmpty { xcode += ["-testPlan", testPlan] }
            if !onlyTesting.isEmpty { xcode.append("-only-testing:" + onlyTesting) }
        }
        if !xcode.isEmpty { arguments += ["--"] + xcode }
        return (directory, arguments)
    }
}

/// A local index into the submitting Mac's results. No file names from the host's shared history are opened.
struct LocalRun: Codable, Sendable {
    static let indexed = Notification.Name("lynnpd.xcodehomerunner.results-indexed")
    let folders: [URL]?
    let plan: RunPlan?

    static func file(for id: HostRun.ID, in installation: HostInstallation) -> URL {
        installation.homeDirectory.appending(path: "Library/Caches/XcodeHomeRunner/Runs")
            .appending(component: id.dashboard.uuidString).appending(component: id.submission.uuidString + ".json")
    }

    static func read(_ id: HostRun.ID) throws -> LocalRun? {
        do {
            let url = file(for: id, in: HostInstallation())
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
final class DashboardJobs: NSObject {
    private(set) var jobs: [DashboardJob] = []
    private(set) var indexRevision = 0

    override init() {
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(indexedByCLI), name: LocalRun.indexed, object: nil
        )
    }

    @objc private func indexedByCLI(_ notification: Notification) { indexRevision += 1 }

    @discardableResult
    func submit(_ plan: RunPlan, to host: PairedMac, installation: HostInstallation = .init(),
                endpoint: @escaping @Sendable (PairedMac) async throws -> NWEndpoint = RemoteOperationClient.find) -> DashboardJob {
        let job = DashboardJob(plan: plan, host: host)
        jobs.insert(job, at: 0)
        job.start(installation: installation, endpoint: endpoint)
        return job
    }

    func keepJobs(for host: PairedMac?) {
        jobs.removeAll { $0.host.id != host?.id && $0.task == nil }
        for job in jobs where job.host.id != host?.id {
            job.stop()
            Task { [weak self] in
                await job.finish()
                self?.dismiss(job)
            }
        }
    }

    func shutDown() async {
        let pending = jobs.map { job in Task { await job.finish() } }
        for task in pending { await task.value }
        jobs.removeAll()
    }

    func trimCompleted(for host: PairedMac, report: RunReport) {
        for job in jobs where job.host.id == host.id && report.runs.contains(where: { $0.id == job.id }) {
            job.appeared = true
        }
        jobs.removeAll { job in
            job.host.id == host.id && job.task == nil && job.appeared && !report.runs.contains { $0.id == job.id }
        }
    }

    func dismiss(_ job: DashboardJob) {
        jobs.removeAll { $0.id == job.id && $0.task == nil }
    }
}

@MainActor @Observable
final class DashboardJob: Identifiable {
    let id: HostRun.ID
    let plan: RunPlan
    let host: PairedMac
    var appeared = false
    private(set) var status = "Preparing checkout…"
    private(set) var task: Task<Void, Never>?
    private(set) var issue: String?
    private(set) var exitCode: Int32?
    private(set) var warning: String?
    private(set) var stage: RemoteOperationProgress.ResultStage?
    var collecting: Bool { stage != nil }
    private let console = Mutex(Data())

    init(plan: RunPlan, host: PairedMac) {
        self.plan = plan
        self.host = host
        id = HostRun.ID(dashboard: host.id, submission: UUID())
    }

    var output: String { console.withLock { String(decoding: $0, as: UTF8.self) } }

    func stop() {
        guard !collecting, let task, !task.isCancelled else { return }
        status = "Stopping…"
        task.cancel()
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

    func start(installation: HostInstallation = .init(),
               endpoint: @escaping @Sendable (PairedMac) async throws -> NWEndpoint = RemoteOperationClient.find) {
        task = Task {
            defer { task = nil }
            do {
                let input = try plan.invocation()
                if let source = plan.source { _ = try source.checkResourceIsReachable() }
                let checkout = try await Checkout.containing(input.directory)
                if plan.action != .workflow, let source = plan.source { try await checkout.requireBuildSource(source) }
                try Task.checkCancellation()
                let file = LocalRun.file(for: id, in: installation)
                do { try LocalRun(folders: nil, plan: plan).save(to: file) }
                catch { warning = "Could not save the options for Run Again. " + error.localizedDescription }
                let code = try await RemoteOperationClient.run(
                    input.command, in: checkout, host: host,
                    outputDirectory: checkout.root.appending(path: "XcodeRunnerOutput"),
                    repositoryEnvironment: plan.repositoryEnvironment, endpoint: endpoint,
                    submissionID: id.submission,
                    resultStage: { stage in
                        self.stage = stage
                        self.status = stage == .receiving ? "Receiving results…" : "Saving results…"
                    },
                    received: { [plan] folders in try LocalRun(folders: folders, plan: plan).save(to: file) },
                    progress: { text in
                        Task { @MainActor in
                            if text.hasPrefix("Warning:") { self.warning = text }
                            else if !self.collecting, self.task?.isCancelled == false { self.status = text }
                        }
                    }, output: { bytes in
                        self.console.withLock { buffer in
                            buffer.append(bytes.suffix(32_768))
                            if buffer.count > 32_768 { buffer.removeFirst(buffer.count - 32_768) }
                        }
                    })
                exitCode = code
                status = code == 0 ? (plan.action == .workflow ? "Workflow finished" : "Succeeded") : "Failed (exit \(code))"
            } catch {
                status = Task.isCancelled ? "Stopped" : "Could not complete run"
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}

struct NewRunView: View {
    let host: PairedMac
    @State var plan: RunPlan
    let pairing: PairedMacs
    let archived: (UUID) -> Void
    let finish: (RunPlan?) -> Void
    @State private var busy = false
    @State private var error: String?

    private var environments: [RepositoryEnvironmentSelection] {
        let repositories = pairing.answer(of: host.id)?.github.environmentRepositories(in: .privateRunners) ?? []
        return repositories.map(RepositoryEnvironmentSelection.init)
    }

    private var unavailable: RepositoryEnvironmentSelection? {
        guard let selected = plan.repositoryEnvironment, !environments.contains(selected) else { return nil }
        return selected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Run").font(.title2.bold())
            Picker("Action", selection: $plan.action) {
                ForEach(RunPlan.Action.allCases, id: \.self) { Text($0.rawValue.capitalized) }
            }
            .pickerStyle(.segmented).labelsHidden().disabled(busy)
            .onChange(of: plan.action) { previous, current in
                error = nil
                if previous == .workflow || current == .workflow { plan.source = nil }
            }
            if plan.action == .archive {
                ArchiveComposer(host: host, pairing: pairing, finish: { id in
                    if let id { archived(id) } else { finish(nil) }
                }, busy: $busy, initial: plan.archiveRepository)
            } else {
                Form {
                    Picker("Repository environment", selection: $plan.repositoryEnvironment) {
                        Text("Off").tag(RepositoryEnvironmentSelection?.none)
                        if let unavailable {
                            Text("\(unavailable.name) (Unavailable)").tag(Optional(unavailable)).disabled(true)
                        }
                        ForEach(environments, id: \.self) { option in
                            Text(option.name).tag(Optional(option))
                        }
                    }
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
                }
                if plan.repositoryEnvironment != nil {
                    Text("Only use trusted code. The runner and checkout get this repository’s XcodeHomeRunner values. Runs with secrets return logs only, without result bundles or artifacts.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("This sends the current Git checkout, including uncommitted changes and unignored new files, to a runner managed by \(host.name).")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { finish(nil) }.keyboardShortcut(.cancelAction)
                    Button("Start \(plan.action.rawValue.capitalized)") {
                        do {
                            _ = try plan.invocation()
                            finish(plan)
                        } catch { self.error = error.localizedDescription }
                    }.keyboardShortcut(.defaultAction).disabled(plan.source == nil || unavailable != nil)
                }
            }
        }.padding(24).frame(width: 510)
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
    let job: DashboardJob
    @State private var confirmingCancellation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if job.task != nil { ProgressView().controlSize(.small) }
                Text(job.status).fontWeight(.medium)
                Spacer()
                if let task = job.task, !job.collecting {
                    Button("Stop", role: .destructive) { job.stop() }.disabled(task.isCancelled)
                } else if job.task != nil, job.stage == .receiving {
                    Button("Cancel Transfer…") { confirmingCancellation = true }
                        .confirmationDialog("Discard the incomplete results?", isPresented: $confirmingCancellation) {
                            Button("Cancel Transfer", role: .destructive) { job.cancelTransfer() }
                        } message: {
                            Text("The runner has finished. Cancelling the transfer discards the partial download.")
                        }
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

struct RunResultsView: View {
    let run: HostRun
    let host: PairedMac
    let job: DashboardJob?
    let indexRevision: Int
    let refresh: Int
    let rerun: (RunPlan) -> Void
    @State private var local: LocalRun?
    @State private var error: String?

    var body: some View {
        Section("Results") {
            if run.id.dashboard != host.id {
                Text("Logs and result files stay on \(run.dashboard).").foregroundStyle(.secondary)
            } else {
                if let plan = job?.plan ?? local?.plan, job?.task == nil {
                    Button("Run Again…", systemImage: "arrow.clockwise") { rerun(plan) }
                }
                if let job {
                    JobStatusView(job: job)
                }
                if let error { Text(error).foregroundStyle(.secondary) }
                if let folders = local?.folders {
                    if folders.isEmpty {
                        Text("The runner returned no result files.").foregroundStyle(.secondary)
                    }
                    ForEach(folders, id: \.self) { folder in
                        ResultFolderView(folder: folder, failed: run.state == .failed, refresh: refresh)
                    }
                } else if run.finishedAt != nil && job?.task == nil && error == nil {
                    Text("No local results indexed. Check the output directory on this Mac.").foregroundStyle(.secondary)
                }
            }
        }
        .task(id: [indexRevision, refresh, job?.task == nil ? 1 : 0, run.finishedAt != nil ? 1 : 0]) {
            guard run.id.dashboard == host.id else { return }
            do {
                local = try LocalRun.read(run.id)
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct ResultFolderView: View {
    let folder: URL
    let failed: Bool
    var refresh = 0
    @State private var files: [URL] = []
    @State private var issues: [String] = []
    @State private var workflow: WorkflowSummary?
    @State private var failure: String?

    var body: some View {
        if let failure { Text(failure) }
        if let workflow {
            LabeledContent("Workflow", value: workflow.status.capitalized)
            ForEach(workflow.jobs.indices, id: \.self) { index in
                let job = workflow.jobs[index]
                if let cache = job.compilationCache {
                    LabeledContent("\(job.name) cache hits", value: cache.summary).monospacedDigit()
                }
            }
        }
        ForEach(issues.indices, id: \.self) { index in
            Label(issues[index], systemImage: "xmark.circle").foregroundStyle(.red)
        }
        ForEach(files, id: \.self) { file in
            Button(file.lastPathComponent, systemImage: file.pathExtension == "log" ? "doc.text" : "folder") {
                if file.lastPathComponent == "artifacts" { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                else if !NSWorkspace.shared.open(file) { failure = "Could not open \(file.lastPathComponent)." }
            }
        }
        Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            .task(id: [refresh, failed ? 1 : 0]) {
                do {
                    let result = try await Self.contents(of: folder, failed: failed)
                    try Task.checkCancellation()
                    failure = nil
                    files = result.files
                    issues = result.issues
                    workflow = result.workflow
                } catch {
                    guard !Task.isCancelled else { return }
                    files = []
                    workflow = nil
                    issues = []
                    failure = error.localizedDescription
                }
            }
    }

    @concurrent nonisolated static func contents(of folder: URL, failed: Bool) async throws -> (files: [URL], issues: [String], workflow: WorkflowSummary?) {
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
                for job in report.jobs where job.status == "failure" && job.allowedFailure != true {
                    issues.append([job.name, job.step, job.message].compactMap { $0 }.joined(separator: " · "))
                }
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
