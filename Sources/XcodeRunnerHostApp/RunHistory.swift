import DistributionKit
import Foundation
import XcodeRunnerHostProtocol

/// Metadata that every paired dashboard can read. Command arguments, output and local paths stay on the submitting Mac.
struct HostRun: Codable, Identifiable, Sendable {
    struct ID: Codable, Hashable, Sendable {
        let dashboard: UUID
        let submission: UUID
    }

    enum State: String, Codable, Sendable {
        case queued, transferring, running, collecting, succeeded, failed, interrupted
    }

    let id: ID
    let dashboard: String
    let project: String
    let action: String
    let target: String?
    let requestedAt: Date
    var runner: String?
    /// The host's pairing with the managed runner. Local runs and older records have no pairing ID.
    var runnerID: HostPairing.ID?
    var state: State = .queued
    var startedAt: Date?
    var finishedAt: Date?
    var exitCode: Int32?
    var cleanupWarning: Bool?
    var workflowSkipped: Bool?
    var compilationCache: CompilationCacheUsage?

    var skipped: Bool { state == .succeeded && workflowSkipped == true }
    var outcome: String { skipped ? "skipped" : state.rawValue }

    var title: String { Self.title(action: action, target: target) }

    static func title(action: String, target: String?) -> String {
        [action.capitalized, target].compactMap { $0 }.joined(separator: " · ")
    }

    init(operation: RemoteOperation, dashboard: HostPairing, requestedAt: Date = .now) {
        id = ID(dashboard: dashboard.id, submission: operation.submission?.id ?? UUID())
        self.dashboard = dashboard.name
        self.requestedAt = operation.submission?.requestedAt ?? requestedAt
        project = operation.githubRepository ?? operation.name
        switch operation.command {
        case .xcode(let build):
            action = build.action.rawValue
            let scheme = build.arguments.prefix { $0 != "--" }.first { $0.hasPrefix("--scheme=") }
            target = scheme.map { String($0.dropFirst("--scheme=".count)) }
        case .workflow(let workflow):
            action = "workflow"
            target = (workflow.file as NSString).lastPathComponent
        }
    }
}

struct RunReport: Codable, Sendable {
    var runs: [HostRun]
    var distributions: [DistributionRun]?
    var warning: String?
}

/// Only the manager records a submission, including attempts that move between workers.
@MainActor
final class RunHistory {
    private let file: URL
    private var runs: [HostRun] = []
    private var readError: String?
    private var write: Task<String?, Never>?

    init(root: URL) {
        file = root.appending(path: "RunHistory.json")
        do {
            runs = try JSONDecoder().decode([HostRun].self, from: Data(contentsOf: file))
            let unfinished = runs.indices.filter { runs[$0].finishedAt == nil }
            for index in unfinished {
                runs[index].state = .interrupted
                runs[index].finishedAt = .now
            }
            if !unfinished.isEmpty { save() }
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            // Keep the previous file intact when it cannot be read.
            readError = "The host could not load run history. New runs are available only until it restarts."
        }
    }

    func flush() async {
        _ = await write?.value
    }

    func report() async -> RunReport {
        let warning = await write?.value
        return RunReport(runs: runs, warning: readError ?? warning)
    }

    private func save() {
        if runs.count > 200 {
            let completed = runs.compactMap { run in run.finishedAt.map { (run.id, $0) } }
            let expired = Set(completed.sorted { $0.1 > $1.1 }.dropFirst(200).map(\.0))
            runs.removeAll { expired.contains($0.id) }
        }
        guard readError == nil else { return }
        let previous = write
        write = Task.detached { [file, runs] in
            _ = await previous?.value
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(runs).write(to: file, options: .atomic)
                return nil
            } catch {
                return "The host could not save run history. Check disk space and permissions on the host."
            }
        }
    }

    @discardableResult
    func begin(_ run: HostRun) -> HostRun.ID {
        if let index = runs.firstIndex(where: { $0.id == run.id }) {
            // A dropped admission response can cause another dispatch even after we sent the reply.
            guard runs[index].state == .interrupted || (runs[index].state == .failed && runs[index].exitCode == nil)
            else { return run.id }
            runs[index] = run
        } else {
            runs.insert(run, at: runs.firstIndex { $0.requestedAt <= run.requestedAt } ?? runs.endIndex)
        }
        save()
        return run.id
    }

    func interrupt(_ id: HostRun.ID, queuedOnly: Bool = false, holding: Bool = false) {
        guard let index = runs.firstIndex(where: { $0.id == id }), runs[index].finishedAt == nil,
              !queuedOnly || runs[index].state == .queued,
              !holding || runs[index].state != .queued else { return }
        runs[index].state = .interrupted
        runs[index].finishedAt = .now
        save()
    }

    func record(_ reply: HostLinkReply, for id: HostRun.ID, runnerID: HostPairing.ID? = nil) {
        guard let index = runs.firstIndex(where: { $0.id == id }), runs[index].finishedAt == nil else { return }
        var run = runs[index]
        switch reply {
        case .operation(.accepted(_, _, let name)):
            run.runner = name
            run.runnerID = runnerID
            run.state = .transferring
        case .operation(.output(_, .some(let name))):
            run.runner = name
            run.state = .running
            run.startedAt = .now
        case .operation(.exited(let code, let skipped, let cache)):
            run.compilationCache = cache
            run.workflowSkipped = skipped
            run.exitCode = code
            run.state = .collecting
        case .operation(.finished(let warning)):
            run.cleanupWarning = warning != nil
            run.state = run.exitCode == 0 ? .succeeded : .failed
            run.finishedAt = .now
        case .operation(.unavailable), .refused:
            run.state = .failed
            run.finishedAt = .now
        default: return
        }
        runs[index] = run
        save()
    }

    func tracking(_ run: HostRun, reply: @escaping @Sendable (HostLinkReply) async throws -> Void)
        -> @Sendable (HostLinkReply) async throws -> Void {
        let send = trackingDispatch(run, tracksQueue: true, reply: reply)
        return { try await send($0, nil) }
    }

    typealias DispatchReply = @Sendable (HostLinkReply, HostPairing.ID?) async throws -> Void

    func trackingDispatch(_ run: HostRun, tracksQueue: Bool,
                          reply: @escaping @Sendable (HostLinkReply) async throws -> Void) -> DispatchReply {
        let id = run.id
        if tracksQueue { begin(run) }
        return { answer, runnerID in
            // Without a submission ID, retryable probes cannot be linked to a run.
            if !tracksQueue {
                switch answer {
                case .operation(.accepted), .operation(.unavailable), .refused: await self.begin(run)
                default: break
                }
            }
            switch answer {
            case .operation(.results), .operation(.output(_, nil)):
                try await reply(answer)
            case .operation(.accepted), .operation(.finished):
                // A lost acceptance can be retried. A lost final message leaves the transfer incomplete.
                try await reply(answer)
                await self.record(answer, for: id, runnerID: runnerID)
            default:
                await self.record(answer, for: id)
                try await reply(answer)
            }
        }
    }
}
