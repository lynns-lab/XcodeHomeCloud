import Foundation
import SwiftUI
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

struct ActionRun: Codable, Identifiable, Sendable {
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

struct ActionJob: Codable, Identifiable, Sendable {
    struct Step: Codable, Sendable {
        let name: String
        let number: Int
        let status: String
        let conclusion: String?
    }
    let id: Int64
    let name: String
    let status: String
    let conclusion: String?
    let htmlUrl: URL?
    let steps: [Step]?
}

struct ActionAttempt: Codable, Hashable, Sendable {
    let run: Int64
    let number: Int?
}

private struct ActionStatus: View {
    let status: String
    let conclusion: String?

    private var state: HostRun.State? {
        switch conclusion ?? status {
        case "success": .succeeded
        case "failure", "timed_out", "action_required", "startup_failure": .failed
        case "in_progress": .running
        case "cancelled", "skipped", "neutral", "stale", "completed": .interrupted
        case "queued", "waiting", "pending", "requested": .queued
        default: nil
        }
    }

    var body: some View {
        Label((conclusion ?? status).replacingOccurrences(of: "_", with: " ").capitalized, systemImage: state?.symbol ?? "questionmark.circle")
            .foregroundStyle(state?.tint ?? .secondary)
            .help(conclusion ?? status)
    }
}

struct ActionsView: View {
    struct Source: Equatable {
        let login: String
        let repository: GitHubRepository

        func matches(_ other: Source?) -> Bool {
            login == other?.login && repository.id == other?.repository.id
        }
    }

    struct Selection {
        let source: Source
        let run: ActionRun
    }

    let model: DashboardWindowModel
    let host: PairedMac
    let selection: Selection?
    let showRun: (Selection) -> Void
    let sourceChanged: (Source?) -> Void
    let setRefreshEnabled: (Bool) -> Void
    private var pairing: PairedMacs { model.pairing }
    @State private var selected: Source?
    @State private var response: (query: Query, content: Content)?

    private enum Content {
        case runs([ActionRun])
        case jobs(ActionRun, [ActionJob])
        case failure(any Error)
    }

    private var report: GitHubReport? { pairing.answer(of: host.id)?.github }
    private var sources: [Source] {
        guard let report, report.managerName == nil, let login = report.accountLogin else { return [] }
        return report.selectableRepositories.compactMap {
            report.savedRepositoryIDs.contains($0.id) ? Source(login: login, repository: $0) : nil
        }
    }

    private struct Query: Equatable {
        var repository: Int?
        var login: String?
        var attempt: ActionAttempt?
        var refresh: Int
    }

    var detailSource: Source? {
        guard let selection else { return nil }
        return sources.first { $0.matches(selection.source) }
    }

    private var source: Source? {
        if selection != nil { return detailSource }
        return sources.first { $0.matches(selected) } ?? sources.first
    }

    private var query: Query {
        let source = source
        return Query(repository: source?.repository.id, login: source?.login,
                     attempt: selection.map { ActionAttempt(run: $0.run.id, number: $0.run.runAttempt) }, refresh: model.refresh)
    }

    private func select(_ source: Source?) {
        if source?.matches(selected) == true { return }
        selected = source
        sourceChanged(source)
    }

    var body: some View {
        let request = model.isNavigating ? nil : query
        VStack(spacing: 0) {
            if selection == nil, let source {
                Picker("Repository", selection: Binding(get: { source.repository.id }, set: { id in
                    select(sources.first { $0.repository.id == id })
                })) {
                    ForEach(sources, id: \.repository.id) { Text($0.repository.fullName).tag($0.repository.id) }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal).padding(.vertical, 8)
                Divider()
            }
            if report == nil {
                ContentUnavailableView("Host unavailable", systemImage: "network.slash",
                                       description: Text("Waiting for \(host.name) to share its GitHub settings."))
            } else if let manager = report?.managerName {
                ContentUnavailableView("GitHub is managed by \(manager)", systemImage: "desktopcomputer",
                                       description: Text("Pair your dashboard with \(manager) to view GitHub Actions."))
            } else if sources.isEmpty {
                ContentUnavailableView {
                    Label("Connect a repository", systemImage: "arrow.triangle.branch")
                } description: {
                    Text(report?.accountLogin == nil ? "Connect GitHub in Settings." : "Choose the repositories you want to follow, then save your selection.")
                } actions: {
                    if report?.accountLogin == nil {
                        Button("Open Settings") { model.pane = .settings(.overview) }
                    } else {
                        Button("Private Repositories") { model.pane = .settings(.repositories(.privateRunners)) }
                        Button("Public Repositories") { model.pane = .settings(.repositories(.publicRunners)) }
                        if report?.repositories(in: .other).isEmpty == false {
                            Button("Other Repositories") { model.pane = .settings(.overview) }
                        }
                    }
                }
            } else if source == nil {
                ContentUnavailableView("Repository unavailable", systemImage: "arrow.triangle.branch")
            } else if let response, response.query == query {
                switch response.content {
                case .failure(let error):
                    ContentUnavailableView {
                        Label("Couldn’t load GitHub Actions", systemImage: "exclamationmark.triangle")
                    } description: {
                        if case HostLinkError.incompatible = error { Text("Update XcodeHomeRunner on both Macs to see GitHub Actions.") }
                        else { Text(error.localizedDescription) }
                    } actions: { Button("Try Again") { model.refresh += 1 } }
                case .jobs(let run, let jobs):
                    detail(run, jobs: jobs)
                case .runs(let runs):
                    if runs.isEmpty { ContentUnavailableView("No workflow runs", systemImage: "play.rectangle") }
                    else { runList(runs) }
                }
            } else {
                ProgressView("Reading GitHub Actions…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: request?.refresh) {
            if request != nil { await pairing.watchSettings(of: host.id) }
        }
        .onChange(of: sources, initial: true) {
            if selection == nil { select(source) }
            else { sourceChanged(detailSource) }
        }
        .task(id: request) {
            if let request { await load(request) }
        }
    }

    private func runList(_ runs: [ActionRun]) -> some View {
        List(runs) { run in
            Button {
                if let source { showRun(Selection(source: source, run: run)) }
            } label: {
                HStack(spacing: 12) {
                    ActionStatus(status: run.status ?? "unknown", conclusion: run.conclusion).labelStyle(.iconOnly).font(.title2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(run.displayTitle ?? run.name ?? "Workflow").font(.headline)
                        Text("\(run.name ?? "Workflow") #\(run.runNumber) · \(run.event)")
                        Text("\(run.headBranch ?? "Detached") · \(run.headSha.prefix(7))").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(run.createdAt, format: .relative(presentation: .numeric)).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }.lineLimit(1).padding(.vertical, 6).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }.listStyle(.inset)
    }

    private func load(_ request: Query) async {
        guard !Task.isCancelled else { return }
        setRefreshEnabled(false)
        guard let repository = request.repository, request.login != nil else { response = nil; return }
        defer { if !Task.isCancelled { setRefreshEnabled(true) } }
        do {
            let answer = try await pairing.dashboardReply(.actions(repository: repository, attempt: request.attempt), from: host)
            guard !Task.isCancelled, query == request else { return }
            switch (answer, selection) {
            case (.actionRuns(let list), nil):
                response = (request, .runs(list))
            case (.actionJobs(let list), let selection?):
                response = (request, .jobs(selection.run, list))
            default: throw HostLinkError.unexpectedReply
            }
        } catch {
            guard !Task.isCancelled, query == request else { return }
            response = (request, .failure(error))
        }
    }

    @ViewBuilder private func githubLink(_ title: String, _ url: URL?) -> some View {
        if let url, url.scheme == "https", url.host == "github.com" {
            Link(destination: url) { Label(title, systemImage: "arrow.up.forward.square") }
        }
    }

    private func detail(_ run: ActionRun, jobs: [ActionJob]) -> some View {
        List {
            Section {
                Text(run.displayTitle ?? run.name ?? "Workflow").font(.title3.bold())
                let attempt = run.runAttempt.map { "Attempt \($0)" } ?? "Latest attempt"
                Text("Run #\(run.runNumber) · \(attempt) · \(run.headBranch ?? String(run.headSha.prefix(7)))")
                githubLink("Open run on GitHub", run.htmlUrl)
            }
            Section("Jobs") {
                if jobs.isEmpty { Text("No jobs for this attempt yet.").foregroundStyle(.secondary) }
                ForEach(jobs) { job in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(job.name).font(.headline)
                            Spacer()
                            ActionStatus(status: job.status, conclusion: job.conclusion)
                        }
                        ForEach(job.steps ?? [], id: \.number) { step in
                            HStack {
                                ActionStatus(status: step.status, conclusion: step.conclusion).labelStyle(.iconOnly)
                                Text(step.name)
                            }.padding(.leading)
                        }
                        githubLink("View job log", job.htmlUrl)
                    }.padding(.vertical, 6)
                }
            }
        }
    }
}
