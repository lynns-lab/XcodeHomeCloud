import DistributionKit
import Foundation
import XcodeRunnerHostProtocol

/// GitHub allocates a fresh runner ID for every JIT registration, including reruns.
/// Keep measurements independent of the lifetime of the compiler entries and job logs.
struct ActionCacheHistory: Sendable {
    let root: URL

    private func file(repository: Int, runner: Int) -> URL {
        root.appending(path: "GitHubJobCache/\(repository)/\(runner).json")
    }

    func save(_ usage: CompilationCacheUsage, repository: Int, runner: Int) throws {
        guard CompilationCacheUsage(hits: usage.hits, cacheableTasks: usage.cacheableTasks) != nil else {
            throw HostSettingsError("Invalid compilation cache counts.")
        }
        let url = file(repository: repository, runner: runner)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(usage).write(to: url, options: .atomic)
    }

    @concurrent func measurements(repository: Int, jobs: [ActionJob]) async -> [Int64: CompilationCacheUsage] {
        var values: [Int64: CompilationCacheUsage] = [:]
        for job in jobs {
            guard let runner = job.runnerId, runner > 0 else { continue }
            do {
                let data = try Data(contentsOf: file(repository: repository, runner: runner))
                let usage = try JSONDecoder().decode(CompilationCacheUsage.self, from: data)
                values[job.id] = CompilationCacheUsage(hits: usage.hits, cacheableTasks: usage.cacheableTasks)
            } catch CocoaError.fileReadNoSuchFile {
                continue
            } catch {
                NSLog("Could not read GitHub cache usage for job %lld: %@", job.id, error.localizedDescription)
            }
        }
        return values
    }
}

/// Metadata that every paired client can read. Command arguments, output and local paths stay on the submitting Mac.
struct HostRun: Codable, Identifiable, Sendable {
    struct ID: Codable, Hashable, Sendable {
        let client: UUID
        let submission: UUID
    }

    enum State: String, Codable, Sendable {
        case queued, transferring, running, collecting, succeeded, failed, interrupted
    }

    let id: ID
    let client: String
    let project: String
    let action: String
    let target: String?
    let requestedAt: Date
    var attemptID: UUID?
    var attemptNumber: Int?
    var historyStartedAt: Date?
    var destination: String?
    var runner: String?
    /// The coordinator's pairing with the managed runner. Local runs and older records have no pairing ID.
    var runnerID: HostPairing.ID?
    /// Set on live reports only, while this runner's grant still owns the submission.
    var submittingRunnerID: HostPairing.ID?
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

    init(operation: RemoteOperation, client: HostPairing, requestedAt: Date = .now) {
        id = ID(client: client.id, submission: operation.submission?.id ?? UUID())
        self.client = client.name
        self.requestedAt = operation.submission?.requestedAt ?? requestedAt
        project = operation.githubRepository ?? operation.name
        switch operation.command {
        case .xcode(let build):
            action = build.action.rawValue
            destination = build.auditDestination
            let scheme = build.arguments.prefix { $0 != "--" }.first { $0.hasPrefix("--scheme=") }
            target = scheme.map { String($0.dropFirst("--scheme=".count)) }
        case .workflow(let workflow):
            action = "workflow"
            target = (workflow.file as NSString).lastPathComponent
        }
    }

    @discardableResult
    mutating func record(_ reply: HostLinkReply, runnerID: HostPairing.ID? = nil) -> Bool {
        switch reply {
        case .operation(.accepted(_, _, let name)):
            runner = name
            self.runnerID = runnerID
            state = .transferring
        case .operation(.output(_, .some(let name))):
            runner = name
            state = .running
            startedAt = .now
        case .operation(.exited(let code, let skipped, let cache)):
            compilationCache = cache
            workflowSkipped = skipped
            exitCode = code
            state = .collecting
        case .operation(.finished(let warning)):
            cleanupWarning = warning != nil
            state = exitCode == 0 ? .succeeded : .failed
            finishedAt = .now
        case .operation(.unavailable), .refused:
            state = .failed
            finishedAt = .now
        default: return false
        }
        return true
    }
}

struct RunReport: Codable, Sendable {
    var runs: [HostRun]
    var distributions: [DistributionRun]?
    var authorizations: [KeyJobStatus]?
    var warning: String?

    func work(on runner: ListedMac) -> InterruptedWork {
        var work = InterruptedWork()
        // Archives and older runs record only the runner's name. Warn for every possible match.
        for run in runs {
            let matches = run.runnerID.map { $0 == runner.id } ?? (run.runner == runner.name)
            if matches || run.submittingRunnerID == runner.id {
                work.include(run)
                if !matches { work.includesOtherRunners = true }
            }
        }
        for run in distributions ?? [] where run.stage == .building && run.runner == runner.name {
            work.include(run)
        }
        return work
    }
}

/// Work tied to a connection or to this coordinator. A run stays in history while its results are in transit.
struct InterruptedWork {
    var runs = 0
    var queued = 0
    var transfers = 0
    var archives = 0
    var uploads = 0
    var signingRequests = 0
    var githubJobs = 0
    var vmJobs = 0
    var includesOtherRunners = false

    mutating func include(_ run: HostRun) {
        guard run.finishedAt == nil else { return }
        switch run.state {
        case .queued: queued += 1
        case .transferring, .running: runs += 1
        case .collecting: transfers += 1
        case .succeeded, .failed, .interrupted: break
        }
    }

    mutating func include(_ run: DistributionRun) {
        switch run.stage {
        case .building: archives += 1
        case .preparing, .sending: uploads += 1
        default: break // Apple continues processing a build after the upload.
        }
    }

    enum Action { case quit, removePairing }

    func message(for action: Action = .removePairing, on mac: String? = nil, uncertain: Bool = false) -> String? {
        var sentences: [String] = []
        let verb = uncertain ? "may" : "will"
        func stop(_ count: Int, _ name: String, location: String? = nil) {
            guard count > 0 else { return }
            let suffix = location.map { " on \($0)" } ?? ""
            sentences.append("\(count) \(name)\(count == 1 ? "" : "s")\(suffix) \(verb) stop.")
        }
        stop(runs, "run", location: includesOtherRunners ? nil : mac)
        if queued > 0 {
            let jobs = "\(queued) queued \(queued == 1 ? "run" : "runs")"
            switch action {
            case .quit:
                sentences.append("\(jobs) may resume if this Mac reconnects within a minute.")
                sentences.append("To cancel a run, stop it on the Mac that submitted it.")
            case .removePairing: sentences.append("\(jobs) \(verb) be cancelled.")
            }
        }
        stop(transfers, "result transfer", location: includesOtherRunners ? nil : mac)
        stop(archives, "archive", location: mac)
        stop(uploads, "TestFlight upload")
        stop(signingRequests, "signing request")
        stop(githubJobs, "GitHub Actions job", location: "this Mac")
        stop(vmJobs, "GitHub Actions job", location: "public VMs")
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }
}

extension HostSettingsModel {
    /// Count assignments from the coordinator. A slot report can already include those same jobs.
    var jobsPerMac: [UUID: Int] {
        var counts = GitHubJobDispatch.reservationsByMac(in: github.jobQueues)
        let local = management.hostID
        for run in operations.history.unfinishedRuns {
            switch run.state {
            case .transferring, .running: counts[run.runnerID ?? local, default: 0] += 1
            case .queued, .collecting, .succeeded, .failed, .interrupted: break
            }
        }
        if case .building(_, let mac) = distribution.archiveProgress {
            counts[mac ?? local, default: 0] += 1
        }
        // A local VM installed before native pairing keeps its original identifier.
        if let vm = vmControls?.pairingID, vm != local {
            let total = counts[local, default: 0] + counts[vm, default: 0]
            counts[local] = total
            counts[vm] = total
        }
        return counts
    }

    func runReport(for client: UUID? = nil) async -> RunReport {
        var report = await operations.history.report()
        report.authorizations = keyJobs.statuses(for: client ?? management.hostID)
        managedMacs.identifySubmitters(in: &report)
        let deliveries = distribution.history(settings: self)
        if !deliveries.isEmpty { report.distributions = deliveries }
        if let warning = distribution.issue(visibleTo: self) {
            report.warning = [report.warning, warning].compactMap { $0 }.joined(separator: " ")
        }
        return report
    }
}

/// Only the coordinator records a submission, including attempts that move between runners.
@MainActor
final class RunHistory {
    private enum StoredField: String, CodingKey { case client }

    private let file: URL
    let durations: JobDurations
    let audit: SubmissionAudit?
    private var collecting: [HostRun.ID: JobDurations.Sample] = [:]
    private var lostAdmissions: Set<HostRun.ID> = []
    private var runs: [HostRun] = []
    var unfinishedRuns: [HostRun] { runs.filter { $0.finishedAt == nil } }
    private var readError: String?
    private var write: Task<String?, Never>?

    init(root: URL, audit: SubmissionAudit? = nil) {
        self.audit = audit
        file = root.appending(path: "RunHistory.json")
        durations = JobDurations(root: root)
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .custom { path in
                guard let field = path.last, field.stringValue != "dashboard" else { return StoredField.client }
                return field
            }
            runs = try decoder.decode([HostRun].self, from: Data(contentsOf: file))
            let unfinished = runs.indices.filter { runs[$0].finishedAt == nil }
            for index in unfinished {
                runs[index].state = .interrupted
                runs[index].finishedAt = .now
                audit?.transition(runs[index], reason: "coordinatorRestart")
            }
            if !unfinished.isEmpty { save() }
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            // Keep the previous file intact when it cannot be read.
            readError = "The coordinator could not load run history. New runs will be available only until XcodeHomeRunner restarts."
        }
    }

    func flush() async {
        _ = await write?.value
        _ = await durations.warning()
    }

    func report() async -> RunReport {
        let warning = await write?.value
        let warnings = [readError ?? warning, await durations.warning()].compactMap { $0 }
        return RunReport(runs: runs, warning: warnings.isEmpty ? nil : warnings.joined(separator: " "))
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
                return "Could not save run history. Check disk space and permissions on the coordinator."
            }
        }
    }

    @discardableResult
    func begin(_ initial: HostRun) -> HostRun.ID {
        var run = initial
        run.attemptID = UUID()
        run.attemptNumber = 1
        run.historyStartedAt = .now
        var retry = false
        if let index = runs.firstIndex(where: { $0.id == run.id }) {
            // A dropped admission response can cause another dispatch even after we sent the reply.
            guard lostAdmissions.remove(run.id) != nil || runs[index].state == .interrupted || (runs[index].state == .failed && runs[index].exitCode == nil)
            else { return run.id }
            run.attemptNumber = (runs[index].attemptNumber ?? 1) + 1
            run.historyStartedAt = runs[index].historyStartedAt ?? run.historyStartedAt
            runs[index] = run
            retry = true
        } else {
            runs.insert(run, at: runs.firstIndex { $0.requestedAt <= run.requestedAt } ?? runs.endIndex)
        }
        audit?.begin(run, retry: retry)
        save()
        return run.id
    }

    func interrupt(_ id: HostRun.ID, queuedOnly: Bool = false, holding: Bool = false, reason: String = "connectionLost") {
        guard let index = runs.firstIndex(where: { $0.id == id }), runs[index].finishedAt == nil,
              !queuedOnly || runs[index].state == .queued,
              !holding || runs[index].state != .queued else { return }
        runs[index].state = .interrupted
        runs[index].finishedAt = .now
        collecting[id] = nil
        if lostAdmissions.remove(id) == nil { audit?.transition(runs[index], reason: reason) }
        save()
    }

    func record(_ reply: HostLinkReply, for id: HostRun.ID, runnerID: HostPairing.ID? = nil,
                measuring: (job: JobDurations.Job, coordinator: UUID)? = nil, at now: Date = .now) {
        guard let index = runs.firstIndex(where: { $0.id == id }), runs[index].finishedAt == nil else { return }
        var run = runs[index]
        guard run.record(reply, runnerID: runnerID) else { return }
        runs[index] = run
        audit?.transition(run)
        // Results can take time to transfer, and a lost final reply interrupts an otherwise successful run.
        if case .operation(.exited) = reply, let measuring, let startedAt = run.startedAt {
            collecting[id] = .init(job: measuring.job, mac: run.runnerID ?? measuring.coordinator, startedAt: startedAt, exitedAt: now)
        }
        if run.finishedAt != nil, let sample = collecting.removeValue(forKey: id), run.state == .succeeded, !run.skipped {
            durations.record(sample)
        }
        save()
    }

    private func lostAdmission(_ id: HostRun.ID, runnerID: UUID?) {
        guard var run = runs.first(where: { $0.id == id && $0.state == .queued }) else { return }
        lostAdmissions.insert(id)
        run.state = .interrupted
        run.runnerID = runnerID
        audit?.transition(run, reason: "acceptanceReplyLost")
    }

    func tracking(_ run: HostRun, reply: @escaping @Sendable (HostLinkReply) async throws -> Void)
        -> @Sendable (HostLinkReply) async throws -> Void {
        let send = trackingDispatch(run, tracksQueue: true, reply: reply)
        return { try await send($0, nil) }
    }

    typealias DispatchReply = @Sendable (HostLinkReply, HostPairing.ID?) async throws -> Void

    func trackingDispatch(_ run: HostRun, tracksQueue: Bool,
                          measuring: (job: JobDurations.Job, coordinator: UUID)? = nil,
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
                do { try await reply(answer) }
                catch {
                    if case .operation(.accepted) = answer { await self.lostAdmission(id, runnerID: runnerID) }
                    throw error
                }
                await self.record(answer, for: id, runnerID: runnerID)
            default:
                await self.record(answer, for: id, measuring: measuring)
                try await reply(answer)
            }
        }
    }
}
