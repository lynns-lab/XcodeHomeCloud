import DistributionKit
import SwiftUI
import XcodeRunnerHostProtocol

extension Duration {
    var runTime: String {
        formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow).locale(Locale(identifier: "en_US")))
    }
}

private struct RunElapsed: View {
    let start: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let time = Duration.seconds(max(0, context.date.timeIntervalSince(start))).runTime
            Text(time).monospacedDigit()
        }
    }
}

struct WorkflowOverview<Status: View>: View {
    let title: String
    let subtitle: String?
    let origin: String
    let date: Date
    let duration: String?
    let live: Bool
    let status: Status
    var artifacts: String?
    let cache: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title2.bold())
                if let subtitle { Text(subtitle).foregroundStyle(.secondary) }
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 22) {
                    trigger.frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
                    metrics.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 12) {
                    trigger
                    ViewThatFits(in: .horizontal) {
                        metrics.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .top, spacing: 18) {
                                state
                                elapsed
                            }
                            cacheAndArtifacts
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .textSelection(.enabled)
    }

    private var trigger: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(date, format: Date.FormatStyle(date: .abbreviated, time: .shortened))
                .font(.callout).foregroundStyle(.secondary)
            Text(origin).fontWeight(.medium).lineLimit(3).truncationMode(.middle).help(origin)
        }
    }

    private var metrics: some View {
        HStack(alignment: .top, spacing: 22) {
            state
            elapsed
            cacheAndArtifacts
        }
    }

    private var state: some View {
        metric("Status") { status }
    }

    private var elapsed: some View {
        metric("Total duration") {
            if let duration { Text(duration) }
            else if live { RunElapsed(start: date) }
            else { Text("—") }
        }
    }

    @ViewBuilder private var cacheAndArtifacts: some View {
        if let artifacts { metric("Artifacts") { Text(artifacts) } }
        metric("Compilation cache hits") { Text(cache) }
            .help("Hits divided by cacheable tasks in measured builds. Absolute tool paths bypass runner measurements.")
    }

    private func metric(_ label: LocalizedStringKey, @ViewBuilder value: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            value().font(.headline).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

extension HostRun.State {
    var symbol: String {
        switch self {
        case .queued: "clock"
        case .running: "play.circle.fill"
        case .transferring: "arrow.up.circle"
        case .collecting: "arrow.down.circle"
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .interrupted: "stop.circle"
        }
    }

    var tint: Color {
        switch self {
        case .succeeded: .green
        case .failed: .red
        case .queued: .orange
        case .interrupted: .secondary
        default: .accentColor
        }
    }
}

struct MacRunStatus {
    let state: HostRun.State
    let skipped: Bool
    let active: Bool
    let visibleExitCode: Int32?
    let transferStopped: Bool
    private let localTitle: String?

    init(_ phase: ClientJob.Phase) {
        switch phase {
        case .running(let text):
            self.init(.running, active: true, title: text)
        case .finished(let code, let skipped):
            self.init(code == 0 ? .succeeded : .failed, exitCode: code, skipped: skipped)
        case .failed(_, let code):
            self.init(.failed, exitCode: code, title: "Could not complete run")
        case .stopped(let code, let skipped):
            self.init(.interrupted, exitCode: code, skipped: skipped, title: "Stopped")
        }
    }

    init(_ run: HostRun, local: ClientJob.Phase?) {
        // Only a finished local job can supersede an unfinished history record.
        let job = local.map(MacRunStatus.init)
        if run.finishedAt == nil, let job, !job.active {
            self = job
            return
        }
        self.init(run.state, active: run.finishedAt == nil, exitCode: run.exitCode, skipped: run.workflowSkipped == true,
                  transferStopped: job?.transferStopped == true)
    }

    private init(_ state: HostRun.State, active: Bool = false, exitCode: Int32? = nil, skipped: Bool = false,
                 title: String? = nil, transferStopped: Bool = false) {
        self.active = active
        // An interrupted transfer preserves the command outcome. A result error fails the run.
        if state == .interrupted, let exitCode {
            self.state = exitCode == 0 ? .succeeded : .failed
            self.transferStopped = true
            localTitle = nil
        } else {
            self.state = state
            self.transferStopped = transferStopped
            localTitle = title
        }
        self.skipped = self.state == .succeeded && skipped
        visibleExitCode = active || self.state == .succeeded ? nil : exitCode
    }

    var succeeded: Bool { !active && state == .succeeded && !skipped }
    var failed: Bool { !active && (state == .failed || state == .interrupted) }

    var title: String {
        if let localTitle { return localTitle }
        if skipped { return "Skipped" }
        switch state {
        case .succeeded: return "Success"
        case .failed: return "Failure"
        case .running: return "In progress"
        default: return state.rawValue.capitalized
        }
    }

    var summary: String {
        if let localTitle { return localTitle }
        if let code = visibleExitCode { return "Failed (exit \(code))" }
        return succeeded ? "Succeeded" : title
    }

    @MainActor var label: some View {
        Label(title, systemImage: skipped ? "forward.end.circle" : state.symbol)
            .foregroundStyle(skipped ? Color.secondary : state.tint)
    }
}

private extension DistributionRun {
    var listState: HostRun.State {
        if cancelled == true { return .interrupted }
        if isWaiting { return .queued }
        if stage.inProgress { return .running }
        if stage.succeeded { return .succeeded }
        return stage.checksApple ? .queued : .failed
    }
}

@MainActor @Observable
final class RunBrowser {
    private(set) var report: RunReport?
    private let lists = RefreshTask()
    private let jobs = RefreshTask()
    @ObservationIgnored private var summary: Task<Void, Never>? {
        willSet { summary?.cancel() }
    }

    isolated deinit { summary?.cancel() }
    @ObservationIgnored private var observation: WindowObservation?
    @ObservationIgnored private var sources: [ActionsView.Source]?
    @ObservationIgnored private(set) weak var watching: ActionPage?
    private(set) var actionPages: [ID: ActionPage] = [:]
    var openedAction: ActionPage?
    var openedRun: HostRun.ID?
    private(set) var results: [HostRun.ID: RunResults] = [:]

    func readHistory(from coordinator: CoordinatorSource, jobs: ClientJobs) async {
        let requested = selection
        do {
            let report = try await coordinator.history()
            try Task.checkCancellation()
            show(report, selectionAtRequest: requested, jobs: jobs.jobs)
            jobs.trimCompleted(for: coordinator.submitterID, report: report)
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    func start(coordinator: CoordinatorSource, jobs: ClientJobs) {
        guard observation == nil else { return }
        observation = WindowObservation { [weak self] in
            guard coordinator.isCurrent else { return }
            self?.update(coordinator: coordinator, local: jobs)
        }
    }

    func stop() {
        guard observation != nil else { return }
        observation = nil
        sources = nil
        watching = nil
        stopLists()
        jobs.stop()
        summary = nil
        for result in results.values { result.stop() }
    }

    func refresh() {
        sources = nil
        watching = nil
        for result in results.values { result.refresh() }
        observation?.update()
    }

    /// The list and the navigation stack share the selection and jobs for this run.
    @MainActor @Observable
    final class ActionPage {
        fileprivate(set) var selection: ActionsView.Selection
        let details = ActionDetails()

        fileprivate init(_ selection: ActionsView.Selection) { self.selection = selection }
    }

    func actionPage(for selection: ActionsView.Selection) -> ActionPage {
        let id = ID.github(selection.source.id, selection.run.id)
        if let page = actionPages[id] { return page }
        let page = ActionPage(selection)
        actionPages[id] = page
        return page
    }

    private func update(coordinator: CoordinatorSource, local: ClientJobs) {
        let available = ActionsView.Source.selected(in: coordinator.github)
        reconcileRepository(in: available)
        let history = history(in: available, jobs: local.jobs, submitter: coordinator.submitterID)
        if history.selection != selection { selection = history.selection }
        let current: ActionPage?
        if let openedAction {
            current = openedAction
        } else if openedRun == nil, case .github(let item) = history.current {
            current = actionPage(for: item)
        } else {
            current = nil
        }
        // A failed inventory read can mark the coordinator unreachable even when it answers Actions requests.
        let hasEndpoint = coordinator.location != nil
        let requested = !hasEndpoint || (source == .mac && current == nil) ? [] : available
        let ids = Set(available.map(\.id))
        for (key, page) in actionPages {
            if case .github(let source, let id) = key, !ids.contains(source) ||
                (page !== current && actions[source]?.runs.contains(where: { $0.id == id }) != true) {
                actionPages[key] = nil
            }
        }
        if requested != sources {
            sources = requested
            stopLists()
            if !requested.isEmpty {
                lists.start { [weak self] in
                    await self?.watchActions(requested) { repository in
                        try await coordinator.actions(in: repository, attempt: nil)
                    }
                }
            }
        }
        // Stopping the old batch can publish pending replies. Keep only the repositories
        // still selected, even when the Mac filter or a missing endpoint pauses reads.
        keepActions(for: ids)
        updateResults(coordinator: coordinator, local: local, current: history.current)
        var changed = false
        if let current, let latest = actions[current.selection.source.id]?.runs.first(where: { $0.id == current.selection.run.id }),
           latest != current.selection.run {
            changed = current.details.listChanged(from: current.selection.run, to: latest)
            current.selection = .init(source: current.selection.source, run: latest)
        }
        guard hasEndpoint, let current, ids.contains(current.selection.source.id) else {
            watching = nil
            jobs.stop()
            summary = nil
            return
        }
        guard watching !== current || changed else { return }
        watching = current
        summary = nil
        jobs.start { [weak self] in
            let run = current.selection.run
            let repository = current.selection.source.repository.id
            await current.details.watch(attempt: run.runAttempt) { number in
                let attempt = ActionAttempt(run: run.id, number: number, startedAt: current.selection.run.runStartedAt)
                return try await coordinator.actions(in: repository, attempt: attempt)
            }
            guard !Task.isCancelled else { return }
            // A shared log download can outlive this selection. Let the next jobs read start immediately.
            self?.summary = Task {
                var refresh = false
                await current.details.loadSummary(for: current.selection.run) { attempt in
                    let summary = try await coordinator.actionSummary(in: repository, attempt: attempt, refresh: refresh)
                    refresh = true
                    return summary
                }
            }
        }
    }

    private func updateResults(coordinator: CoordinatorSource, local: ClientJobs, current: Item?) {
        var visible = Set<HostRun.ID>()
        func include(_ id: HostRun.ID, failed: Bool, finished: Bool, job: ClientJob?) {
            guard id.client == coordinator.submitterID, visible.insert(id).inserted else { return }
            let result = results[id] ?? coordinator.results(for: id)
            if results[id] == nil { results[id] = result }
            result.update(failed: failed, finished: finished, running: job?.task != nil,
                          revision: job == nil ? local.indexRevision : 0)
        }
        for job in local.jobs where job.task == nil && report?.runs.contains(where: { $0.id == job.id }) != true {
            include(job.id, failed: MacRunStatus(job.phase).state == .failed, finished: true, job: job)
        }
        func includeRun(_ run: HostRun, job: ClientJob?) {
            let status = MacRunStatus(run, local: job?.phase)
            include(run.id, failed: status.state == .failed, finished: !status.active, job: job)
        }
        if let openedRun, let run = report?.runs.first(where: { $0.id == openedRun }) {
            includeRun(run, job: local.jobs.first { $0.id == run.id })
        } else if case .mac(let run, let job) = current {
            includeRun(run, job: job)
        }
        for id in results.keys where !visible.contains(id) { results.removeValue(forKey: id)?.stop() }
    }

    private(set) var lastUpdated: Date?
    var failure: String?
    private enum Query {
        case text(String)
        case repository(ActionsView.Source)
    }

    private var query = Query.text("")
    var search: String {
        get {
            switch query {
            case .text(let text): text
            case .repository(let source): source.repository.fullName
            }
        }
        set { query = .text(newValue) }
    }

    func showRepository(_ repository: ActionsView.Source) {
        query = .repository(repository)
        source = .github
        filter = .all
        selection = .initial
    }

    func reconcileRepository(in sources: [ActionsView.Source]) {
        guard case .repository(let previous) = query else { return }
        guard let current = sources.first(where: { $0.repository.id == previous.repository.id }) else {
            search = ""
            selection = .initial
            return
        }
        if previous != current {
            query = .repository(current)
            if previous.login != current.login { selection = .initial }
        }
    }

    var filter = Filter.all
    var source = Source.all {
        didSet {
            if source != .github, case .repository = query { search = "" }
        }
    }
    var selection = Selection.initial
    private var actions: [ActionsView.Source.ID: ActionList] = [:]
    private(set) var nextActionCheck: Date?
    @ObservationIgnored private var manualRefreshOnly = false
    private var actionUpdates: ActionUpdates?

    @MainActor private final class ActionUpdates {
        let ids: Set<ActionsView.Source.ID>

        var cycle = 0
        var hasSuccessfulRead = false
        var inFlight = Set<ActionsView.Source.ID>()
        var waitingForBatch = Set<ActionsView.Source.ID>()
        var pending: [ActionsView.Source.ID: ActionList] = [:]
        var publishAt: Date?

        init(_ sources: [ActionsView.Source]) { ids = Set(sources.map(\.id)) }
    }

    private struct ActionList {
        let runs: [ActionRun]
        let error: String?
    }

    enum Filter: String, CaseIterable {
        case all = "All", active = "In progress", attention = "Needs attention", failed = "Failed", succeeded = "Succeeded"

        @MainActor func includes(_ item: Item) -> Bool {
            switch (self, item) {
            case (.all, _): true
            case (.active, .pending(let job)): MacRunStatus(job.phase).active
            case (.succeeded, .pending(let job)): MacRunStatus(job.phase).succeeded
            case (.failed, .pending(let job)): MacRunStatus(job.phase).failed
            case (.attention, .pending(let job)): job.issue != nil || job.warning != nil
            case (.active, .mac(let run, let job)): MacRunStatus(run, local: job?.phase).active
            case (.succeeded, .mac(let run, let job)): MacRunStatus(run, local: job?.phase).succeeded
            case (.failed, .mac(let run, let job)): MacRunStatus(run, local: job?.phase).failed
            case (.attention, .mac(let run, _)): run.cleanupWarning == true
            case (.active, .distribution(let run)): run.stage.inProgress
            case (.succeeded, .distribution(let run)): run.stage.succeeded
            case (.failed, .distribution(let run)): run.listState == .failed
            case (.attention, .distribution(let run)): [.unknown, .compliance].contains(run.stage) || run.cleanupWarning != nil
            case (.active, .github(let item)):
                ["queued", "waiting", "pending", "requested", "in_progress"].contains(item.run.status ?? "")
            case (.succeeded, .github(let item)): item.status.state == .succeeded
            case (.failed, .github(let item)):
                item.status.state == .failed || ["cancelled", "stale"].contains(item.run.conclusion ?? item.run.status ?? "")
            case (.attention, .github(let item)): item.run.conclusion == "action_required"
            }
        }
    }

    enum Source: String, CaseIterable {
        case all = "All", mac = "Mac", github = "GitHub Actions"

        var historyRange: String {
            switch self {
            case .all: "History includes recent Mac runs and recent GitHub Actions runs for each selected repository."
            case .mac: "History includes recent Mac runs."
            case .github: "History includes recent GitHub Actions runs for each selected repository."
            }
        }
    }

    enum ID: Hashable {
        case distribution(UUID)
        case mac(HostRun.ID)
        case github(ActionsView.Source.ID, Int64)
    }

    enum Selection: Equatable {
        case initial
        case submitted(ID)
        case run(ID)
        case none
    }

    func showSubmission(_ id: ID?) {
        search = ""
        filter = .all
        source = .all
        guard let id else { return }
        if case .mac(let run) = id, report?.runs.contains(where: { $0.id == run }) == true {
            selection = .run(id)
        } else {
            selection = .submitted(id)
        }
    }

    enum Item: Identifiable {
        case distribution(DistributionRun)
        case pending(ClientJob)
        case mac(HostRun, job: ClientJob?)
        case github(ActionsView.Selection)

        var id: ID {
            switch self {
            case .distribution(let run): .distribution(run.id)
            case .pending(let job): .mac(job.id)
            case .mac(let run, _): .mac(run.id)
            case .github(let item): .github(item.source.id, item.run.id)
            }
        }

        var date: Date {
            switch self {
            case .distribution(let run): run.created
            case .pending(let job): job.submittedAt
            case .mac(let run, _): run.requestedAt
            case .github(let item): item.run.createdAt
            }
        }

        var source: Source {
            if case .github = self { return .github }
            return .mac
        }

        @MainActor var row: Row {
            switch self {
            case .distribution(let run):
                return Row(status: run.status, title: run.title, repository: run.plan.environment.repository, context: run.runner)
            case .pending(let job):
                let status = MacRunStatus(job.phase).title
                return Row(status: status, title: job.title, repository: job.projectName ?? job.host.name,
                           context: status, issue: job.issue, isUnopenedFailure: job.isUnopenedFailure)
            case .mac(let run, let job):
                return Row(status: MacRunStatus(run, local: job?.phase).title, title: run.title, repository: run.project,
                           context: [run.client, run.runner].compactMap { $0 }.joined(separator: " → "),
                           duration: RunBrowser.duration(of: run),
                           issue: job?.issue,
                           isUnopenedFailure: job?.isUnopenedFailure == true)
            case .github(let action):
                let run = action.run
                let workflow = run.title == (run.name ?? "Workflow") ? nil : action.title
                return Row(status: action.status.title, title: workflow == nil ? action.title : run.title,
                           repository: action.source.repository.fullName, workflow: workflow, trigger: run.trigger,
                           context: run.ref, duration: run.duration)
            }
        }

        @MainActor func matches(_ search: String) -> Bool {
            guard !search.isEmpty else { return true }
            var fields = row.fields(source: source, date: date)
            switch self {
            case .distribution(let run): fields += [run.plan.commit, run.plan.environment.scheme]
            case .github(let action): fields += [action.run.headSha, action.run.event]
            case .mac(let run, let job):
                let status = MacRunStatus(run, local: job?.phase)
                if !status.skipped { fields.append(status.state.rawValue) }
                if let cache = run.compilationCache { fields.append("Cache hits \(cache.percent)") }
            case .pending: break
            }
            return fields.contains { $0.localizedStandardContains(search) }
        }
    }

    struct Row {
        let status: String
        let title: String
        let repository: String
        var workflow: String?
        var trigger: String?
        var context: String?
        var duration: String?
        var issue: String?
        var isUnopenedFailure = false

        func fields(source: Source, date: Date) -> [String] {
            [status, title, repository, source.rawValue, date.formatted(date: .abbreviated, time: .standard),
             workflow, trigger, context, duration.map { "Duration \($0)" }, issue].compactMap { $0 }
        }
    }

    nonisolated static func duration(of run: HostRun) -> String? {
        run.finishedAt.map { end in
            Duration.seconds(max(0, end.timeIntervalSince(run.requestedAt))).runTime
        }
    }

    struct History {
        let pending: [Item]
        let inProgress: [Item]
        let remaining: [Item]
        let current: Item?
        let selection: Selection
        let submissionMessage: String?

        var rows: some Collection<Item> { [pending, inProgress, remaining].joined() }

        var visibleID: ID? {
            guard let id = current?.id, rows.contains(where: { $0.id == id }) else { return nil }
            return id
        }
    }

    func history(in sources: [ActionsView.Source], jobs: [ClientJob] = [], submitter: UUID? = nil) -> History {
        let local = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        var items = (report?.distributions ?? []).map(Item.distribution)
        for run in report?.runs ?? [] {
            items.append(.mac(run, job: local[run.id]))
        }
        for source in sources {
            items += (actions[source.id]?.runs ?? []).map { .github(.init(source: source, run: $0)) }
        }
        let reported = Set(report?.runs.map(\.id) ?? [])
        let pending = jobs.filter { $0.id.client == submitter && !reported.contains($0.id) }.map(Item.pending)
        func matchesFilter(_ item: Item) -> Bool {
            guard source == .all || item.source == source, filter.includes(item) else { return false }
            switch query {
            case .text(let text): return item.matches(text)
            case .repository(let repository):
                guard case .github(let action) = item else { return false }
                return repository.matches(action.source)
            }
        }
        let submissions = pending.filter(matchesFilter)
        let matches = items.filter(matchesFilter).sorted { $0.date > $1.date }
        var inProgress: [Item] = []
        var remaining: [Item] = []
        for item in matches {
            if filter == .all, Filter.active.includes(item) {
                inProgress.append(item)
            } else {
                remaining.append(item)
            }
        }

        let current: Item?
        switch selection {
        case .initial: current = submissions.first ?? inProgress.first ?? remaining.first
        case .submitted(let id), .run(let id): current = items.first { $0.id == id } ?? pending.first { $0.id == id }
        case .none: current = nil
        }
        let resolved: Selection
        if case .pending(let job) = current { resolved = .submitted(.mac(job.id)) }
        else if let current { resolved = .run(current.id) }
        else if case .run = selection { resolved = .none }
        else { resolved = selection }

        let submissionMessage: String?
        if case .submitted = resolved, current == nil {
            submissionMessage = "Run details will appear when the coordinator reports this run."
        } else {
            submissionMessage = nil
        }
        return History(pending: submissions, inProgress: inProgress, remaining: remaining, current: current,
                       selection: resolved, submissionMessage: submissionMessage)
    }

    func show(_ report: RunReport, selectionAtRequest: Selection, jobs: [ClientJob] = [], at date: Date = .now) {
        self.report = report
        lastUpdated = date
        failure = nil
        guard selection == selectionAtRequest else { return }
        switch selectionAtRequest {
        case .submitted(.distribution(let id)):
            if report.distributions?.contains(where: { $0.id == id }) != true { selection = .none }
        case .submitted(.mac(let id)):
            if !report.runs.contains(where: { $0.id == id }), !jobs.contains(where: { $0.id == id }) {
                selection = .none
            }
        default: break
        }
    }

    var staleSince: Date? { failure == nil ? nil : lastUpdated }

    func staleSince(for item: Item) -> Date? {
        if case .pending = item { return nil }
        return item.source == .mac ? staleSince : nil
    }

    func inProgressTitle(for items: [Item]) -> String {
        items.allSatisfy { staleSince(for: $0) != nil } ? "Previously in Progress" : "In Progress"
    }

    func loadingActions(in sources: [ActionsView.Source]) -> Bool {
        guard let actionUpdates else { return false }
        return sources.contains { actionUpdates.ids.contains($0.id) && actions[$0.id] == nil }
    }

    func jobReadFailure(for page: ActionPage, excluding connectionFailure: String?) -> String? {
        guard let failure = page.details.failure, failure != connectionFailure else { return nil }
        if openedAction == nil, source != .mac, actions[page.selection.source.id]?.error == failure { return nil }
        return failure
    }

    func actionErrors(in sources: [ActionsView.Source], excluding failure: String? = nil) -> [String] {
        sources.compactMap { source in
            guard let error = actions[source.id]?.error, error != failure else { return nil }
            return "\(source.repository.fullName): \(error)"
        }
    }

    private func keepActions(for ids: Set<ActionsView.Source.ID>) {
        guard !ids.isSuperset(of: actions.keys) else { return }
        actions = actions.filter { ids.contains($0.key) }
    }

    private func stopLists() {
        lists.stop()
        if let actionUpdates { finish(actionUpdates) }
    }

    private func finish(_ updates: ActionUpdates) {
        guard actionUpdates === updates else { return }
        publish(updates)
        actionUpdates = nil
        nextActionCheck = nil
    }

    private func publish(_ updates: ActionUpdates) {
        if !updates.pending.isEmpty {
            actions.merge(updates.pending) { _, new in new }
            updates.pending.removeAll()
        }
        updates.waitingForBatch.removeAll()
        updates.publishAt = nil
    }

    private func readActions(
        _ id: ActionsView.Source.ID, updates: ActionUpdates, cycle: Int, now: @MainActor () -> Date,
        fetch: @MainActor (Int) async throws -> HostLinkReply
    ) async {
        guard !Task.isCancelled, actionUpdates === updates else { return }
        let list: ActionList
        let completedAt: Date
        do {
            guard case .actionRuns(let runs, let refreshAfter, _) = try await fetch(id.repository) else {
                throw HostLinkError.unexpectedReply
            }
            guard !Task.isCancelled, actionUpdates === updates else { return }
            completedAt = now()
            list = ActionList(runs: runs, error: nil)
            manualRefreshOnly = refreshAfter == nil
            if let refreshAfter, cycle == updates.cycle {
                // A full refresh before the last cache expires would trigger another round for each expiry.
                let date = completedAt.addingTimeInterval(refreshAfter)
                if updates.hasSuccessfulRead, let nextActionCheck {
                    self.nextActionCheck = max(nextActionCheck, date)
                } else {
                    nextActionCheck = date
                }
                updates.hasSuccessfulRead = true
            } else if manualRefreshOnly {
                nextActionCheck = nil
            }
        } catch {
            guard !Task.isCancelled, actionUpdates === updates else { return }
            let previous = actions[id]
            completedAt = now()
            list = ActionList(runs: previous?.runs ?? [], error: error.localizedDescription)
            if cycle == updates.cycle, !manualRefreshOnly, nextActionCheck == nil {
                nextActionCheck = completedAt.addingTimeInterval(30)
            }
        }

        updates.inFlight.remove(id)
        guard updates.waitingForBatch.remove(id) != nil else {
            actions[id] = list
            return
        }
        updates.pending[id] = list
        if updates.waitingForBatch.isEmpty { publish(updates) }
        else if updates.publishAt == nil { updates.publishAt = completedAt.addingTimeInterval(2) }
    }

    func watchActions(
        _ sources: [ActionsView.Source],
        now: @escaping @MainActor () -> Date = { .now },
        sleepUntil: @escaping @MainActor (Date) async throws -> Void = {
            try await Task.sleep(for: .seconds(max(0, $0.timeIntervalSinceNow)))
        },
        fetch: @escaping @MainActor (Int) async throws -> HostLinkReply
    ) async {
        guard !Task.isCancelled else { return }
        // Publish the completed portion of the previous batch before starting another.
        if let actionUpdates { finish(actionUpdates) }
        let updates = ActionUpdates(sources)
        actionUpdates = updates
        let ids = updates.ids
        let start = now()
        keepActions(for: ids)
        nextActionCheck = start
        await withTaskGroup(of: Date?.self) { group in
            var wakeAt: Date?
            defer {
                group.cancelAll()
                finish(updates)
            }
            while !Task.isCancelled, actionUpdates === updates {
                let date = now()
                if let nextActionCheck, nextActionCheck <= date {
                    publish(updates)
                    self.nextActionCheck = nil
                    // Older requests still publish their results, but only this cycle schedules the next check.
                    updates.cycle += 1
                    updates.hasSuccessfulRead = false
                    updates.waitingForBatch = ids.subtracting(updates.inFlight)
                    updates.inFlight = ids
                    for id in updates.waitingForBatch {
                        group.addTask { [cycle = updates.cycle] in
                            await self.readActions(id, updates: updates, cycle: cycle, now: now, fetch: fetch)
                            return nil
                        }
                    }
                } else if let deadline = updates.publishAt, deadline <= date {
                    publish(updates)
                }

                let deadline = [updates.publishAt, nextActionCheck].compactMap({ $0 }).min()
                guard !updates.inFlight.isEmpty || deadline != nil else { return }
                // An earlier timer may still wake us. Recheck the current deadline before sending requests.
                if let deadline, deadline < wakeAt ?? .distantFuture {
                    wakeAt = deadline
                    group.addTask {
                        try? await sleepUntil(deadline)
                        return deadline
                    }
                }
                guard let completed = await group.next() else { return }
                if completed == wakeAt { wakeAt = nil }
            }
        }
    }
}

struct RunsList: View {
    @State private var cancellationIssue: String?
    let model: ClientWindowModel
    let coordinator: CoordinatorSource
    let browser: RunBrowser
    let showRun: (HostRun.ID) -> Void
    let showAction: (ActionsView.Selection) -> Void

    var body: some View {
        let sources = ActionsView.Source.selected(in: coordinator.github)
        let history = browser.history(in: sources, jobs: model.pairing.clientJobs.jobs, submitter: coordinator.submitterID)
        let rows = history.rows
        let visibleID = history.visibleID
        List(selection: Binding(get: { visibleID }, set: { id in
            if let id { browser.selection = .run(id) }
        })) {
            if let jobs = browser.report?.authorizations, !jobs.isEmpty {
                Section("GitHub Authorization") {
                    if let cancellationIssue { ErrorText(cancellationIssue) }
                    ForEach(jobs) { job in
                        VStack(alignment: .leading) {
                            Text(job.operation).fontWeight(.medium)
                            Text(job.state).foregroundStyle(.secondary)
                            HStack {
                                if let url = job.run { Link("Open GitHub Run", destination: url) }
                                if job.canCancel {
                                    Button("Cancel", role: .destructive) {
                                        Task {
                                            do {
                                                switch coordinator {
                                                case .local(let host): try host.keyJobs.cancel(job.id, from: coordinator.submitterID)
                                                case .remote(let hosts, let host): _ = try await hosts.clientReply(.cancelKeyJob(job.id), from: host)
                                                }
                                                cancellationIssue = nil
                                            } catch { cancellationIssue = error.localizedDescription }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            ForEach(history.pending, content: row)
            if !history.inProgress.isEmpty {
                Section(browser.inProgressTitle(for: history.inProgress)) {
                    ForEach(history.inProgress, content: row)
                }
            }
            let days = Dictionary(grouping: history.remaining) { Calendar.autoupdatingCurrent.startOfDay(for: $0.date) }
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                Section {
                    ForEach(days[day] ?? [], content: row)
                } header: {
                    Text(day, style: .date)
                }
            }
            if browser.source == .github && sources.isEmpty && history.current != nil {
                WorkflowSetup(model: model, coordinator: coordinator).selectionDisabled()
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: RunBrowser.ID.self) { ids in
            Button("Open Run") { open(ids, in: rows) }
        } primaryAction: { ids in open(ids, in: rows) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                RunsStatus(model: model, browser: browser, sources: sources,
                           showsActions: browser.source != .mac || history.current?.source == .github,
                           hiddenSelection: history.current != nil && visibleID == nil)
                HStack {
                    Button("Refresh", systemImage: "arrow.clockwise") { model.refresh() }
                        .buttonStyle(.borderless).labelStyle(.iconOnly).help("Refresh (⌘R)")
                    Text(rows.count == 1 ? "1 run" : "\(rows.count) runs")
                    Spacer()
                    if browser.filter != .all || browser.source != .all || !browser.search.isEmpty {
                        Button("Clear Filters") {
                            browser.filter = .all
                            browser.source = .all
                            browser.search = ""
                        }
                    }
                }
                .font(.callout).foregroundStyle(.secondary).controlSize(.small)
                .padding(.horizontal).padding(.vertical, 8)
            }
            .background(.bar)
        }
    }

    private func open(_ ids: Set<RunBrowser.ID>, in rows: some Collection<RunBrowser.Item>) {
        guard let item = rows.first(where: { ids.contains($0.id) }) else { return }
        browser.selection = .run(item.id)
        switch item {
        case .distribution: break
        case .pending(let job): showRun(job.id)
        case .mac(let run, _): showRun(run.id)
        case .github(let action): showAction(action)
        }
    }

    private func row(_ item: RunBrowser.Item) -> some View {
        let row = item.row
        let description = (row.isUnopenedFailure ? ["Unopened"] : []) + row.fields(source: item.source, date: item.date)
        return HStack(spacing: 9) {
            if row.isUnopenedFailure {
                Image(systemName: "circle.fill").font(.caption2).foregroundStyle(.tint)
            }
            Group {
                switch item {
                case .distribution(let run):
                    let state = run.listState
                    Image(systemName: state.symbol).foregroundStyle(state.tint).accessibilityLabel(row.status)
                case .pending(let job):
                    MacRunStatus(job.phase).label.labelStyle(.iconOnly)
                case .mac(let run, let job):
                    MacRunStatus(run, local: job?.phase).label.labelStyle(.iconOnly)
                case .github(let action):
                    action.status.labelStyle(.iconOnly)
                }
            }.font(.title3).layoutPriority(1)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(row.title).font(.headline)
                    Spacer()
                    Group {
                        if let duration = row.duration {
                            Text(duration)
                        } else if case .github(let action) = item, action.status.state == .running {
                            Text("In progress")
                        } else if case .mac(let run, let job) = item, MacRunStatus(run, local: job?.phase).active, browser.staleSince == nil {
                            RunElapsed(start: run.requestedAt)
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit().layoutPriority(1)
                }
                HStack(spacing: 5) {
                    switch item {
                    case .github: Image(systemName: "arrow.triangle.branch")
                    case .distribution: Image(systemName: "shippingbox")
                    default: Image(systemName: "terminal")
                    }
                    Text(row.repository).truncationMode(.middle)
                    if let issue = row.issue {
                        Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    } else if case .distribution = item {
                        Text(row.status)
                    } else if let context = row.context ?? row.trigger {
                        Text("·")
                        Text(context).truncationMode(.middle)
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1).padding(.vertical, 9)
        .help(description.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description.joined(separator: ", "))
        .tag(item.id)
    }
}

private struct RunsStatus: View {
    let model: ClientWindowModel
    let browser: RunBrowser
    let sources: [ActionsView.Source]
    let showsActions: Bool
    let hiddenSelection: Bool

    var body: some View {
        let errors = showsActions ? browser.actionErrors(in: sources, excluding: model.connectionFailure) : []
        if !errors.isEmpty || hiddenSelection {
            VStack {
                if !errors.isEmpty {
                    HStack {
                        StatusDetails(title: "GitHub errors (\(errors.count))", messages: errors)
                        Button("Try Again") { model.refresh() }
                    }
                }
                if hiddenSelection {
                    Text("Search or filters hide the selection.")
                }
            }
            .font(.caption).foregroundStyle(.secondary).controlSize(.small)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }
}

private struct WorkflowSetup: View {
    let model: ClientWindowModel
    let coordinator: CoordinatorSource

    var body: some View {
        let report = model.workflowSettings
        if let coordinator = report?.coordinatorName {
            ContentUnavailableView("Managed by \(coordinator)", systemImage: "desktopcomputer")
        } else if report == nil {
            if model.connectionFailure != nil {
                ContentUnavailableView("GitHub Actions unavailable", systemImage: "network.slash")
            } else {
                ContentUnavailableView("Waiting for \(coordinator.name)", systemImage: "network")
            }
        } else if report?.accountLogin == nil {
            ContentUnavailableView {
                Label("Connect GitHub", systemImage: "arrow.triangle.branch")
            } actions: {
                if coordinator.canAdminister {
                    Button("Open GitHub Settings") { model.pane = .settings(.github) }
                } else {
                    Text("Ask an Admin to connect GitHub.")
                }
            }
        } else {
            ContentUnavailableView {
                Label("Select repositories", systemImage: "folder")
            } actions: {
                Button("Private Repositories") { model.pane = .settings(.repositories(.privateRunners)) }
                Button("Public Repositories") { model.pane = .settings(.repositories(.publicRunners)) }
                if let report, report.configurationReadError == nil, !report.repositories(in: .other).isEmpty {
                    Button("Other Repositories") { model.pane = .settings(.repositories(.other)) }
                }
            }
        }
    }
}

struct RunsView: View {
    let model: ClientWindowModel
    let coordinator: CoordinatorSource
    let browser: RunBrowser
    let selection: HostRun.ID?
    let present: (RunPlan) -> Void
    private var jobs: ClientJobs { model.pairing.clientJobs }
    private var report: RunReport? { browser.report }

    private func cacheSummary(for id: HostRun.ID, active: Bool) -> String {
        let folders = browser.results[id]?.folders ?? []
        let measurements = folders.compactMap { folder -> CompilationCacheUsage? in
            guard case .success(let contents) = folder.result else { return nil }
            return contents.workflow?.cacheTotal
        }
        if let total = CompilationCacheUsage.total(measurements) { return total.summary }
        return active || folders.contains(where: { $0.result == nil }) ? "Pending" : "Not measured"
    }

    private func pendingJob(_ job: ClientJob) -> some View {
        let status = MacRunStatus(job.phase)
        return Form {
            Section {
                WorkflowOverview(
                    title: job.title, subtitle: job.projectName, origin: "Submitted by \(HostPane.macName)",
                    date: job.submittedAt, duration: nil, live: status.active, status: status.label,
                    cache: cacheSummary(for: job.id, active: status.active)
                )
                if let code = status.visibleExitCode { LabeledContent("Exit code", value: String(code)) }
            }
            Section("Results") {
                if status.transferStopped { Text("Transfer stopped") }
                JobStatusView(job: job, run: nil)
                if job.task == nil {
                    Button("Dismiss") {
                        jobs.dismiss(job)
                        if browser.selection == .submitted(.mac(job.id)) { browser.selection = .none }
                    }
                    if let result = browser.results[job.id] { PendingResults(result: result) }
                }
            }
        }.formStyle(.grouped)
    }

    var selectedRunID: HostRun.ID? {
        if let selection {
            guard report?.runs.contains(where: { $0.id == selection }) == true || jobs.jobs.contains(where: { $0.id == selection }) else { return nil }
            return selection
        }
        switch browser.selection {
        case .run(.mac(let id)): return id
        case .submitted(.mac(let id)): return jobs.jobs.first { $0.id == id }?.id
        default: return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let selection {
                if let run = report?.runs.first(where: { $0.id == selection }) {
                    detail(run)
                } else if let job = jobs.jobs.first(where: { $0.id == selection }) {
                    pendingJob(job)
                } else {
                    ContentUnavailableView("Run no longer in history", systemImage: "clock")
                }
            } else {
                history
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder private var history: some View {
        let sources = ActionsView.Source.selected(in: coordinator.github)
        let history = browser.history(in: sources, jobs: jobs.jobs, submitter: coordinator.submitterID)
        let range = browser.source.historyRange
        if let current = history.current {
            switch current {
            case .distribution(let run):
                DistributionDetail(run: run, model: model, coordinator: coordinator, present: present).id(run.id)
            case .pending(let job): pendingJob(job).id(job.id)
            case .mac(let run, _): detail(run).id(run.id)
            case .github:
                if let page = browser.actionPages[current.id] {
                    ActionsView(model: model, coordinator: coordinator, page: page).id(current.id)
                }
            }
        } else if let message = history.submissionMessage {
            Text(message).foregroundStyle(.secondary)
        } else if !history.rows.isEmpty {
            ContentUnavailableView("Select a run", systemImage: "play.rectangle")
        } else if model.loadingRuns(in: sources) {
            ProgressView("Loading runs…")
        } else if model.waitingForCoordinator {
            ContentUnavailableView("Waiting for \(coordinator.name)", systemImage: "network")
        } else if browser.source == .github && sources.isEmpty {
            WorkflowSetup(model: model, coordinator: coordinator)
        } else if !browser.search.isEmpty {
            ContentUnavailableView("No results for “\(browser.search)”", systemImage: "magnifyingglass",
                description: Text("Try another search. \(range)"))
        } else if browser.filter == .all && browser.source == .all && coordinator.acceptsSubmissions && model.connectionFailure == nil {
            ContentUnavailableView {
                Label("Start your first run", systemImage: "play.rectangle")
            } description: {
                Text("Build, test or run a workflow from a local checkout.")
            } actions: {
                Button("New Run…") { present(RunPlan()) }.buttonStyle(.borderedProminent)
                if coordinator.canAdminister && coordinator.managedBy == nil && sources.isEmpty {
                    Button(coordinator.github?.accountLogin == nil ? "Connect GitHub…" : "Select Repositories…") {
                        model.pane = .settings(coordinator.github?.accountLogin == nil ? .github : .repositories(.privateRunners))
                    }
                }
            }
        } else {
            ContentUnavailableView("No matching runs", systemImage: "play.rectangle",
                description: browser.source == .github ? Text("Change the filters or refresh to check GitHub. \(range)") :
                    !coordinator.acceptsSubmissions ? Text("Change the filters to see other runs. \(range)") :
                    Text("Change the filters or press ⌘N to start a run. \(range)"))
        }
    }

    private func detail(_ run: HostRun) -> some View {
        let forwarded = coordinator.receivedFromCoordinator(run)
        let job = jobs.jobs.first { $0.id == run.id }
        let status = MacRunStatus(run, local: job?.phase)
        return Form {
            Section {
                let mac = run.submittingMac(for: coordinator.submitterID)
                let live = status.active && browser.staleSince == nil
                WorkflowOverview(
                    title: run.title, subtitle: run.project == run.target ? nil : run.project,
                    origin: forwarded ? "Received from \(mac)" : "Submitted by \(mac)",
                    date: run.requestedAt, duration: RunBrowser.duration(of: run), live: live,
                    status: status.label, cache: run.compilationCache?.summary ?? cacheSummary(for: run.id, active: status.active)
                )
                if let runner = run.runner {
                    LabeledContent("Runner") {
                        if let pane = model.runnerPane(for: run) {
                            Button(runner) { model.select(pane) }.buttonStyle(.link)
                        } else { Text(runner) }
                    }
                }
                DisclosureGroup("Identifiers") {
                    LabeledContent("Submission ID", value: run.id.submission.uuidString)
                    if !forwarded { LabeledContent("Client ID", value: run.id.client.uuidString) }
                }
                if let code = status.visibleExitCode { LabeledContent("Exit code", value: String(code)) }
                if run.cleanupWarning == true {
                    Label("Check the submitting Mac for a cleanup warning.", systemImage: "exclamationmark.triangle")
                }
            }
            if !forwarded {
                RunResultsView(run: run, submitter: coordinator.submitterID, job: job, result: browser.results[run.id],
                               transferStopped: status.transferStopped)
            }
        }.formStyle(.grouped).textSelection(.enabled)
    }
}

/// A run can return files before this Mac receives its first history report.
private struct PendingResults: View {
    let result: RunResults

    var body: some View {
        DisclosureGroup("Local Results") {
            if let failure = result.error { Text(failure) }
            else if result.folders.isEmpty { Text("No local results indexed.") }
            ForEach(result.folders, id: \.folder) { folder in ResultFolderView(model: folder) }
        }
    }
}
