import Foundation
import SwiftUI
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

struct ActionRun: Codable, Identifiable, Equatable, Sendable {
    struct Actor: Codable, Equatable, Sendable {
        let login: String
    }

    struct PullRequest: Codable, Equatable, Sendable {
        let number: Int
    }

    let id: Int64
    let name: String?
    let displayTitle: String?
    let runNumber: Int
    let runAttempt: Int?
    let event: String
    let headBranch: String?
    let headSha: String
    let status: String?
    let conclusion: String?
    let createdAt: Date
    let htmlUrl: URL
    var runStartedAt: Date?
    var updatedAt: Date?
    var actor: Actor?
    var triggeringActor: Actor?
    var pullRequests: [PullRequest]?
}

extension ActionRun {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int64.self, forKey: .id)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        displayTitle = try values.decodeIfPresent(String.self, forKey: .displayTitle)
        runNumber = try values.decode(Int.self, forKey: .runNumber)
        runAttempt = try values.decodeIfPresent(Int.self, forKey: .runAttempt)
        event = try values.decode(String.self, forKey: .event)
        headBranch = try values.decodeIfPresent(String.self, forKey: .headBranch)
        headSha = try values.decode(String.self, forKey: .headSha)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        conclusion = try values.decodeIfPresent(String.self, forKey: .conclusion)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        htmlUrl = try values.decode(URL.self, forKey: .htmlUrl)
        runStartedAt = try? values.decode(Date.self, forKey: .runStartedAt)
        updatedAt = try? values.decode(Date.self, forKey: .updatedAt)
        actor = try? values.decode(Actor.self, forKey: .actor)
        triggeringActor = try? values.decode(Actor.self, forKey: .triggeringActor)
        pullRequests = try? values.decode([PullRequest].self, forKey: .pullRequests)
    }
}

struct ActionJob: Codable, Identifiable, ActionProgress {
    struct Step: Codable, ActionProgress {
        let name: String
        let number: Int
        let status: String
        let conclusion: String?
        var startedAt: Date?
        var completedAt: Date?
    }
    let id: Int64
    let name: String
    let status: String
    let conclusion: String?
    let htmlUrl: URL?
    let steps: [Step]?
    var startedAt: Date?
    var completedAt: Date?
    var runnerName: String?
    var runnerId: Int?
}

extension ActionJob {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int64.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        status = try values.decode(String.self, forKey: .status)
        conclusion = try values.decodeIfPresent(String.self, forKey: .conclusion)
        htmlUrl = try values.decodeIfPresent(URL.self, forKey: .htmlUrl)
        steps = try values.decodeIfPresent([Step].self, forKey: .steps)
        startedAt = try? values.decode(Date.self, forKey: .startedAt)
        completedAt = try? values.decode(Date.self, forKey: .completedAt)
        runnerId = try values.decodeIfPresent(Int.self, forKey: .runnerId)
        let runner = try values.decodeIfPresent(String.self, forKey: .runnerName)
        runnerName = runner?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true ? nil : runner
    }
}

extension ActionJob.Step {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        number = try values.decode(Int.self, forKey: .number)
        status = try values.decode(String.self, forKey: .status)
        conclusion = try values.decodeIfPresent(String.self, forKey: .conclusion)
        startedAt = try? values.decode(Date.self, forKey: .startedAt)
        completedAt = try? values.decode(Date.self, forKey: .completedAt)
    }
}

protocol ActionProgress: Sendable {
    var status: String { get }
    var conclusion: String? { get }
    var startedAt: Date? { get }
    var completedAt: Date? { get }
}

extension ActionProgress {
    @MainActor var actionStatus: ActionStatus { ActionStatus(status: status, conclusion: conclusion) }

    var state: HostRun.State? { .action(status: status, conclusion: conclusion) }

    func duration(at now: Date) -> Duration? {
        guard let startedAt else { return nil }
        if state == .running {
            let elapsed = now.timeIntervalSince(startedAt)
            // The paired Mac clock can be off. Even a self-hosted job can run for at most five days.
            guard elapsed >= 0, elapsed <= 5 * 24 * 60 * 60 else { return nil }
            return .seconds(elapsed)
        }
        guard status == "completed", conclusion != "skipped", let completedAt, completedAt >= startedAt else { return nil }
        return .seconds(completedAt.timeIntervalSince(startedAt))
    }
}

struct ActionSummary: Codable, Equatable, Sendable {
    var artifacts: Int?
    var cache: CompilationCacheUsage?
    var jobCaches: [Int64: CompilationCacheUsage]?
    var logsUnavailable = false
    enum Refresh: String, Codable { case waitingForRunner, showingLogs }
    var refresh: Refresh?

    var cacheDescription: String {
        if refresh == .waitingForRunner { return "Pending" }
        guard let cache else { return logsUnavailable ? "Unavailable" : "Not measured" }
        if logsUnavailable { return "\(cache.summary) · Partial" }
        return jobCaches == nil ? cache.summary : "\(cache.summary) · Measured builds only"
    }
}

struct ActionAttempt: Codable, Hashable, Sendable {
    let run: Int64
    let number: Int?
    var startedAt: Date?

    init(run: Int64, number: Int?, startedAt: Date? = nil) {
        self.run = run
        self.number = number
        self.startedAt = number == nil ? startedAt : nil
    }
}

extension HostRun.State {
    static func action(status: String, conclusion: String?) -> Self? {
        switch conclusion ?? status {
        case "success": .succeeded
        case "failure", "timed_out", "action_required", "startup_failure": .failed
        case "in_progress": .running
        case "cancelled", "skipped", "neutral", "stale", "completed": .interrupted
        case "queued", "waiting", "pending", "requested": .queued
        default: nil
        }
    }
}

struct ActionStatus: View {
    let status: String
    let conclusion: String?

    var state: HostRun.State? { .action(status: status, conclusion: conclusion) }
    var title: String { (conclusion ?? status).actionTitle }

    var body: some View {
        Label(title, systemImage: state?.symbol ?? "questionmark.circle")
            .foregroundStyle(state?.tint ?? .secondary)
            .help(title)
    }
}

private extension String {
    var actionTitle: String {
        let text = replacingOccurrences(of: "_", with: " ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

extension ActionRun {
    var title: String { displayTitle.flatMap { $0.isEmpty ? nil : $0 } ?? name ?? "Workflow" }
    var ref: String { headBranch.flatMap { $0.isEmpty ? nil : $0 } ?? String(headSha.prefix(7)) }
    var trigger: String {
        switch event {
        case "workflow_dispatch": "Manually run"
        case "schedule": "Scheduled"
        default: event.actionTitle
        }
    }

    var origin: String {
        let rerun = (runAttempt ?? 1) > 1
        let login = rerun ? triggeringActor?.login : (event == "schedule" ? nil : actor?.login)
        let pulls = pullRequests?.map { "#\($0.number)" }.joined(separator: ", ")
        let who = [login, pulls].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        let action = rerun ? "Re-run" : trigger
        return [action, who, ref].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var duration: String? {
        guard status == "completed", conclusion != "skipped",
              let runStartedAt, let updatedAt, updatedAt >= runStartedAt else { return nil }
        return Duration.seconds(updatedAt.timeIntervalSince(runStartedAt)).runTime
    }

    var githubURL: URL? {
        htmlUrl.scheme == "https" && htmlUrl.host == "github.com" ? htmlUrl : nil
    }
}

struct ActionRunner {
    let name: String
    let pairing: UUID
    let runners: [RunnerSettingsRow]

    private func matches(_ registration: String) -> Bool {
        if runners.contains(where: { $0.name == registration }) { return true }
        if PublicRunnerStatus.supportedVMCounts.contains(where: {
            PublicRunnerStatus.listenerName(pairing: pairing, slot: $0) == registration
        }) { return true }
        // If two Macs share the first 42 characters and only one is known here, its name can appear for the other Mac’s jobs.
        let suffix = registration.suffix(16)
        guard suffix.count == 16, suffix.allSatisfy(\.isHexDigit) else { return false }
        return runners.contains { "\($0.directory.lastPathComponent.prefix(42))-ci-\(suffix)" == registration }
    }

    static func mac(for registration: String, in macs: [Self]) -> String? {
        match(for: registration, in: macs)?.name
    }

    static func match(for registration: String, in macs: [Self]) -> Self? {
        let matches = macs.filter { $0.matches(registration) }
        return matches.count == 1 ? matches.first : nil
    }
}

extension ClientWindowModel {
    var actionRunners: [ActionRunner] {
        guard let panes else { return [] }
        let coordinator = panes.coordinator
        let managed = coordinator.managedMacs
        let pairing = coordinator.remoteHost?.hostID ?? coordinator.localSettings?.management.hostID
        var macs = managed.listedMacs.map { mac in
            let local = mac.id == panes.localRunner ? service?.runners : nil
            return ActionRunner(name: mac.name, pairing: mac.id,
                                runners: local ?? managed.settings(of: mac.id)?.report?.runners ?? [])
        }
        if let pairing {
            let runners = coordinator.localSettings?.runners ?? panes.mac.report?.runners ?? []
            macs.append(ActionRunner(name: coordinator.name, pairing: pairing, runners: runners))
        }
        return macs
    }
}

struct ActionJobDependencies {
    struct Entry: Identifiable {
        let workflowID: String
        let job: ActionJob?

        var id: String { job.map { String($0.id) } ?? workflowID }
    }

    let needs: [Entry]
    let neededBy: [Entry]

    init?(selected: ActionJob.ID, graph: ActionJobGraph, jobs: [ActionJob]) {
        guard let node = graph.jobs.first(where: { $0.jobIDs?.contains(selected) == true }) else { return nil }
        let byID = Dictionary(jobs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func entries(_ node: ActionJobGraph.Job) -> [Entry] {
            guard let ids = node.jobIDs else { return [] }
            if ids.isEmpty { return [Entry(workflowID: node.id, job: nil)] }
            return ids.compactMap { id in byID[id].map { Entry(workflowID: node.id, job: $0) } }
        }
        let prerequisites = Set(node.needs)
        let dependents = graph.jobs.filter { $0.needs.contains(node.id) }
        needs = graph.jobs.filter { prerequisites.contains($0.id) }.flatMap(entries)
        neededBy = dependents.flatMap(entries)
    }
}

@MainActor @Observable
final class ActionDetails {
    struct GraphSelection: Equatable {
        let jobID: ActionJob.ID
        let matrixID: String?
    }

    private(set) var jobs: [ActionJob]?
    private(set) var expandedMatrices: Set<String> = []
    var selectedJobID: ActionJob.ID? {
        didSet {
            if let selectedMatrixID { expandedMatrices.insert(selectedMatrixID) }
        }
    }
    private var selectedMatrixID: String? {
        guard let selectedJobID else { return nil }
        return dependencies?.jobs.first {
            guard let ids = $0.jobIDs else { return false }
            return ids.count > 1 && ids.contains(selectedJobID)
        }?.id
    }
    var graphSelection: GraphSelection? {
        selectedJobID.map { GraphSelection(jobID: $0, matrixID: selectedMatrixID) }
    }
    var selectedJob: ActionJob? { jobs?.first { $0.id == selectedJobID } }
    private(set) var dependencies: ActionJobGraph?
    func dependencies(of id: ActionJob.ID) -> ActionJobDependencies? {
        guard let dependencies, let jobs else { return nil }
        return ActionJobDependencies(selected: id, graph: dependencies, jobs: jobs)
    }

    func activate(_ target: ActionJobLayout.Target) {
        switch target {
        case .job(let id):
            selectedJobID = id
        case .matrix(let name):
            if expandedMatrices.contains(name) { expandedMatrices.remove(name) }
            else { expandedMatrices.insert(name) }
        case .placeholder:
            break
        }
    }

    func selectDependency(_ entry: ActionJobDependencies.Entry) {
        if let job = entry.job { selectedJobID = job.id }
    }

    private(set) var failure: String?
    private(set) var summary: ActionSummary?

    func loadSummary(for run: ActionRun, sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                     fetch: (ActionAttempt) async throws -> ActionSummary) async {
        guard failure == nil, (attemptStatus?.status ?? run.status) == "completed" else { return }
        let requested = ActionAttempt(run: run.id, number: attempt, startedAt: run.runStartedAt)
        let revision = attemptRevision
        while !Task.isCancelled, revision == attemptRevision {
            let reply: ActionSummary
            do { reply = try await fetch(requested) }
            catch let error as HostLinkError where error.isConnectionFailure && summary?.refresh != nil {
                do { try await sleep(.seconds(30)) } catch { return }
                continue
            } catch { reply = ActionSummary(logsUnavailable: true) }
            guard !Task.isCancelled, revision == attemptRevision else { return }
            summary = reply
            guard let refresh = reply.refresh else { return }
            do { try await sleep(refresh == .waitingForRunner ? .seconds(2) : .seconds(30)) }
            catch { return }
        }
    }

    private var attemptRevision = UUID()
    private var attemptStatus: ActionStatus?
    private var hostCheck: Date?
    private var attempt: Int? {
        didSet { if oldValue != attempt { clearAttempt() } }
    }

    private func clearAttempt() {
        attemptRevision = UUID()
        summary = nil
        jobs = nil
        dependencies = nil
        selectedJobID = nil
        expandedMatrices = []
        failure = nil
        attemptStatus = nil
    }

    nonisolated static func selection(in jobs: [ActionJob], keeping id: ActionJob.ID?) -> ActionJob.ID? {
        if let id, jobs.contains(where: { $0.id == id }) { return id }
        return jobs.first { $0.state == .failed }?.id
            ?? jobs.first { $0.state == .running }?.id
            ?? jobs.first?.id
    }

    /// Return true to read the jobs now. A scheduled read will use the new attempt.
    func listChanged(from previous: ActionRun, to run: ActionRun) -> Bool {
        if previous.runAttempt != run.runAttempt {
            attempt = run.runAttempt
        } else if run.runAttempt == nil, run.runStartedAt != previous.runStartedAt {
            clearAttempt()
        } else if previous.status == run.status, previous.conclusion == run.conclusion {
            return false
        } else if run.runAttempt == nil, previous.status == "completed", let status = run.status, status != "completed" {
            // A run without an attempt number can still be rerun.
            clearAttempt()
        } else if run.status == "completed", attemptStatus?.status != "completed" {
            attemptStatus = nil
        }
        return hostCheck == nil
    }

    func status(fallback: ActionStatus) -> ActionStatus {
        if let attemptStatus { return attemptStatus }
        // Older coordinators report only jobs. A running job can confirm that a queued attempt started.
        if fallback.status != "completed", jobs?.contains(where: { $0.status == "in_progress" }) == true {
            return ActionStatus(status: "in_progress", conclusion: nil)
        }
        return fallback
    }

    func watch(
        attempt: Int? = nil,
        now: @MainActor () -> Date = { .now },
        sleepUntil: @MainActor (Date) async throws -> Void = {
            try await Task.sleep(for: .seconds(max(0, $0.timeIntervalSinceNow)))
        },
        fetch: @MainActor (Int?) async throws -> HostLinkReply
    ) async {
        guard !Task.isCancelled else { return }
        self.attempt = attempt
        while !Task.isCancelled {
            let requested = self.attempt
            let revision = attemptRevision
            var retryAt: Date?
            do {
                guard case .actionJobs(let list, let status, let conclusion, let refreshAfter, _, let graph)
                        = try await fetch(requested) else {
                    throw HostLinkError.unexpectedReply
                }
                try Task.checkCancellation()
                guard requested == self.attempt, revision == attemptRevision else { continue }
                let collapsed = selectedJobID == nil && jobs?.isEmpty == false
                jobs = list
                let previousMatrixID = selectedMatrixID
                dependencies = graph
                let selection = collapsed ? nil : Self.selection(in: list, keeping: selectedJobID)
                // Reassigning the same job would reopen a matrix the user collapsed.
                if selection != selectedJobID || selectedMatrixID != previousMatrixID {
                    selectedJobID = selection
                }
                if status != "completed" { summary = nil }
                attemptStatus = status.map { ActionStatus(status: $0, conclusion: conclusion) }
                hostCheck = refreshAfter.map { now().addingTimeInterval($0) }
                failure = nil
            } catch {
                guard !Task.isCancelled else { return }
                guard requested == self.attempt, revision == attemptRevision else { continue }
                failure = error.localizedDescription
                // A failed manual refresh must not discard a pending check or shorten a pause.
                let date = now()
                if let hostCheck, hostCheck <= date { self.hostCheck = nil }
                retryAt = date.addingTimeInterval(30)
            }
            guard let nextCheck = hostCheck ?? retryAt else { return }
            do { try await sleepUntil(nextCheck) } catch { return }
        }
    }
}

struct ActionsView: View {
    struct Source: Equatable {
        let login: String
        let repository: GitHubRepository

        struct ID: Hashable {
            let login: String
            let repository: Int
        }
        var id: ID { ID(login: login, repository: repository.id) }
        func matches(_ other: Self) -> Bool {
            id == other.id
        }

        static func selected(in report: GitHubReport?) -> [Self] {
            guard let report, report.coordinatorName == nil, let login = report.accountLogin else { return [] }
            return report.selectableRepositories.compactMap {
                report.savedRepositoryIDs.contains($0.id) ? Source(login: login, repository: $0) : nil
            }
        }
    }

    struct Selection {
        let source: Source
        let run: ActionRun
        var title: String { "\(run.name ?? "Workflow") #\(run.runNumber)" }
        var status: ActionStatus { ActionStatus(status: run.status ?? "unknown", conclusion: run.conclusion) }
    }

    let model: ClientWindowModel
    let coordinator: CoordinatorSource
    let page: RunBrowser.ActionPage

    var currentSource: Source? {
        Source.selected(in: coordinator.github).first(where: page.selection.source.matches)
    }

    var body: some View {
        VStack {
            if let currentSource {
                ActionRunDetails(selection: page.selection, repository: currentSource.repository.fullName,
                                 details: page.details, macs: model.actionRunners, window: model, failure: model.jobReadFailure(for: page)) {
                    model.browser.refresh()
                }
            } else {
                ContentUnavailableView("Repository unavailable", systemImage: "arrow.triangle.branch")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ActionRunDetails: View {
    let selection: ActionsView.Selection
    let repository: String
    let details: ActionDetails
    let macs: [ActionRunner]
    let window: ClientWindowModel?
    let failure: String?
    let retry: () -> Void

    var body: some View {
        let run = selection.run
        let status = details.status(fallback: selection.status)
        let jobs = details.jobs ?? []
        Form {
            Section {
                let workflow = run.name == run.title ? nil : run.name
                let attempt = run.runAttempt.flatMap { $0 > 1 ? "Attempt \($0)" : nil }
                let complete = status.status == "completed"
                let pending = complete ? (details.failure == nil ? "Loading…" : "Unavailable") : "Pending"
                let summary = details.summary
                WorkflowOverview(
                    title: "\(run.title) #\(run.runNumber)",
                    subtitle: [repository, workflow, attempt].compactMap { $0 }.joined(separator: " · "),
                    origin: run.origin, date: run.runStartedAt ?? run.createdAt,
                    duration: complete ? run.duration : nil,
                    live: status.state == .running && run.status == "in_progress" && run.runStartedAt != nil, status: status,
                    artifacts: summary.map { $0.artifacts.map(String.init) ?? "Unavailable" } ?? pending,
                    cache: summary?.cacheDescription ?? pending
                )
                if let summary, summary.logsUnavailable || summary.artifacts == nil {
                    Button("Retry Summary", action: retry).controlSize(.small)
                }
            }
            if let layout = ActionJobLayout(graph: details.dependencies, jobs: jobs) {
                Section("Jobs") {
                    ActionJobGraphView(layout: layout, details: details, macs: macs,
                                       workflow: details.dependencies?.fileName ?? run.name, event: run.event)
                        .id(run.runAttempt)
                }
                if let job = details.selectedJob, job.steps?.isEmpty == false || details.summary?.jobCaches?[job.id] != nil {
                    Section(job.name) { ActionSteps(job: job, cache: details.summary?.jobCaches?[job.id], macs: macs, window: window) }
                }
            } else if !jobs.isEmpty {
                Section("Jobs") {
                    ForEach(jobs) { job in
                        ActionJobRow(job: job, details: details, macs: macs, window: window)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let failure {
                HStack {
                    StatusDetails(title: "Couldn’t load jobs", messages: [failure])
                    Button("Try Again", action: retry)
                }
                .font(.callout).controlSize(.small).padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .background(.bar)
            }
        }
    }
}

struct ActionJobCommands: View {
    let job: ActionJob
    let details: ActionDetails

    var body: some View {
        if let url = job.htmlUrl, url.scheme == "https", url.host == "github.com" {
            Link(destination: url) { Label("View job log", systemImage: "arrow.up.forward.square") }
        }
        if let dependencies = details.dependencies(of: job.id) {
            if !dependencies.needs.isEmpty {
                Menu("Needs") { ActionDependencyRows(entries: dependencies.needs, select: details.selectDependency) }
            }
            if !dependencies.neededBy.isEmpty {
                Menu("Needed By") { ActionDependencyRows(entries: dependencies.neededBy, select: details.selectDependency) }
            }
        }
        if let runner = job.runnerName {
            Button("Copy Runner Name", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(runner, forType: .string)
            }
        }
    }
}

private struct ActionJobRow: View {
    let job: ActionJob
    let details: ActionDetails
    let macs: [ActionRunner]
    let window: ClientWindowModel?

    var body: some View {
        let cache = details.summary?.jobCaches?[job.id]
        if job.steps?.isEmpty == false || cache != nil {
            DisclosureGroup(isExpanded: Binding(
                get: { details.selectedJobID == job.id },
                set: { details.selectedJobID = $0 ? job.id : nil }
            )) {
                ActionSteps(job: job, cache: cache, macs: macs, window: window).padding(.leading, 24)
            } label: {
                row
            }
        } else {
            row
        }
    }

    private var row: some View {
        LabeledContent {
            ActionDuration(progress: job)
        } label: {
            Label {
                Text(job.name).font(.headline)
                if let runner = job.runnerName, let mac = ActionRunner.mac(for: runner, in: macs) {
                    Text(mac)
                }
            } icon: {
                job.actionStatus.labelStyle(.iconOnly)
            }
        }
        .contextMenu { ActionJobCommands(job: job, details: details) }
    }
}

private struct ActionSteps: View {
    let job: ActionJob
    let cache: CompilationCacheUsage?
    let macs: [ActionRunner]
    let window: ClientWindowModel?

    var body: some View {
        if let window, let name = job.runnerName, let mac = ActionRunner.match(for: name, in: macs) {
            LabeledContent("Runner") {
                Button(mac.name) {
                    let id = window.coordinator?.remoteHost?.hostID ?? window.coordinator?.localSettings?.management.hostID
                    window.pane = .settings(mac.pairing == id ? .mac : .managedMac(mac.pairing))
                }.buttonStyle(.link)
            }
        }
        if let cache {
            LabeledContent("Compilation cache hits", value: cache.summary)
                .help("Only measured builds are included. Absolute tool paths bypass runner measurements.")
        }
        ForEach(job.steps ?? [], id: \.number) { step in
            LabeledContent {
                ActionDuration(progress: step)
            } label: {
                Label { Text(step.name) } icon: { step.actionStatus.labelStyle(.iconOnly) }
            }
            .foregroundStyle(step.actionStatus.state == .failed ? Color.red : .primary)
            .accessibilityElement(children: .combine)
        }
        if let url = job.htmlUrl, url.scheme == "https", url.host == "github.com" {
            Link("View Job Log", destination: url)
        }
    }
}

private struct ActionDependencyRows: View {
    let entries: [ActionJobDependencies.Entry]
    let select: (ActionJobDependencies.Entry) -> Void

    var body: some View {
        ForEach(entries) { entry in
            if let job = entry.job {
                Button { select(entry) } label: {
                    Label { Text(job.name) } icon: { job.actionStatus.labelStyle(.iconOnly) }
                }
                .accessibilityValue(job.conclusion ?? job.status)
            } else {
                Text(entry.workflowID).foregroundStyle(.secondary)
            }
        }
    }
}

struct ActionDuration: View {
    let progress: any ActionProgress

    var body: some View {
        if progress.state == .running, progress.startedAt != nil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                value(at: context.date)
            }
        } else {
            value(at: .now)
        }
    }

    @ViewBuilder private func value(at date: Date) -> some View {
        if let duration = progress.duration(at: date) {
            Text(duration.runTime)
                .monospacedDigit()
                .accessibilityLabel("Duration \(duration, format: .units(allowed: [.minutes, .seconds], width: .wide))")
        }
    }
}

#if DEBUG
private struct ActionRunPreview: View {
    let details = HostPreview.actionDetails()

    var body: some View {
        let selection = HostPreview.actionRun
        ActionRunDetails(selection: selection, repository: selection.source.repository.fullName, details: details, macs: [], window: nil, failure: details.failure) {}
    }
}

#Preview("Workflow Jobs") {
    ActionRunPreview().frame(width: 1040, height: 680)
}
#Preview("Workflow Jobs at Minimum Width") {
    ActionRunPreview().frame(width: 320, height: 680)
}
#endif
