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

    struct Result: Hashable {
        let id: Int64
        let conclusion: String?
    }

    static func completedResults(for jobs: [Self]) -> Set<Result>? {
        guard !jobs.isEmpty, jobs.allSatisfy({ $0.status == "completed" }) else { return nil }
        return Set(jobs.map { Result(id: $0.id, conclusion: $0.conclusion) })
    }
}

struct ActionAttempt: Codable, Hashable, Sendable {
    let run: Int64
    let number: Int?
}

struct ActionStatus: View {
    let status: String
    let conclusion: String?

    var state: HostRun.State? {
        switch conclusion ?? status {
        case "success": .succeeded
        case "failure", "timed_out", "action_required", "startup_failure": .failed
        case "in_progress": .running
        case "cancelled", "skipped", "neutral", "stale", "completed": .interrupted
        case "queued", "waiting", "pending", "requested": .queued
        default: nil
        }
    }

    func progress(for jobs: [ActionJob]?, after previous: Set<ActionJob.Result>? = nil) -> (summary: Self, shouldRefresh: Bool) {
        if status == "completed" { return (self, false) }
        guard let jobs, !jobs.isEmpty else {
            return (self, state == .queued || state == .running)
        }
        // GitHub may not have listed the next dependent job yet.
        if let previous, ActionJob.completedResults(for: jobs) == previous {
            // A job can fail without failing the workflow.
            return (Self(status: "completed", conclusion: conclusion), false)
        }
        if jobs.contains(where: { $0.status == "in_progress" || $0.status == "completed" }) {
            return (Self(status: "in_progress", conclusion: nil), true)
        }
        return (self, true)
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
    @State private var jobs: [ActionJob]?
    @State private var previousResults: Set<ActionJob.Result>?
    @State private var failure: String?
    @State private var retry = 0

    var currentSource: Source? {
        Source.selected(in: model.pairing.answer(of: host.id)?.github).first(where: selection.source.matches)
    }

    private var progress: (summary: ActionStatus, shouldRefresh: Bool) {
        selection.status.progress(for: jobs, after: previousResults)
    }

    var body: some View {
        let refresh = currentSource != nil && !model.isNavigating ? [model.refresh, retry] : nil
        VStack {
            if let currentSource {
                detail(selection.run, source: currentSource)
            } else {
                ContentUnavailableView("Repository unavailable", systemImage: "arrow.triangle.branch")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: currentSource) { sourceChanged?() }
        .task(id: model.isNavigating) {
            if watchesHost && !model.isNavigating { await model.pairing.watchSettings(of: host.id) }
        }
        .task(id: refresh) {
            guard refresh != nil else { return }
            failure = nil
            let attempt = ActionAttempt(run: selection.run.id, number: selection.run.runAttempt)
            let request = HostLinkRequest.actions(repository: selection.source.repository.id, attempt: attempt)
            // A manual refresh can keep a confirmed result, but can't shorten the wait for confirmation.
            var results = progress.shouldRefresh ? nil : previousResults
            while !Task.isCancelled {
                do {
                    guard case .actionJobs(let list, _, _, _, _) = try await model.pairing.dashboardReply(request, from: host) else {
                        throw HostLinkError.unexpectedReply
                    }
                    try Task.checkCancellation()
                    previousResults = results
                    jobs = list
                    results = ActionJob.completedResults(for: list)
                    failure = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    failure = error.localizedDescription
                }
                guard progress.shouldRefresh else { return }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }

    @ViewBuilder private func githubLink(_ title: String, _ url: URL?) -> some View {
        if let url, url.scheme == "https", url.host == "github.com" {
            Link(destination: url) { Label(title, systemImage: "arrow.up.forward.square") }
        }
    }

    private func detail(_ run: ActionRun, source: Source) -> some View {
        List {
            Section {
                Text(source.repository.fullName).foregroundStyle(.secondary)
                Text(run.displayTitle ?? run.name ?? "Workflow").font(.title3.bold())
                let attempt = run.runAttempt.map { "Attempt \($0)" } ?? "Latest attempt"
                Text("Run #\(run.runNumber) · \(attempt) · \(run.headBranch ?? String(run.headSha.prefix(7)))")
                progress.summary
                githubLink("Open run on GitHub", run.htmlUrl)
            }
            Section("Jobs") {
                if let failure {
                    Label("Couldn’t load jobs", systemImage: "exclamationmark.triangle")
                    Text(failure).textSelection(.enabled)
                    Button("Try Again") { retry += 1 }
                } else if jobs == nil {
                    ProgressView("Reading GitHub Actions…")
                } else if jobs?.isEmpty == true {
                    Text("No jobs for this attempt yet.").foregroundStyle(.secondary)
                }
                ForEach(jobs ?? []) { job in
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
