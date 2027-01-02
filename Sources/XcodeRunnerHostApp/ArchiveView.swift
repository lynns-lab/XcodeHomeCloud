import DistributionKit
import SwiftUI
import XcodeRunnerHostProtocol

@MainActor @Observable
final class ArchiveModel {
    let coordinator: CoordinatorSource
    var repository: Int? {
        didSet {
            guard oldValue != repository else { return }
            environment = nil
            if repository == nil {
                read.stop()
                issue = nil
            } else {
                refresh(fetchNumber: false)
            }
        }
    }
    private(set) var plan: ArchivePlan?
    var isPrepared: Bool { plan != nil && !fetching }
    var upload = false
    var internalOnly = false
    var issue: String?
    var fetching: Bool { read.isRunning }
    private(set) var environment: SigningEnvironment? {
        didSet { if plan?.environment != environment { plan = nil } }
    }
    private let read = RefreshTask()

    init(coordinator: CoordinatorSource) {
        self.coordinator = coordinator
    }

    func refresh(fetchNumber: Bool = true) {
        guard let repository else { return }
        read.start { [weak self] in await self?.prepare(repository, fetchNumber: fetchNumber) }
    }

    func stop() { repository = nil }

    private func preference(_ repository: Int) -> String { "distribution.\(coordinator.submitterID).\(repository)" }

    func changeSigning(_ request: DistributionRequest, for repository: Int) async throws {
        let report = try await coordinator.distribution(request)
        guard self.repository == repository else { return }
        read.stop()
        environment = report.environments.first { $0.id == repository }
    }

    func start(_ proposal: ArchivePlan) async throws {
        _ = try await coordinator.distribution(.start(proposal))
        UserDefaults.standard.set(proposal.delivery.rawValue, forKey: preference(proposal.environment.id))
    }

    private func prepare(_ repository: Int, fetchNumber: Bool) async {
        issue = nil
        let mode = UserDefaults.standard.string(forKey: preference(repository))
        upload = mode == Delivery.internalOnly.rawValue || mode == Delivery.standard.rawValue
        internalOnly = mode == Delivery.internalOnly.rawValue
        do {
            let report = try await coordinator.distribution(.list)
            try Task.checkCancellation()
            environment = report.environments.first { $0.id == repository }
        } catch {
            guard !Task.isCancelled else { return }
            environment = nil
            issue = error.localizedDescription
            return
        }
        guard environment != nil else {
            issue = coordinator.canAdminister ? "Choose Set Up Signing to configure iOS Release."
                : "Ask an Admin to configure signing and allow this Mac to request TestFlight operations."
            return
        }
        guard fetchNumber else { return }
        do {
            let prepared = try await coordinator.distribution(.prepare(repository))
            try Task.checkCancellation()
            guard let proposal = prepared.plan, proposal.environment.id == repository else { throw HostLinkError.unexpectedReply }
            environment = proposal.environment
            plan = proposal
        } catch {
            guard !Task.isCancelled else { return }
            plan = nil
            issue = error.localizedDescription
        }
    }
}

struct ArchiveComposer: View {
    @Bindable var model: ArchiveModel
    let finish: (UUID?) -> Void
    @Binding var busy: Bool
    var initial: Int?
    @State private var confirmation: ArchivePlan?
    @State private var setup = false
    @State private var starting: Task<Void, Never>?

    private var repositories: [GitHubRepository] {
        guard let github = model.coordinator.currentGitHub, github.coordinatorName == nil else { return [] }
        return github.repositories(in: .privateRunners).filter { github.savedRepositoryIDs.contains($0.id) }
    }

    private var selection: GitHubRepository? { repositories.first { $0.id == model.repository } }
    private var destination: Delivery { model.upload ? model.internalOnly ? .internalOnly : .standard : .archive }

    var body: some View {
        Form {
            Section("Source · Private") {
                if repositories.isEmpty {
                    Text("Save a private repository under Repositories before archiving.")
                } else {
                    Picker("Repository", selection: $model.repository) {
                        Text("Choose a repository").tag(Int?.none)
                        ForEach(repositories) { Text($0.fullName).tag(Optional($0.id)) }
                    }
                    if let environment = model.environment {
                        LabeledContent("Branch", value: environment.branch)
                        LabeledContent("Scheme", value: "\(environment.scheme) · Release · iOS")
                    }
                    if let plan = model.plan { LabeledContent("Commit", value: String(plan.commit.prefix(12))).textSelection(.enabled) }
                }
            }
            if let selection {
                Section("Signing") {
                    if let environment = model.environment {
                        LabeledContent("Team ID", value: environment.teamID)
                        LabeledContent("Bundle ID", value: environment.bundleID)
                    }
                    Button(model.environment == nil ? "Set Up Signing…" : "View Signing…") { setup = true }
                        .disabled(model.environment == nil && !model.coordinator.canAdminister)
                        .sheet(isPresented: $setup) {
                            VStack(spacing: 0) {
                                SigningView(repository: selection, settings: nil, remote: model.environment, coordinator: model.coordinator) { request in
                                    try await model.changeSigning(request, for: selection.id)
                                }
                                Button("Done") { setup = false; model.refresh(fetchNumber: false) }.keyboardShortcut(.defaultAction)
                                    .padding()
                            }
                            .presentationSizing(.form)
                        }
                }
            }
            if let plan = model.plan, plan.environment.id == model.repository {
                Section("Delivery") {
                    Picker("Destination", selection: $model.upload) {
                        Text("Archive Only").tag(false)
                        Text("TestFlight").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                    if model.upload {
                        Toggle("Internal testing only", isOn: $model.internalOnly).toggleStyle(.checkbox)
                        Text(model.internalOnly ? "This build cannot be used for external testing or App Store distribution."
                             : "This build can also be submitted for external testing or App Review later.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    LabeledContent("Version and build", value: plan.version)
                    LabeledContent("Archive runner", value: "Automatic · Private")
                    LabeledContent("Signing Mac", value: model.coordinator.name)
                }
            }
            if model.fetching && model.plan == nil { ProgressView("Loading release information…") }
            if let issue = model.issue { ErrorText(issue) }
        }
        .formStyle(.grouped)
        .frame(minHeight: 300, idealHeight: 420)
        .disabled(busy)
        .onChange(of: repositories, initial: true) {
            if selection == nil { model.repository = repositories.first(where: { $0.id == initial })?.id ?? repositories.first?.id }
        }
        .onDisappear { model.stop() }
        .sheet(item: $confirmation) { proposal in
            UploadReview(plan: proposal, existing: false, runner: model.coordinator.name) { confirmation = nil } submit: { accepted in
                confirmation = nil
                start(accepted)
            }
        }
        HStack {
            Button("Get Build Number", systemImage: "arrow.clockwise") { model.refresh() }.disabled(busy || model.fetching)
            Spacer()
            Button("Cancel", role: .cancel) {
                if let starting { starting.cancel() } else { finish(nil) }
            }.keyboardShortcut(.cancelAction).disabled(busy && starting == nil)
            Button(model.upload ? "Archive & Upload…" : "Create Archive") {
                guard var proposal = model.plan else { return }
                proposal.delivery = destination
                if model.upload { confirmation = proposal } else { start(proposal) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(busy || !model.isPrepared || selection?.id != model.plan?.environment.id)
        }
        .padding(.horizontal)
    }

    private func start(_ proposal: ArchivePlan) {
        guard !busy else { return }
        busy = true
        starting = Task {
            defer { busy = false; starting = nil }
            do {
                try await model.start(proposal)
                finish(proposal.id)
            } catch is CancellationError {
                finish(nil)
            } catch { model.issue = error.localizedDescription + " Check Runs before starting a new archive." }
        }
    }
}

private struct UploadReview: View {
    @State var plan: ArchivePlan
    let existing: Bool
    let runner: String
    let cancel: () -> Void
    let submit: (ArchivePlan) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing ? "Upload archive to TestFlight?" : "Archive and upload to TestFlight?").font(.title2.bold())
            let env = plan.environment
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow { Text("App"); Text("\(env.scheme) \(plan.version)") }
                GridRow { Text("Repository"); Text(env.repository) }
                GridRow { Text("Source"); Text("\(env.branch) · \(plan.commit.prefix(12))") }
                GridRow { Text("Bundle ID"); Text(env.bundleID) }
                GridRow { Text("Team ID"); Text(env.teamID) }
                GridRow { Text("App ID"); Text(env.appID) }
                GridRow { Text("Signing Mac"); Text(runner) }
            }.textSelection(.enabled)
            if plan.delivery == .archive {
                Text("Choose how this build can be used.")
                Picker("Distribution", selection: $plan.delivery) {
                    Text("Choose…").tag(Delivery.archive)
                    Text("Standard").tag(Delivery.standard)
                    Text("Internal testing only").tag(Delivery.internalOnly)
                }
            } else {
                Text(plan.delivery.label).bold()
            }
            if plan.delivery == .internalOnly {
                Text("Internal-only builds cannot be used for external testing or App Store distribution.")
            }
            Text("Internal groups with automatic distribution may receive this build.").foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(existing ? "Upload" : "Archive & Upload") { submit(plan) }
                    .disabled(plan.delivery == .archive)
            }
        }
        .padding().frame(width: 460)
    }
}

struct DistributionDetail: View {
    let run: DistributionRun
    let model: ClientWindowModel
    let coordinator: CoordinatorSource
    let present: (RunPlan) -> Void
    @State private var confirmation: ArchivePlan?
    @State private var busy = false
    @State private var issue: String?

    var body: some View {
        let env = run.plan.environment
        Form {
            ArchiveDetails(run: run, signingMac: coordinator.name) {
                _ = try await coordinator.distribution(.cancel(run.id))
                model.refresh()
            } loadOutput: {
                let report = try await coordinator.distribution(.output(run.id))
                guard let output = report.output else { throw HostLinkError.unexpectedReply }
                return output
            }
            if let issue { ErrorText(issue) }
            Section {
                if run.canUpload && run.expires > Date() {
                    Button(run.stage == .failed ? "Retry Upload…" : "Upload to TestFlight…") { confirmation = run.plan }
                }
                if run.stage.checksApple {
                    Button("Check Status") { perform(.check(run.id)) }
                    if run.stage == .unknown { Text("Check whether Apple received this build before starting a new one.") }
                }
                if let url = run.appURL { Link("View in App Store Connect", destination: url) }
                Button("New Archive…") { present(RunPlan(action: .archive, archiveRepository: env.id)) }
                    .disabled(coordinator.managedBy != nil)
            }.disabled(busy)
        }
        .formStyle(.grouped).textSelection(.enabled)
        .sheet(item: $confirmation) { plan in
            UploadReview(plan: plan, existing: true, runner: coordinator.name) { confirmation = nil } submit: { proposal in
                confirmation = nil
                perform(.upload(proposal.id, proposal.delivery))
            }
        }
    }

    private func perform(_ request: DistributionRequest) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await coordinator.distribution(request)
                issue = nil
                model.refresh()
            } catch { issue = error.localizedDescription }
        }
    }
}

struct ArchiveDetails: View {
    let run: DistributionRun
    let signingMac: String
    let cancel: () async throws -> Void
    let loadOutput: () async throws -> String
    @State private var cancelling = false
    @State private var showingOutput: ArchiveOutputModel?
    @State private var issue: String?

    var body: some View {
        let env = run.plan.environment
        Section(run.title) {
            LabeledContent("Status", value: run.status)
            if let date = run.checkedAt { LabeledContent("Last checked", value: date.formatted()) }
            if let reasons = run.waitingReasons, !reasons.isEmpty {
                Text(reasons.joined(separator: "\n")).foregroundStyle(.secondary)
            }
            LabeledContent("App", value: env.bundleID)
            LabeledContent("Team", value: env.teamID)
            LabeledContent("Commit", value: String(run.plan.commit.prefix(12)))
            LabeledContent("Branch", value: env.branch)
            LabeledContent("Archive runner", value: run.runner ?? "Automatic · Private")
            LabeledContent("Signing Mac", value: signingMac)
            LabeledContent("Destination", value: run.plan.delivery.label)
            LabeledContent("Upload attempts", value: String(run.attempts))
            if let message = run.message {
                if run.cancelled == true { Text(message).foregroundStyle(.secondary) }
                else { ErrorText(message) }
            }
            if let output = run.output {
                Button("View Output…") { showingOutput = ArchiveOutputModel(load: loadOutput) }
                    .sheet(item: $showingOutput) { model in
                        ArchiveOutputView(output: output, model: model)
                    }
            }
            if let warning = run.cleanupWarning { ErrorText(warning) }
            if run.canCancel {
                Button(run.stage == .preparing ? "Cancel Upload" : "Cancel Archive", role: .destructive) {
                    Task {
                        cancelling = true
                        defer { cancelling = false }
                        do { try await cancel() }
                        catch { issue = error.localizedDescription }
                    }
                }.disabled(cancelling)
            }
            if let issue { ErrorText(issue) }
            if run.digest != nil {
                LabeledContent("Archive", value: run.removed ? "Removed" : "Expires \(run.expires.formatted())")
            }
        }
    }
}

@MainActor @Observable
final class ArchiveOutputModel: Identifiable {
    private let load: () async throws -> String
    private(set) var text: String?
    private(set) var issue: String?
    private let read = RefreshTask()

    init(load: @escaping () async throws -> String) {
        self.load = load
        refresh()
    }

    func refresh() {
        issue = nil
        read.start { [weak self, load] in
            do {
                let text = try await load()
                try Task.checkCancellation()
                self?.text = text
            } catch { if !Task.isCancelled { self?.issue = error.localizedDescription } }
        }
    }
}

private struct ArchiveOutputView: View {
    let output: ArchiveOutput
    let model: ArchiveOutputModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading) {
                Text("Output · \(output.step)").font(.title2.bold())
                if output.truncated {
                    Text("Only the last 64 KB of output was saved.").foregroundStyle(.secondary)
                }
            }
            .padding()
            Group {
                if let text = model.text {
                    ScrollView([.horizontal, .vertical]) {
                        Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                            .padding(.horizontal)
                    }
                } else if let issue = model.issue {
                    VStack(alignment: .leading) {
                        ErrorText(issue)
                        Button("Try Again") { model.refresh() }
                    }
                    .padding(.horizontal)
                } else {
                    ProgressView("Loading output…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(minWidth: 620, minHeight: 400)
    }
}
