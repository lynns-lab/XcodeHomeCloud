import DistributionKit
import SwiftUI
import XcodeRunnerHostProtocol

struct ArchiveComposer: View {
    let host: PairedMac
    let pairing: PairedMacs
    let finish: (UUID?) -> Void
    @Binding var busy: Bool
    var initial: Int?
    @State private var repository: Int?
    @State private var plan: ArchivePlan?
    @State private var upload = false
    @State private var internalOnly = false
    @State private var issue: String?
    @State private var fetching = false
    @State private var refresh = 0
    @State private var confirmation: ArchivePlan?
    @State private var setup = false
    @State private var environment: SigningEnvironment?

    private var repositories: [GitHubRepository] {
        guard let github = pairing.answer(of: host.id)?.github, github.managerName == nil else { return [] }
        return github.repositories(in: .privateRunners).filter { github.savedRepositoryIDs.contains($0.id) }
    }

    private var selection: GitHubRepository? { repositories.first { $0.id == repository } }
    private var destination: Delivery { upload ? internalOnly ? .internalOnly : .standard : .archive }

    var body: some View {
        Form {
            Section("Source · Private") {
                if repositories.isEmpty {
                    Text("Save a private repository under Repositories before archiving.")
                } else {
                    Picker("Repository", selection: $repository) {
                        Text("Choose a repository").tag(Int?.none)
                        ForEach(repositories) { Text($0.fullName).tag(Optional($0.id)) }
                    }
                    if let environment {
                        LabeledContent("Branch", value: environment.branch)
                        LabeledContent("Scheme", value: "\(environment.scheme) · Release · iOS")
                    }
                    if let plan { LabeledContent("Commit", value: String(plan.commit.prefix(12))).textSelection(.enabled) }
                }
            }
            if let selection {
                Section("Signing") {
                    if let environment {
                        LabeledContent("Team ID", value: environment.teamID)
                        LabeledContent("Bundle ID", value: environment.bundleID)
                    }
                    Button(environment == nil ? "Set Up Signing…" : "View Signing…") { setup = true }
                        .sheet(isPresented: $setup) {
                            VStack {
                                SigningView(repository: selection, settings: nil, remote: environment) { request in
                                    let report = try await pairing.distribution(request, on: host)
                                    environment = report.environments.first { $0.id == selection.id }
                                }
                                Button("Done") { setup = false; refresh += 1 }.keyboardShortcut(.defaultAction)
                            }.padding().frame(width: 440, height: 450)
                        }
                }
            }
            if let plan, plan.environment.id == repository {
                Section("Delivery") {
                    Picker("Destination", selection: $upload) {
                        Text("Archive Only").tag(false)
                        Text("TestFlight").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                    if upload {
                        Toggle("Internal testing only", isOn: $internalOnly).toggleStyle(.checkbox)
                        Text(internalOnly ? "This build cannot be used for external testing or App Store distribution."
                             : "This build can also be submitted for external testing or App Review later.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    LabeledContent("Version and build", value: plan.version)
                    LabeledContent("Archive runner", value: "Automatic · Private")
                    LabeledContent("Signing Mac", value: host.name)
                }
            }
            if fetching { ProgressView("Checking the commit and build number…") }
            if let issue { ErrorText(issue) }
        }
        .formStyle(.grouped).frame(height: 420).disabled(busy)
        .onChange(of: repositories, initial: true) {
            if selection == nil { repository = repositories.first(where: { $0.id == initial })?.id ?? repositories.first?.id }
        }
        .task(id: [repository, refresh]) { await prepare() }
        .sheet(item: $confirmation) { proposal in
            UploadReview(plan: proposal, existing: false, runner: host.name) { confirmation = nil } submit: { accepted in
                confirmation = nil
                start(accepted)
            }
        }
        HStack {
            Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 }.disabled(busy || fetching)
            Spacer()
            Button("Cancel", role: .cancel) { finish(nil) }.keyboardShortcut(.cancelAction).disabled(busy)
            Button(upload ? "Archive & Upload…" : "Create Archive") {
                guard var proposal = plan else { return }
                proposal.delivery = destination
                if upload { confirmation = proposal } else { start(proposal) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(busy || fetching || plan == nil || selection?.id != plan?.environment.id)
        }
    }

    private func preference(_ repository: Int) -> String { "distribution.\(host.id).\(repository)" }

    private func prepare() async {
        plan = nil
        environment = nil
        issue = nil
        guard let repository else { fetching = false; return }
        let mode = UserDefaults.standard.string(forKey: preference(repository))
        upload = mode == Delivery.internalOnly.rawValue || mode == Delivery.standard.rawValue
        internalOnly = mode == Delivery.internalOnly.rawValue
        fetching = true
        defer { if !Task.isCancelled { fetching = false } }
        do {
            let report = try await pairing.distribution(.list, on: host)
            try Task.checkCancellation()
            environment = report.environments.first { $0.id == repository }
            guard environment != nil else {
                issue = "Choose Set Up Signing to configure iOS Release."
                return
            }
            let prepared = try await pairing.distribution(.prepare(repository), on: host)
            try Task.checkCancellation()
            guard let proposal = prepared.plan, proposal.environment.id == repository else { throw HostLinkError.unexpectedReply }
            environment = proposal.environment
            plan = proposal
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }

    private func start(_ proposal: ArchivePlan) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await pairing.distribution(.start(proposal), on: host)
                UserDefaults.standard.set(proposal.delivery.rawValue, forKey: preference(proposal.environment.id))
                finish(proposal.id)
            } catch { issue = error.localizedDescription + " Check Runs before starting a new archive." }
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
        }.padding(24).frame(width: 460)
    }
}

struct DistributionDetail: View {
    let run: DistributionRun
    let model: DashboardWindowModel
    let host: PairedMac
    let present: (RunPlan) -> Void
    @State private var confirmation: ArchivePlan?
    @State private var busy = false
    @State private var issue: String?

    var body: some View {
        let env = run.plan.environment
        Form {
            ArchiveDetails(run: run, signingMac: host.name) {
                _ = try await model.pairing.distribution(.cancel(run.id), on: host)
                model.refresh += 1
            } loadOutput: {
                let report = try await model.pairing.distribution(.output(run.id), on: host)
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
            }.disabled(busy)
        }
        .formStyle(.grouped).textSelection(.enabled)
        .sheet(item: $confirmation) { plan in
            UploadReview(plan: plan, existing: true, runner: host.name) { confirmation = nil } submit: { proposal in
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
                _ = try await model.pairing.distribution(request, on: host)
                issue = nil
                model.refresh += 1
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
    @State private var showingOutput = false
    @State private var issue: String?

    var body: some View {
        let env = run.plan.environment
        Section(run.title) {
            LabeledContent("Status", value: run.status)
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
                Button("View Output…") { showingOutput = true }
                    .sheet(isPresented: $showingOutput) {
                        ArchiveOutputView(output: output, load: loadOutput)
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
            } else if let notice = run.cancellationNotice {
                Text(notice).foregroundStyle(.secondary)
            }
            if let issue { ErrorText(issue) }
            if run.digest != nil {
                LabeledContent("Archive", value: run.removed ? "Removed" : "Expires \(run.expires.formatted())")
            }
        }
    }
}

private struct ArchiveOutputView: View {
    let output: ArchiveOutput
    let load: () async throws -> String
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var issue: String?
    @State private var refresh = 0

    var body: some View {
        VStack(alignment: .leading) {
            Text("Output · \(output.step)").font(.title2.bold())
            if output.truncated {
                Text("Only the last 64 KB of output was saved.").foregroundStyle(.secondary)
            }
            if let text {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                }
            } else if let issue {
                ErrorText(issue)
                Button("Try Again") { refresh += 1 }
            } else {
                ProgressView("Loading output…")
            }
            Spacer()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding().frame(minWidth: 620, minHeight: 400)
        .task(id: refresh) {
            issue = nil
            do { text = try await load() }
            catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }
}
