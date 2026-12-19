import DistributionKit
import SwiftUI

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
    // Only the scroll position crosses from a pending runner's history to the group's.
    @ObservationIgnored var scrollAnchor: (submission: UUID, date: Date)?
    private let lists = RefreshTask()
    private let jobs = RefreshTask()
    @ObservationIgnored private var observation: WindowObservation?
    @ObservationIgnored private var sources: [ActionsView.Source]?
    @ObservationIgnored private weak var watching: ActionPage?
    private(set) var actionPages: [ID: ActionPage] = [:]
    var openedAction: ActionPage?
    var openedRun: HostRun.ID?
    private(set) var results: [HostRun.ID: RunResults] = [:]

    func readHistory(from manager: ManagerSource, jobs: DashboardJobs) async {
        let requested = selection
        do {
            let report = try await manager.history()
            try Task.checkCancellation()
            show(report, selectionAtRequest: requested, jobs: jobs.jobs)
            jobs.trimCompleted(for: manager.submitterID, report: report)
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    func runnerHistory(jobs: [DashboardJob]) -> RunReport {
        var history = report ?? RunReport(runs: [])
        if failure != nil {
            let finished = Set(jobs.compactMap { $0.exitCode == nil ? nil : $0.id })
            history.runs.removeAll { $0.finishedAt == nil && finished.contains($0.id) }
        }
        return history
    }

    func start(manager: ManagerSource, jobs: DashboardJobs) {
        guard observation == nil else { return }
        observation = WindowObservation { [weak self] in
            guard manager.isCurrent else { return }
            self?.update(manager: manager, local: jobs)
        }
    }

    func stop() {
        guard observation != nil else { return }
        observation = nil
        sources = nil
        watching = nil
        stopLists()
        jobs.stop()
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

    private func update(manager: ManagerSource, local: DashboardJobs) {
        let available = ActionsView.Source.selected(in: manager.github)
        let history = history(in: available, jobs: local.jobs, submitter: manager.submitterID)
        if history.selection != selection { selection = history.selection }
        let current: ActionPage?
        if let openedAction {
            current = openedAction
        } else if openedRun == nil, case .github(let item) = history.current {
            current = actionPage(for: item)
        } else {
            current = nil
        }
        // A failed inventory read can mark the manager unreachable even when it answers Actions requests.
        let hasEndpoint = manager.location != nil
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
                        try await manager.actions(in: repository, attempt: nil)
                    }
                }
            }
        }
        // Stopping the old batch can publish pending replies. Keep only the repositories
        // still selected, even when the Mac filter or a missing endpoint pauses reads.
        keepActions(for: ids)
        updateResults(manager: manager, local: local, current: history.current)
        var changed = false
        if let current, let latest = actions[current.selection.source.id]?.runs.first(where: { $0.id == current.selection.run.id }),
           latest != current.selection.run {
            changed = current.details.listChanged(from: current.selection.run, to: latest)
            current.selection = .init(source: current.selection.source, run: latest)
        }
        guard hasEndpoint, let current, ids.contains(current.selection.source.id) else {
            watching = nil
            jobs.stop()
            return
        }
        guard watching !== current || changed else { return }
        watching = current
        jobs.start {
            let run = current.selection.run
            let repository = current.selection.source.repository.id
            await current.details.watch(attempt: run.runAttempt) { number in
                let attempt = ActionAttempt(run: run.id, number: number)
                return try await manager.actions(in: repository, attempt: attempt)
            }
        }
    }

    private func updateResults(manager: ManagerSource, local: DashboardJobs, current: Item?) {
        var visible = Set<HostRun.ID>()
        func include(_ id: HostRun.ID, failed: Bool, finished: Bool, job: DashboardJob?) {
            guard id.dashboard == manager.submitterID, visible.insert(id).inserted else { return }
            let result = results[id] ?? manager.results(for: id)
            if results[id] == nil { results[id] = result }
            result.update(failed: failed, finished: finished, running: job?.task != nil,
                          revision: job == nil ? local.indexRevision : 0)
        }
        for job in local.jobs where job.task == nil && report?.runs.contains(where: { $0.id == job.id }) != true {
            include(job.id, failed: job.exitCode != 0, finished: true, job: job)
        }
        if let openedRun, let run = report?.runs.first(where: { $0.id == openedRun }) {
            include(run.id, failed: run.state == .failed, finished: run.finishedAt != nil, job: local.jobs.first { $0.id == run.id })
        } else if case .mac(let run, let job) = current {
            include(run.id, failed: run.state == .failed, finished: run.finishedAt != nil, job: job)
        }
        for id in results.keys where !visible.contains(id) { results.removeValue(forKey: id)?.stop() }
    }

    private(set) var lastUpdated: Date?
    var failure: String?
    var search = ""
    var filter = Filter.all
    var source = Source.all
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
        let readAt: Date?
        let error: String?
    }

    enum Filter: String, CaseIterable {
        case all = "All", active = "In progress", attention = "Needs attention", failed = "Failed", succeeded = "Succeeded"

        @MainActor func includes(_ item: Item) -> Bool {
            switch (self, item) {
            case (.all, _): true
            case (.active, .pending(let job)): job.task != nil
            case (.succeeded, .pending(let job)): job.task == nil && job.exitCode == 0 && !job.workflowSkipped
            case (.failed, .pending(let job)): job.task == nil && job.exitCode != 0
            case (.attention, .pending(let job)): job.issue != nil || job.warning != nil
            case (.active, .mac(let run, _)): run.finishedAt == nil
            case (.succeeded, .mac(let run, _)): run.state == .succeeded && !run.skipped
            case (.failed, .mac(let run, _)): run.state == .failed || run.state == .interrupted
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
        case pending(DashboardJob)
        case mac(HostRun, job: DashboardJob?)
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
                return Row(status: job.status, title: job.title, repository: job.projectName ?? job.host.name,
                           context: job.status, issue: job.issue, isUnopenedFailure: job.isUnopenedFailure)
            case .mac(let run, let job):
                return Row(status: run.outcome.capitalized, title: run.title, repository: run.project,
                           context: [run.dashboard, run.runner].compactMap { $0 }.joined(separator: " → "),
                           duration: RunBrowser.duration(of: run),
                           cache: run.compilationCache.map { "Cache hits \($0.percent)" }, issue: job?.issue,
                           isUnopenedFailure: job?.isUnopenedFailure == true)
            case .github(let action):
                let run = action.run
                let title = run.displayTitle.flatMap { $0.isEmpty ? nil : $0 }
                let branch = run.headBranch.flatMap { $0.isEmpty ? nil : $0 } ?? String(run.headSha.prefix(7))
                let status = (run.conclusion ?? run.status ?? "unknown").replacingOccurrences(of: "_", with: " ")
                return Row(status: status.capitalized, title: title ?? action.title, repository: action.source.repository.fullName,
                           workflow: title == nil ? nil : action.title, context: "\(branch) · \(run.event)")
            }
        }

        @MainActor func matches(_ search: String) -> Bool {
            guard !search.isEmpty else { return true }
            var fields = row.fields(source: source, date: date)
            switch self {
            case .distribution(let run): fields += [run.plan.commit, run.plan.environment.scheme]
            case .github(let action): fields.append(action.run.headSha)
            case .mac, .pending: break
            }
            return fields.contains { $0.localizedStandardContains(search) }
        }
    }

    struct Row {
        let status: String
        let title: String
        let repository: String
        var workflow: String?
        var context: String?
        var duration: String?
        var cache: String?
        var issue: String?
        var isUnopenedFailure = false

        func fields(source: Source, date: Date, lastChecked: Date? = nil) -> [String] {
            [status, title, repository, source.rawValue, date.formatted(date: .abbreviated, time: .standard),
             workflow, context, duration.map { "Duration \($0)" }, cache, issue,
             lastChecked.map { "Last checked \($0.formatted(date: .abbreviated, time: .standard))." }].compactMap { $0 }
        }
    }

    nonisolated static func duration(of run: HostRun) -> String? {
        run.finishedAt.map { end in
            Duration.seconds(max(0, end.timeIntervalSince(run.requestedAt))).formatted(.time(pattern: .minuteSecond))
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

    func history(in sources: [ActionsView.Source], jobs: [DashboardJob] = [], submitter: UUID? = nil) -> History {
        let local = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        var items = (report?.distributions ?? []).map(Item.distribution)
        for run in report?.runs ?? [] {
            items.append(.mac(run, job: local[run.id]))
        }
        for source in sources {
            items += (actions[source.id]?.runs ?? []).map { .github(.init(source: source, run: $0)) }
        }
        let reported = Set(report?.runs.map(\.id) ?? [])
        let pending = jobs.filter { $0.id.dashboard == submitter && !reported.contains($0.id) }.map(Item.pending)
        func matchesFilter(_ item: Item) -> Bool {
            (source == .all || item.source == source) && filter.includes(item) && item.matches(search)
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
            submissionMessage = "Run details will appear when the host reports this run."
        } else {
            submissionMessage = nil
        }
        return History(pending: submissions, inProgress: inProgress, remaining: remaining, current: current,
                       selection: resolved, submissionMessage: submissionMessage)
    }

    func show(_ report: RunReport, selectionAtRequest: Selection, jobs: [DashboardJob] = [], at date: Date = .now) {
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

    func canRestoreScroll(in sources: [ActionsView.Source]) -> Bool {
        scrollAnchor != nil && report != nil && sources.allSatisfy { actions[$0.id] != nil }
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

    /// The cached replies outlive their polling task when the manager's address disappears.
    var oldestActionRead: Date? { actions.values.lazy.compactMap(\.readAt).min() }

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
            guard case .actionRuns(let runs, let refreshAfter, let readAt) = try await fetch(id.repository) else {
                throw HostLinkError.unexpectedReply
            }
            guard !Task.isCancelled, actionUpdates === updates else { return }
            completedAt = now()
            list = ActionList(runs: runs, readAt: readAt, error: nil)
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
            list = ActionList(runs: previous?.runs ?? [], readAt: previous?.readAt, error: error.localizedDescription)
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
    let model: DashboardWindowModel
    let manager: ManagerSource
    let browser: RunBrowser
    let showRun: (HostRun.ID, String) -> Void
    let showAction: (ActionsView.Selection) -> Void
    @State private var scrolledHeight: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in list(proxy) }
    }

    private func list(_ proxy: ScrollViewProxy) -> some View {
        let sources = ActionsView.Source.selected(in: manager.github)
        let history = browser.history(in: sources, jobs: model.pairing.dashboardJobs.jobs, submitter: manager.submitterID)
        let rows = history.rows
        let visibleID = history.visibleID
        return VStack(spacing: 0) {
            List(selection: Binding(get: { visibleID }, set: { id in
                if let id { browser.selection = .run(id) }
            })) {
                ForEach(history.pending, content: row)
                if history.inProgress.isEmpty {
                    ForEach(history.remaining, content: row)
                } else {
                    Section(browser.inProgressTitle(for: history.inProgress)) {
                        ForEach(history.inProgress, content: row)
                    }
                    if !history.remaining.isEmpty {
                        Section("Other Runs") {
                            ForEach(history.remaining, content: row)
                        }
                    }
                }
                if browser.source == .github && sources.isEmpty && history.current != nil {
                    WorkflowSetup(model: model, manager: manager).selectionDisabled()
                } else if !rows.isEmpty || history.current != nil {
                    VStack(alignment: .leading) {
                        if rows.isEmpty { Text("No matching runs").font(.headline) }
                        Text(browser.source.historyRange).font(.caption).foregroundStyle(.secondary)
                    }.selectionDisabled()
                }
            }
            .listStyle(.inset)
            .coordinateSpace(name: "RunsList")
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > 0 ? geometry.containerSize.height : 0
            } action: { _, height in
                guard manager.waitingForGroup != nil else { return }
                scrolledHeight = height
                if height == 0 { browser.scrollAnchor = nil }
            }
            .onChange(of: manager.remoteHost != nil && manager.github != nil && browser.canRestoreScroll(in: sources),
                      initial: true) { _, ready in
                guard ready, let anchor = browser.scrollAnchor else { return }
                browser.scrollAnchor = nil
                // Forwarded runs keep their submission ID. If the group doesn't have this
                // run, stay near the same time without selecting a different run.
                let target = rows.first { item in
                    if case .mac(let run, _) = item { return run.id.submission == anchor.submission }
                    return false
                } ?? rows.min { abs($0.date.timeIntervalSince(anchor.date)) < abs($1.date.timeIntervalSince(anchor.date)) }
                if let target { proxy.scrollTo(target.id, anchor: .bottom) }
            }
            .contextMenu(forSelectionType: RunBrowser.ID.self) { ids in
                Button("Open Run") { open(ids, in: rows) }
            } primaryAction: { ids in open(ids, in: rows) }
            Divider()
            RunsStatus(model: model, browser: browser, sources: sources,
                       showsActions: browser.source != .mac || history.current?.source == .github,
                       hiddenSelection: history.current != nil && visibleID == nil)
        }
    }

    private func open(_ ids: Set<RunBrowser.ID>, in rows: some Collection<RunBrowser.Item>) {
        guard let item = rows.first(where: { ids.contains($0.id) }) else { return }
        browser.selection = .run(item.id)
        switch item {
        case .distribution: break
        case .pending(let job): showRun(job.id, job.title)
        case .mac(let run, _): showRun(run.id, run.title)
        case .github(let action): showAction(action)
        }
    }

    @ViewBuilder private func row(_ item: RunBrowser.Item) -> some View {
        let row = item.row
        let checked = RunBrowser.Filter.active.includes(item) ? browser.staleSince(for: item) : nil
        let description = (row.isUnopenedFailure ? ["Unopened"] : []) + row.fields(source: item.source, date: item.date, lastChecked: checked)
        HStack(alignment: .top, spacing: 8) {
            if row.isUnopenedFailure {
                Image(systemName: "circle.fill").font(.caption2).foregroundStyle(.tint)
            }
            Group {
                switch item {
                case .distribution(let run):
                    let state = run.listState
                    Image(systemName: state.symbol).foregroundStyle(state.tint).accessibilityLabel(row.status)
                case .pending(let job) where job.workflowSkipped:
                    Image(systemName: "forward.end.circle").foregroundStyle(.secondary)
                case .pending(let job):
                    let state: HostRun.State = job.task != nil ? .running : job.exitCode == 0 ? .succeeded : .failed
                    Image(systemName: state.symbol).foregroundStyle(state.tint)
                case .mac(let run, _):
                    Image(systemName: run.skipped ? "forward.end.circle" : run.state.symbol)
                        .foregroundStyle(run.skipped ? Color.secondary : run.state.tint).accessibilityLabel(run.outcome)
                case .github(let action):
                    action.status.labelStyle(.iconOnly)
                }
            }.layoutPriority(1)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).font(.headline)
                HStack {
                    Text(row.repository)
                    if let workflow = row.workflow {
                        Text(workflow).truncationMode(.middle)
                    }
                    if let issue = row.issue {
                        Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                    if let duration = row.duration {
                        Spacer(minLength: 0)
                        Text(duration).font(.caption).monospacedDigit().foregroundStyle(.secondary).layoutPriority(1)
                    }
                }
                if let context = row.context {
                    Text(context).truncationMode(.middle).font(.caption)
                }
                HStack {
                    switch item {
                    case .distribution:
                        Text(row.status)
                    case .mac, .pending:
                        Label("Mac", systemImage: "terminal")
                        if let cache = row.cache { Text(cache) }
                    case .github:
                        Label("GitHub Actions", systemImage: "arrow.triangle.branch")
                    }
                    Spacer(minLength: 0)
                    Group {
                        if let checked {
                            Text("As of \(checked.formatted(date: .omitted, time: .standard))")
                        } else if case .mac(let run, _) = item, run.finishedAt == nil {
                            Text(run.requestedAt, style: .timer).monospacedDigit()
                        } else {
                            Text(item.date, format: .relative(presentation: .numeric))
                        }
                    }.layoutPriority(1)
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1).padding(.vertical, 5)
        .help(description.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description.joined(separator: ", "))
        .tag(item.id)
        .onGeometryChange(for: Bool.self) { [scrolledHeight] geometry in
            guard scrolledHeight > 0 else { return false }
            let frame = geometry.frame(in: .named("RunsList"))
            return frame.midY <= scrolledHeight && scrolledHeight < frame.midY + frame.height
        } action: { atBottom in
            if atBottom, case .mac(let run, _) = item {
                browser.scrollAnchor = (run.id.submission, run.requestedAt)
            }
        }
    }
}

private struct RunsStatus: View {
    let model: DashboardWindowModel
    let browser: RunBrowser
    let sources: [ActionsView.Source]
    let showsActions: Bool
    let hiddenSelection: Bool

    var body: some View {
        let errors = showsActions ? browser.actionErrors(in: sources, excluding: model.connectionFailure) : []
        let checked = showsActions ? browser.oldestActionRead : nil
        let next = showsActions ? browser.nextActionCheck : nil
        let time = checked ?? (browser.source == .github ? nil : browser.lastUpdated)
        let label = checked == nil ? "Mac runs updated" : sources.count > 1 ? "Oldest GitHub result" : "GitHub"
        VStack(spacing: 2) {
            if let time {
                Text("\(label) \(time.formatted(date: .omitted, time: .standard))").help(time.formatted())
            } else if browser.source == .github {
                Text("No GitHub update time")
            } else {
                Text("No updates yet")
            }
            HStack {
                if hiddenSelection && !errors.isEmpty {
                    Image(systemName: "line.3.horizontal.decrease.circle.fill")
                        .accessibilityLabel("Your search or filters hide the selected run.")
                        .help("Your search or filters hide the selected run.")
                }
                if !errors.isEmpty {
                    StatusDetails(title: "GitHub errors (\(errors.count))", messages: errors)
                    Button("Try Again") { model.refresh() }.controlSize(.small)
                } else if hiddenSelection {
                    Text("Search or filters hide the selection.")
                } else if let next {
                    Text("Next check \(next.formatted(date: .omitted, time: .standard))").help(next.formatted())
                } else if let checked {
                    Text("Checked \(Text(checked, style: .relative)) ago")
                }
            }
        }
        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        .frame(maxWidth: .infinity).frame(height: 46)
    }
}

private struct WorkflowSetup: View {
    let model: DashboardWindowModel
    let manager: ManagerSource

    var body: some View {
        let report = model.workflowSettings
        if let manager = report?.managerName {
            ContentUnavailableView("Managed by \(manager)", systemImage: "desktopcomputer")
        } else if report == nil {
            if model.connectionFailure != nil {
                ContentUnavailableView("GitHub Actions unavailable", systemImage: "network.slash")
            } else {
                ContentUnavailableView("Waiting for \(manager.name)", systemImage: "network")
            }
        } else if report?.accountLogin == nil {
            ContentUnavailableView {
                Label("Connect GitHub", systemImage: "arrow.triangle.branch")
            } actions: { Button("Open Settings") { model.pane = .settings(.overview) } }
        } else {
            ContentUnavailableView {
                Label("Select repositories", systemImage: "folder")
            } actions: {
                Button("Private Repositories") { model.pane = .settings(.repositories(.privateRunners)) }
                Button("Public Repositories") { model.pane = .settings(.repositories(.publicRunners)) }
                if report?.repositories(in: .other).isEmpty == false {
                    Button("Other Repositories") { model.pane = .settings(.overview) }
                }
            }
        }
    }
}

struct RunsView: View {
    let model: DashboardWindowModel
    let manager: ManagerSource
    let browser: RunBrowser
    let selection: HostRun.ID?
    let present: (RunPlan) -> Void
    private var jobs: DashboardJobs { model.pairing.dashboardJobs }
    private var report: RunReport? { browser.report }

    private func pendingJob(_ job: DashboardJob) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(job.title).font(.headline)
                if let project = job.projectName { Text(project).foregroundStyle(.secondary) }
                JobStatusView(job: job)
                if job.task == nil {
                    HStack {
                        Button("Run Again…") { present(job.plan) }.disabled(manager.managedBy != nil)
                        Button("Dismiss") {
                            jobs.dismiss(job)
                            if browser.selection == .submitted(.mac(job.id)) { browser.selection = .none }
                        }
                    }
                    if let result = browser.results[job.id] { PendingResults(result: result) }
                }
            }.padding()
        }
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
        let sources = ActionsView.Source.selected(in: manager.github)
        let history = browser.history(in: sources, jobs: jobs.jobs, submitter: manager.submitterID)
        let range = browser.source.historyRange
        if let current = history.current {
            switch current {
            case .distribution(let run):
                DistributionDetail(run: run, model: model, manager: manager, present: present).id(run.id)
            case .pending(let job): pendingJob(job).id(job.id)
            case .mac(let run, _): detail(run).id(run.id)
            case .github:
                if let page = browser.actionPages[current.id] {
                    ActionsView(model: model, manager: manager, page: page).id(current.id)
                }
            }
        } else if let message = history.submissionMessage {
            Text(message).foregroundStyle(.secondary)
        } else if !history.rows.isEmpty {
            ContentUnavailableView("Select a run", systemImage: "play.rectangle")
        } else if model.loadingRuns(in: sources) {
            ProgressView("Loading runs…")
        } else if model.waitingForManager {
            ContentUnavailableView("Waiting for \(manager.name)", systemImage: "network")
        } else if browser.source == .github && sources.isEmpty {
            WorkflowSetup(model: model, manager: manager)
        } else if !browser.search.isEmpty {
            ContentUnavailableView("No results for “\(browser.search)”", systemImage: "magnifyingglass",
                description: Text("Try another search. \(range)"))
        } else {
            ContentUnavailableView("No matching runs", systemImage: "play.rectangle",
                description: browser.source == .github ? Text("Change the filters or refresh to check GitHub. \(range)") :
                    manager.managedBy != nil ? Text("Change the filters to see other runs. \(range)") :
                    Text("Change the filters or press ⌘N to start a run. \(range)"))
        }
    }

    private func detail(_ run: HostRun) -> some View {
        let forwarded = manager.receivedFromManager(run)
        return Form {
            Section {
                LabeledContent {
                    Label(run.outcome.capitalized, systemImage: run.skipped ? "forward.end.circle" : run.state.symbol).foregroundStyle(run.skipped ? Color.secondary : run.state.tint)
                } label: {
                    Text(run.project).font(.headline)
                }
                LabeledContent(forwarded ? "Received from" : "Submitted by", value: run.submittingMac(for: manager.submitterID))
                if let runner = run.runner { LabeledContent("Runner", value: runner) }
                if let cache = run.compilationCache {
                    LabeledContent("Compilation cache hits", value: cache.summary).monospacedDigit()
                } else if run.finishedAt != nil {
                    LabeledContent("Compilation cache hits", value: "Not reported")
                }
                if let code = run.exitCode { LabeledContent("Exit code", value: String(code)) }
                if run.cleanupWarning == true {
                    Label("Check the submitting Mac for a cleanup warning.", systemImage: "exclamationmark.triangle")
                }
            }
            Section("Timeline") {
                if let duration = RunBrowser.duration(of: run) {
                    LabeledContent("Duration", value: duration)
                } else if let checked = browser.staleSince {
                    LabeledContent("Last checked", value: checked.formatted(date: .abbreviated, time: .standard))
                } else {
                    LabeledContent("Elapsed") { Text(run.requestedAt, style: .timer).monospacedDigit() }
                }
                LabeledContent("Submitted", value: run.requestedAt.formatted(date: .abbreviated, time: .standard))
                if let start = run.startedAt {
                    LabeledContent("Started", value: start.formatted(date: .abbreviated, time: .standard))
                }
                if let end = run.finishedAt {
                    LabeledContent("Finished", value: end.formatted(date: .abbreviated, time: .standard))
                }
            }
            if !forwarded {
                let job = jobs.jobs.first { $0.id == run.id }
                RunResultsView(run: run, submitter: manager.submitterID, job: job, result: browser.results[run.id],
                               rerun: manager.managedBy == nil ? present : nil)
            }
        }.formStyle(.grouped).textSelection(.enabled)
    }
}

/// A run can return files before this dashboard receives its first history report.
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
