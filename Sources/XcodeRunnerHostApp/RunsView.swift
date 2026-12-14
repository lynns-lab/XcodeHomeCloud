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

@MainActor @Observable
final class RunBrowser {
    var report: RunReport?
    var failure: String?
    var search = ""
    var filter = Filter.all

    enum Filter: String, CaseIterable {
        case all = "All", active = "In progress", attention = "Needs attention", failed = "Failed", succeeded = "Succeeded"

        func includes(_ run: HostRun) -> Bool {
            switch self {
            case .all: true
            case .attention: run.cleanupWarning == true
            case .active: run.finishedAt == nil
            case .failed: run.state == .failed || run.state == .interrupted
            case .succeeded: run.state == .succeeded && !run.skipped
            }
        }
    }

    enum Source: String, CaseIterable { case all = "All", mac = "Mac", github = "GitHub Actions" }
    enum ID: Hashable {
        case distribution(UUID)
        case mac(HostRun.ID)
        case github(String, Int, Int64, Int?)
    }
    enum Item: Identifiable {
        case distribution(DistributionRun)
        case mac(HostRun)
        case github(ActionsView.Selection)

        var id: ID {
            switch self {
            case .distribution(let run): .distribution(run.id)
            case .mac(let run): .mac(run.id)
            case .github(let item): .github(item.source.login, item.source.repository.id, item.run.id, item.run.runAttempt)
            }
        }
        var date: Date {
            switch self {
            case .distribution(let run): run.created
            case .mac(let run): run.requestedAt
            case .github(let item): item.run.createdAt
            }
        }
    }
    var source = Source.all
    var selected: ID?
    var actions: [ActionsView.Source.ID: [ActionRun]] = [:]
    private var loadedAt: [ActionsView.Source.ID: Int] = [:]
    var actionErrors: [String] = []
    var loadingActions = false

    func items(in sources: [ActionsView.Source]) -> [Item] {
        func matches(_ fields: String...) -> Bool {
            search.isEmpty || fields.contains { $0.localizedStandardContains(search) }
        }
        var result: [Item] = []
        if source != .github {
            for run in report?.distributions ?? [] where matches(run.title, run.plan.environment.repository, run.plan.commit, run.plan.environment.scheme) {
                let attention = [.unknown, .compliance].contains(run.stage) || run.cleanupWarning != nil
                switch filter {
                case .attention where !attention, .succeeded where !run.stage.succeeded, .active where !run.stage.inProgress,
                     .failed where run.stage.inProgress || run.stage.succeeded || attention: continue
                default: result.append(.distribution(run))
                }
            }
            for r in report?.runs ?? [] where filter.includes(r) && matches(r.title, r.project, r.dashboard, r.runner ?? "") {
                result.append(.mac(r))
            }
        }
        if source != .mac {
            for current in sources {
                for run in actions[current.id] ?? [] {
                    let action = ActionsView.Selection(source: current, run: run)
                    guard matches(action.title, action.source.repository.fullName, run.displayTitle ?? "", run.headBranch ?? "", run.headSha) else { continue }
                    switch filter {
                    case .attention where run.conclusion != "action_required": continue
                    case .active where !["queued", "waiting", "pending", "requested", "in_progress"].contains(run.status ?? ""), .failed where action.status.state != .failed,
                         .succeeded where action.status.state != .succeeded: continue
                    default: result.append(.github(action))
                    }
                }
            }
        }
        return result.sorted { $0.date > $1.date }
    }

    func loadActions(_ sources: [ActionsView.Source], refresh: Int, pairing: PairedMacs, host: PairedMac) async {
        let ids = Set(sources.map(\.id))
        actions = actions.filter { ids.contains($0.key) }
        loadedAt = loadedAt.filter { ids.contains($0.key) }
        actionErrors = []
        loadingActions = true
        defer { if !Task.isCancelled { loadingActions = false } }
        for source in sources where loadedAt[source.id] != refresh {
            guard !Task.isCancelled else { return }
            do {
                let request = HostLinkRequest.actions(repository: source.repository.id, attempt: nil)
                guard case .actionRuns(let list, _, _) = try await pairing.dashboardReply(request, from: host) else {
                    throw HostLinkError.unexpectedReply
                }
                try Task.checkCancellation()
                actions[source.id] = list
                loadedAt[source.id] = refresh
            } catch {
                guard !Task.isCancelled else { return }
                actions[source.id] = nil
                actionErrors.append("\(source.repository.fullName): \(error.localizedDescription)")
            }
        }
    }
}

struct RunsView: View {
    let model: DashboardWindowModel
    let host: PairedMac
    let browser: RunBrowser
    let selection: HostRun.ID?
    let showRun: (HostRun) -> Void
    let showAction: (ActionsView.Selection) -> Void
    let present: (RunPlan) -> Void
    private var pairing: PairedMacs { model.pairing }
    private var jobs: DashboardJobs { pairing.dashboardJobs }
    private var report: RunReport? { browser.report }

    private var pending: [DashboardJob] {
        guard browser.source != .github else { return [] }
        return jobs.jobs.filter { job in
            job.id.dashboard == host.id && report?.runs.contains { $0.id == job.id } != true
        }
    }

    var body: some View {
        let refresh = model.isNavigating ? nil : model.refresh
        VStack(spacing: 0) {
            if !pending.isEmpty {
                ScrollView {
                    ForEach(pending) { job in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(job.plan.source?.lastPathComponent ?? job.plan.action.rawValue).font(.headline)
                                Spacer()
                                if job.task == nil {
                                    Button("Run Again…") { present(job.plan) }
                                    Button("Dismiss") { jobs.dismiss(job) }
                                }
                            }
                            JobStatusView(job: job)
                            if job.task == nil {
                                PendingResults(job: job)
                            }
                        }.padding(.horizontal).padding(.bottom)
                    }
                }.frame(maxHeight: 160).padding(.top)
            }
            if let warning = browser.failure ?? report?.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            if let selection {
                if let run = report?.runs.first(where: { $0.id == selection }) {
                    detail(run)
                } else {
                    ContentUnavailableView("Run no longer in history", systemImage: "clock")
                }
            } else {
                history
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: model.isNavigating) {
            if refresh != nil { await pairing.watchSettings(of: host.id) }
        }
        .onChange(of: pairing.endpoint(for: host)) { model.refresh += 1 }
        .task(id: refresh) {
            guard refresh != nil else { return }
            if report == nil, pairing.endpoint(for: host) == nil {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            while !Task.isCancelled {
                do {
                    guard case .runs(let response) = try await pairing.dashboardReply(.runs, from: host) else {
                        throw HostLinkError.unexpectedReply
                    }
                    try Task.checkCancellation()
                    browser.report = response
                    jobs.trimCompleted(for: host, report: response)
                    browser.failure = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    browser.failure = error.localizedDescription
                }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    private struct Query: Equatable {
        let sources: [ActionsView.Source]
        let refresh: Int
    }

    @ViewBuilder private var noWorkflows: some View {
        let report = pairing.answer(of: host.id)?.github
        if let manager = report?.managerName {
            ContentUnavailableView("Managed by \(manager)", systemImage: "desktopcomputer",
                description: Text("Pair your dashboard with \(manager) to view GitHub Actions."))
        } else if report == nil {
            ContentUnavailableView("Waiting for \(host.name)", systemImage: "network.slash")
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

    private var history: some View {
        let sources = ActionsView.Source.selected(in: pairing.answer(of: host.id)?.github)
        let query = model.isNavigating || browser.source == .mac ? nil : Query(sources: sources, refresh: model.refresh)
        let rows = browser.items(in: sources)
        let current = rows.first { $0.id == browser.selected } ?? rows.first
        return HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                if browser.source != .mac, !browser.actionErrors.isEmpty {
                    DisclosureGroup("GitHub errors (\(browser.actionErrors.count))") {
                        ForEach(browser.actionErrors, id: \.self) { Text($0).textSelection(.enabled) }
                        Button("Try Again") { model.refresh += 1 }
                    }.font(.callout).padding(8)
                }
                List(selection: Binding(get: { current?.id }, set: { browser.selected = $0 })) {
                    ForEach(rows) { item in
                        row(item).tag(item.id)
                    }
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: RunBrowser.ID.self) { ids in
                    Button("Open Run") { open(ids, in: rows) }
                } primaryAction: { ids in open(ids, in: rows) }
            }
            .frame(minWidth: 210, idealWidth: 280, maxWidth: 420)
            Group {
                if let current {
                    switch current {
                    case .distribution(let run):
                        DistributionDetail(run: run, model: model, host: host, present: present).id(run.id)
                    case .mac(let run): detail(run).id(run.id)
                    case .github(let item): ActionsView(model: model, host: host, selection: item, watchesHost: false).id(current.id)
                    }
                } else if (browser.source != .github && report == nil && browser.failure == nil) ||
                            (browser.source != .mac && browser.loadingActions) {
                    ProgressView("Loading runs…")
                } else if browser.source == .github && sources.isEmpty {
                    noWorkflows
                } else if !browser.search.isEmpty {
                    ContentUnavailableView.search(text: browser.search)
                } else {
                    ContentUnavailableView("No matching runs", systemImage: "play.rectangle",
                        description: browser.source == .github ? Text("Change the filters or refresh to check GitHub.") : Text("Change the filters or press ⌘N to start a run."))
                }
            }.frame(minWidth: 290, maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: query) {
            guard let query else { return }
            await browser.loadActions(query.sources, refresh: query.refresh, pairing: pairing, host: host)
        }
    }

    private func open(_ ids: Set<RunBrowser.ID>, in rows: [RunBrowser.Item]) {
        guard let item = rows.first(where: { ids.contains($0.id) }) else { return }
        switch item {
        case .distribution: browser.selected = item.id
        case .mac(let run): showRun(run)
        case .github(let action): showAction(action)
        }
    }

    @ViewBuilder private func row(_ item: RunBrowser.Item) -> some View {
        HStack(alignment: .top, spacing: 8) {
            switch item {
            case .distribution(let run):
                let state: HostRun.State = run.isWaiting ? .queued : run.stage.inProgress ? .running : run.stage.succeeded ? .succeeded :
                    run.stage.checksApple ? .queued : .failed
                Image(systemName: state.symbol).foregroundStyle(state.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(run.title).font(.headline)
                    Text(run.plan.environment.repository)
                    HStack {
                        Text(run.status)
                        Spacer()
                        Text(run.created, format: .relative(presentation: .numeric))
                    }.font(.caption).foregroundStyle(.secondary)
                }
            case .mac(let run):
                Image(systemName: run.skipped ? "forward.end.circle" : run.state.symbol)
                    .foregroundStyle(run.skipped ? Color.secondary : run.state.tint).accessibilityLabel(run.outcome)
                VStack(alignment: .leading, spacing: 3) {
                    Text(run.title).font(.headline)
                    Text(run.project)
                    if let issue = jobs.jobs.first(where: { $0.id == run.id })?.issue {
                        Label(issue, systemImage: "exclamationmark.triangle").help(issue)
                    }
                    HStack {
                        Label("Mac", systemImage: "terminal")
                        if let cache = run.compilationCache { Text(cache.percent).help("Compilation cache hits") }
                        Spacer()
                        if run.finishedAt == nil {
                            Text(run.requestedAt, style: .timer).monospacedDigit()
                        } else {
                            Text(run.requestedAt, format: .relative(presentation: .numeric))
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }
            case .github(let action):
                action.status.labelStyle(.iconOnly)
                VStack(alignment: .leading, spacing: 3) {
                    Text(action.title).font(.headline)
                    Text(action.source.repository.fullName)
                    HStack {
                        Label("GitHub Actions", systemImage: "arrow.triangle.branch")
                        Spacer()
                        Text(action.run.createdAt, format: .relative(presentation: .numeric))
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
        }.lineLimit(1).padding(.vertical, 5)
    }

    private func detail(_ run: HostRun) -> some View {
        Form {
            Section {
                LabeledContent {
                    Label(run.outcome.capitalized, systemImage: run.skipped ? "forward.end.circle" : run.state.symbol).foregroundStyle(run.skipped ? Color.secondary : run.state.tint)
                } label: {
                    Text(run.project).font(.headline)
                }
                LabeledContent("Submitted by", value: run.dashboard)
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
                if let end = run.finishedAt {
                    LabeledContent("Duration", value: Duration.seconds(max(0, end.timeIntervalSince(run.requestedAt))).formatted(.time(pattern: .minuteSecond)))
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
            let job = jobs.jobs.first { $0.id == run.id }
            RunResultsView(run: run, host: host, job: job, indexRevision: job == nil ? jobs.indexRevision : 0,
                           refresh: model.refresh, rerun: present)
        }.formStyle(.grouped).textSelection(.enabled)
    }
}

/// A run can return files before this dashboard receives its first history report.
private struct PendingResults: View {
    let job: DashboardJob
    @State private var folders: [URL] = []
    @State private var failure: String?

    var body: some View {
        DisclosureGroup("Local Results") {
            if let failure { Text(failure) }
            ForEach(folders, id: \.self) { folder in
                ResultFolderView(folder: folder, failed: job.exitCode != 0)
            }
        }
        .task {
            do {
                folders = try LocalRun.read(job.id)?.folders ?? []
                if folders.isEmpty { failure = "No local results indexed." }
            } catch { failure = error.localizedDescription }
        }
    }
}
