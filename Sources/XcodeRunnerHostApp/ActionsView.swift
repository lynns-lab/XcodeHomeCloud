import Foundation
import SwiftUI
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

struct ActionRun: Codable, Identifiable, Equatable, Sendable {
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
            // The dashboard clock can be off. Even a self-hosted job can run for at most five days.
            guard elapsed >= 0, elapsed <= 5 * 24 * 60 * 60 else { return nil }
            return .seconds(elapsed)
        }
        guard status == "completed", conclusion != "skipped", let completedAt, completedAt >= startedAt else { return nil }
        return .seconds(completedAt.timeIntervalSince(startedAt))
    }
}

struct ActionAttempt: Codable, Hashable, Sendable {
    let run: Int64
    let number: Int?
}

private extension HostRun.State {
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
    var title: String { (conclusion ?? status).replacingOccurrences(of: "_", with: " ").capitalized }

    var body: some View {
        Label(title, systemImage: state?.symbol ?? "questionmark.circle")
            .foregroundStyle(state?.tint ?? .secondary)
            .help(conclusion ?? status)
    }
}

struct ActionNotice {
    private var staleRead: Date?

    mutating func update(readAt: Date?, interval: TimeInterval, at date: Date) -> Date? {
        guard let freshThrough = readAt?.addingTimeInterval(interval), date <= freshThrough else {
            staleRead = readAt
            return nil
        }
        staleRead = nil
        // At exactly one interval the results are still fresh. Wake just past that boundary.
        return Date(timeIntervalSinceReferenceDate: freshThrough.timeIntervalSinceReferenceDate.nextUp)
    }

    func message(nextCheck: Date?, multiple: Bool = false) -> String? {
        guard let staleRead else { return nil }
        let time = staleRead.formatted(date: .omitted, time: .shortened)
        var message = multiple ? "The oldest GitHub Actions results are from \(time)." : "GitHub Actions last checked at \(time)."
        if let nextCheck {
            message += " Next check at \(nextCheck.formatted(date: .omitted, time: .shortened))."
        }
        return message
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
    let independent: Bool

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
        independent = prerequisites.isEmpty && dependents.isEmpty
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
    var selectedDependencies: ActionJobDependencies? {
        guard let selectedJobID, let dependencies, let jobs else { return nil }
        return ActionJobDependencies(selected: selectedJobID, graph: dependencies, jobs: jobs)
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
    private(set) var actionNotice: String?
    private var attemptStatus: ActionStatus?
    private var readAt: Date?
    private var hostCheck: Date?
    private var attempt: Int? {
        didSet {
            guard oldValue != attempt else { return }
            jobs = nil
            dependencies = nil
            selectedJobID = nil
            expandedMatrices = []
            failure = nil
            attemptStatus = nil
            readAt = nil
            actionNotice = nil
        }
    }

    nonisolated static func selection(in jobs: [ActionJob], keeping id: ActionJob.ID?) -> ActionJob.ID? {
        if let id, jobs.contains(where: { $0.id == id }) { return id }
        return jobs.first { $0.state == .failed }?.id
            ?? jobs.first { $0.state == .running }?.id
            ?? jobs.first?.id
    }

    /// Return true to restart the view task now. A scheduled read will use the new attempt.
    func listChanged(from previous: ActionRun, to run: ActionRun) -> Bool {
        if previous.runAttempt != run.runAttempt {
            attempt = run.runAttempt
        } else if previous.status == run.status, previous.conclusion == run.conclusion {
            return false
        }
        return hostCheck == nil
    }

    func status(fallback: ActionStatus) -> ActionStatus {
        if let attemptStatus { return attemptStatus }
        // Older hosts report only jobs. A running job can confirm that a queued attempt started.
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
        failure = nil
        var notice = ActionNotice()
        while !Task.isCancelled {
            let requested = self.attempt
            var retryAt: Date?
            do {
                guard case .actionJobs(let list, let status, let conclusion, let refreshAfter, let checked, let graph)
                        = try await fetch(requested) else {
                    throw HostLinkError.unexpectedReply
                }
                try Task.checkCancellation()
                guard requested == self.attempt else { continue }
                jobs = list
                let previousMatrixID = selectedMatrixID
                dependencies = graph
                let selection = Self.selection(in: list, keeping: selectedJobID)
                // Reassigning the same job would reopen a matrix the user collapsed.
                if selection != selectedJobID || selectedMatrixID != previousMatrixID {
                    selectedJobID = selection
                }
                attemptStatus = status.map { ActionStatus(status: $0, conclusion: conclusion) }
                readAt = checked
                hostCheck = refreshAfter.map { now().addingTimeInterval($0) }
                failure = nil
            } catch {
                guard !Task.isCancelled else { return }
                guard requested == self.attempt else { continue }
                failure = error.localizedDescription
                // A failed manual refresh must not discard a pending check or shorten a pause.
                let date = now()
                if let hostCheck, hostCheck <= date { self.hostCheck = nil }
                retryAt = date.addingTimeInterval(30)
            }
            guard let nextCheck = hostCheck ?? retryAt else {
                actionNotice = nil
                return
            }
            // Match GitHubHostSettings.CachedActions even when the host defers the next check.
            let interval: TimeInterval = attemptStatus?.status == "in_progress" ? 10 : 30
            while !Task.isCancelled {
                let date = now()
                let noticeAt = notice.update(readAt: readAt, interval: interval, at: date)
                actionNotice = notice.message(nextCheck: date < nextCheck ? nextCheck : nil)
                guard date < nextCheck else { break }
                do { try await sleepUntil(min(noticeAt ?? nextCheck, nextCheck)) } catch { return }
            }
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
            guard let report, report.managerName == nil, let login = report.accountLogin else { return [] }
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

    let model: DashboardWindowModel
    let host: PairedMac
    let selection: Selection
    var watchesHost = true
    var sourceChanged: (() -> Void)?
    @State private var details = ActionDetails()
    @State private var retry = 0

    var currentSource: Source? {
        Source.selected(in: model.pairing.settings(of: host.id)?.github).first(where: selection.source.matches)
    }

    var body: some View {
        let refresh = currentSource != nil && !model.isNavigating ? [model.refresh, retry] : nil
        VStack {
            if let currentSource {
                ActionRunDetails(selection: selection, repository: currentSource.repository.fullName, details: details) {
                    retry += 1
                }
            } else {
                ContentUnavailableView("Repository unavailable", systemImage: "arrow.triangle.branch")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: currentSource) { sourceChanged?() }
        .onChange(of: selection.run) { previous, run in
            if details.listChanged(from: previous, to: run) { retry += 1 }
        }
        .task(id: model.isNavigating) {
            if watchesHost && !model.isNavigating { await model.pairing.watchSettings(of: host.id) }
        }
        .task(id: refresh) {
            guard refresh != nil else { return }
            await details.watch(attempt: selection.run.runAttempt) { number in
                let attempt = ActionAttempt(run: selection.run.id, number: number)
                let request = HostLinkRequest.actions(repository: selection.source.repository.id, attempt: attempt)
                return try await model.pairing.dashboardReply(request, from: host)
            }
        }
    }
}

private struct ActionRunDetails: View {
    let selection: ActionsView.Selection
    let repository: String
    let details: ActionDetails
    let retry: () -> Void

    var body: some View {
        let job = details.selectedJob
        let layout = details.jobs.flatMap { ActionJobLayout(graph: details.dependencies, jobs: $0) }
        VSplitView {
            if let layout {
                ActionJobGraphView(layout: layout, details: details) {
                    runHeader
                    Text("Jobs").font(.headline).foregroundStyle(.secondary).padding(.top, 6)
                    notices
                }
            } else {
                ScrollViewReader { proxy in
                    jobList.onChange(of: details.selectedJobID) {
                        if let id = details.selectedJobID { proxy.scrollTo(id) }
                    }
                }
                .frame(minHeight: 120, idealHeight: 280, maxHeight: job == nil ? .infinity : 400)
            }
            if let job {
                ActionJobDetail(job: job, details: details)
                    .id(job.id)
                    .frame(minHeight: 110, idealHeight: layout == nil ? nil : 200, maxHeight: .infinity)
            }
        }
    }

    private var runHeader: some View {
        let run = selection.run
        return VStack(alignment: .leading, spacing: 6) {
            Text(repository).foregroundStyle(.secondary)
            Text(run.displayTitle ?? run.name ?? "Workflow").font(.title3.bold())
            let attempt = run.runAttempt.map { "Attempt \($0)" } ?? "Latest attempt"
            Text("Run #\(run.runNumber) · \(attempt) · \(run.headBranch ?? String(run.headSha.prefix(7)))")
            details.status(fallback: selection.status)
            GitHubLink(title: "Open run on GitHub", url: run.htmlUrl)
        }
    }

    @ViewBuilder private var notices: some View {
        if let notice = details.actionNotice {
            Text(notice).font(.callout).foregroundStyle(.secondary)
        }
        if let notice = details.dependencies?.notice {
            Text(notice).font(.callout).foregroundStyle(.secondary)
        }
        if let failure = details.failure {
            Label("Couldn’t load jobs", systemImage: "exclamationmark.triangle")
            Text(failure).textSelection(.enabled)
            Button("Try Again", action: retry)
        } else if details.jobs == nil {
            ProgressView("Reading GitHub Actions…")
        } else if details.jobs?.isEmpty == true {
            Text("No jobs for this attempt yet.").foregroundStyle(.secondary)
        }
    }

    private var jobList: some View {
        List(selection: Binding(get: { details.selectedJobID }, set: { id in
            if let id { details.selectedJobID = id }
        })) {
            runHeader.selectionDisabled()
            Section("Jobs") {
                notices.selectionDisabled()
                ForEach(details.jobs ?? []) { job in
                    ActionJobRow(job: job).tag(job.id)
                }
            }
        }
        .listStyle(.inset)
    }
}

private struct GitHubLink: View {
    let title: String
    let url: URL?

    var body: some View {
        if let url, url.scheme == "https", url.host == "github.com" {
            Link(destination: url) { Label(title, systemImage: "arrow.up.forward.square") }
        }
    }
}

private struct ActionJobRow: View {
    let job: ActionJob

    var body: some View {
        HStack {
            job.actionStatus.labelStyle(.iconOnly)
            Text(job.name).font(.headline).truncationMode(.middle).help(job.name)
            Spacer(minLength: 0)
            ActionDuration(progress: job).layoutPriority(1)
            if let runner = job.runnerName {
                Text(runner).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                    .accessibilityLabel("Runner \(runner)").help(runner)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

private struct ActionJobDetail: View {
    let job: ActionJob
    let details: ActionDetails

    var body: some View {
        List {
            VStack(alignment: .leading, spacing: 6) {
                Text(job.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                HStack {
                    job.actionStatus
                    Spacer()
                    ActionDuration(progress: job)
                }
                if let runner = job.runnerName { LabeledContent("Runner", value: runner) }
                GitHubLink(title: "View job log", url: job.htmlUrl)
            }
            if let dependencies = details.selectedDependencies {
                if dependencies.independent {
                    Text("No job dependencies.").foregroundStyle(.secondary)
                }
                if !dependencies.needs.isEmpty {
                    Section("Needs") {
                        ActionDependencyRows(entries: dependencies.needs, select: details.selectDependency)
                    }
                }
                if !dependencies.neededBy.isEmpty {
                    Section("Needed By") {
                        ActionDependencyRows(entries: dependencies.neededBy, select: details.selectDependency)
                    }
                }
            }
            if let steps = job.steps, !steps.isEmpty {
                Section("Steps") {
                    ForEach(steps, id: \.number) { step in
                        HStack {
                            step.actionStatus.labelStyle(.iconOnly)
                            Text(step.name)
                            Spacer(minLength: 0)
                            ActionDuration(progress: step).layoutPriority(1)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .listStyle(.inset)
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
                .buttonStyle(.link)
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
            Text(duration, format: .time(pattern: .minuteSecond))
                .monospacedDigit()
                .accessibilityLabel("Duration \(duration, format: .units(allowed: [.minutes, .seconds], width: .wide))")
        }
    }
}

#if DEBUG
private struct ActionRunPreview: View {
    @State private var details = ActionDetails()

    var body: some View {
        let selection = HostPreview.actionRun
        ActionRunDetails(selection: selection, repository: selection.source.repository.fullName, details: details) {}
            .task {
                await details.watch(attempt: selection.run.runAttempt) { _ in HostPreview.actionJobs }
            }
    }
}

#Preview("Workflow Jobs") {
    ActionRunPreview().frame(width: 1040, height: 680)
}
#Preview("Workflow Jobs at Minimum Width") {
    ActionRunPreview().frame(width: 290, height: 680)
}
#endif
