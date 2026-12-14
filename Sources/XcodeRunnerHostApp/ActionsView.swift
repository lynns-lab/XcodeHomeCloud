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

@MainActor @Observable
final class ActionDetails {
    private(set) var jobs: [ActionJob]?
    private(set) var failure: String?
    private(set) var actionNotice: String?
    private var attemptStatus: ActionStatus?
    private var readAt: Date?
    private var hostCheck: Date?
    private var attempt: Int?

    /// Return true to restart the view task now. A scheduled read will use the new attempt.
    func listChanged(from previous: ActionRun, to run: ActionRun) -> Bool {
        if previous.runAttempt != run.runAttempt {
            attempt = run.runAttempt
            jobs = nil
            failure = nil
            attemptStatus = nil
            readAt = nil
            actionNotice = nil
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
                guard case .actionJobs(let list, let status, let conclusion, let refreshAfter, let checked) = try await fetch(requested) else {
                    throw HostLinkError.unexpectedReply
                }
                try Task.checkCancellation()
                guard requested == self.attempt else { continue }
                jobs = list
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
                detail(selection.run, source: currentSource)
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
                details.status(fallback: selection.status)
                githubLink("Open run on GitHub", run.htmlUrl)
            }
            Section("Jobs") {
                if let notice = details.actionNotice {
                    Text(notice).font(.callout).foregroundStyle(.secondary)
                }
                if let failure = details.failure {
                    Label("Couldn’t load jobs", systemImage: "exclamationmark.triangle")
                    Text(failure).textSelection(.enabled)
                    Button("Try Again") { retry += 1 }
                } else if details.jobs == nil {
                    ProgressView("Reading GitHub Actions…")
                } else if details.jobs?.isEmpty == true {
                    Text("No jobs for this attempt yet.").foregroundStyle(.secondary)
                }
                ForEach(details.jobs ?? []) { job in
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
