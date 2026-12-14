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
    @State private var failure: String?

    var currentSource: Source? {
        Source.selected(in: model.pairing.answer(of: host.id)?.github).first(where: selection.source.matches)
    }

    private struct JobQuery: Equatable {
        let refresh: Int
        let status: String?
        let conclusion: String?
    }

    var body: some View {
        let available = currentSource != nil
        let query = available && !model.isNavigating
            ? JobQuery(refresh: model.refresh, status: selection.run.status, conclusion: selection.run.conclusion) : nil
        VStack {
            if !available {
                ContentUnavailableView("Repository unavailable", systemImage: "arrow.triangle.branch")
            } else if let failure {
                ContentUnavailableView {
                    Label("Couldn’t load jobs", systemImage: "exclamationmark.triangle")
                } description: { Text(failure) } actions: { Button("Try Again") { model.refresh += 1 } }
            } else if let jobs {
                detail(selection.run, jobs: jobs)
            } else {
                ProgressView("Reading GitHub Actions…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: currentSource) { sourceChanged?() }
        .task(id: model.isNavigating) {
            if watchesHost && !model.isNavigating { await model.pairing.watchSettings(of: host.id) }
        }
        .task(id: query) {
            guard query != nil else { return }
            failure = nil
            let attempt = ActionAttempt(run: selection.run.id, number: selection.run.runAttempt)
            do {
                let request = HostLinkRequest.actions(repository: selection.source.repository.id, attempt: attempt)
                guard case .actionJobs(let list, _, _, _, _) = try await model.pairing.dashboardReply(request, from: host) else {
                    throw HostLinkError.unexpectedReply
                }
                try Task.checkCancellation()
                jobs = list
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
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
                if let currentSource { Text(currentSource.repository.fullName).foregroundStyle(.secondary) }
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
