import Foundation
import ParameterStoreKit
import XcodeRunnerKit

/// A settings save, its reply and subsequent registration work can run on different tasks.
struct AuditOperation: Sendable {
    @TaskLocal static var current: Self?
    var id = UUID()
    var requester: UUID?
    var requesterName: String?
    var source = "app"
}

struct AuditTrace: Encodable {
    struct Summary: Encodable {
        var outcome: String
        var steps: Int
    }

    let events: [AuditEvent]
    let gaps: [String]

    private let workflow: Bool
    private let dispatchID: String?

    init(events: [AuditEvent], gaps: [String], workflow: Bool = false, dispatchID: String? = nil) {
        self.workflow = workflow || dispatchID != nil
        self.dispatchID = dispatchID
        var missing = Set(gaps)
        let dispatches = Dictionary(grouping: events.filter { $0.details["dispatchID"] != nil }) { $0.details["dispatchID"] }
        for (id, group) in dispatches where self.workflow {
            guard let id, group.contains(where: { $0.event == "dispatch.listenerExit" }) ||
                (group.contains(where: { $0.event == "dispatch.released" }) &&
                 group.contains(where: { $0.event == "dispatch.dispatched" || $0.category == "runner" || $0.identifiesWorkflowJob })) else { continue }
            for stage in ["listenerExit", "cleanup"] where !group.contains(where: { $0.event == "runner." + stage }) {
                missing.insert("missingRunnerReport/" + id + "/" + stage)
            }
        }
        self.gaps = missing.sorted()
        // A runner may send an earlier step in a later batch. Order only its submission
        // events by the source sequence, leaving unrelated events in recording order.
        let indices = events.indices.filter { events[$0].category == "submission" }
        var ordered = events
        let groups = Dictionary(grouping: indices) { events[$0].details["attemptID"] ?? events[$0].eventID }
        // The attempt counter restarts if Runs evicts the submission before the audit log expires.
        func order(_ indices: [Int]) -> (TimeInterval, Int, Date, Int) {
            let start = indices.map { events[$0].occurredAt }.min() ?? .distantPast
            guard let first = indices.first else { return (0, 0, start, 0) }
            let fields = events[first].details
            return (fields["historyStartedAt"].flatMap(Double.init) ?? start.timeIntervalSince1970,
                    fields["attempt"].flatMap(Int.init) ?? 1, start, first)
        }
        let attempts = groups.values.sorted { order($0) < order($1) }
        let steps = attempts.flatMap { group in
            group.map { events[$0] }.sorted {
                (Int($0.details["sequence"] ?? "") ?? Int.max) < (Int($1.details["sequence"] ?? "") ?? Int.max)
            }
        }
        for (index, event) in zip(indices, steps) { ordered[index] = event }
        let observations = events.indices.filter { events[$0].category == "runner" && events[$0].details["dispatchID"] != nil }
        for group in Dictionary(grouping: observations, by: { events[$0].details["dispatchID"] }).values {
            let sorted = group.sorted {
                (Int(events[$0].details["sequence"] ?? "") ?? Int.max) < (Int(events[$1].details["sequence"] ?? "") ?? Int.max)
            }
            for (index, source) in zip(group, sorted) { ordered[index] = events[source] }
        }
        self.events = ordered
    }

    var attempts: [String] {
        var seen = Set<String>()
        return events.compactMap { $0.details["attemptID"] }.filter { seen.insert($0).inserted }
    }

    var summary: Summary {
        if workflow && !events.contains(where: { $0.category == "dispatch" }) {
            return Summary(outcome: "unknown", steps: events.count)
        }
        if let latest = events.last(where: { $0.category == "submission" }) {
            return Summary(outcome: latest.event == "submission.finished" ? latest.outcome : "pending", steps: events.count)
        }
        if let latest = events.last(where: {
            $0.category == "distribution" && $0.event != "distribution.cancel" && $0.event != "distribution.upload" &&
                !($0.event == "distribution.appleStatus" && $0.reason != nil)
        }) {
            return Summary(outcome: latest.outcome, steps: events.count)
        }
        if let last = events.last, last.category == "signing", !events.contains(where: { $0.category == "dispatch" }) {
            let complete = ["signing.receipt", "keys.authorization"].contains(last.event) || !["requested", "succeeded"].contains(last.outcome)
            return Summary(outcome: complete ? last.outcome : "pending", steps: events.count)
        }
        if events.contains(where: { $0.category == "dispatch" }) {
            return Summary(outcome: dispatchOutcome, steps: events.count)
        }
        if let listener = events.last(where: { $0.event == "runner.listenerExit" }) {
            return Summary(outcome: listener.outcome, steps: events.count)
        }
        let results = Set(events.map(\.outcome))
        let outcome = ["failed", "refused", "unknown", "pending", "cancelled", "superseded"].first(where: results.contains)
            ?? events.last?.outcome ?? "unknown"
        return Summary(outcome: outcome, steps: events.count)
    }

    private var dispatchOutcome: String {
        // A --dispatch trace includes prior attempts for context, but only the
        // last reservation determines its outcome. Workflow traces aggregate jobs.
        let reservation = dispatchID.map { id in
            let predecessors = Set(events.flatMap { [$0.details["previousDispatchID"], $0.details["failedDeliveryID"]].compactMap { $0 } })
            let latest = events.last { event in
                guard event.category == "dispatch", let current = event.details["dispatchID"] else { return false }
                return !predecessors.contains(current)
            }
            return latest?.details["dispatchID"] ?? id
        }
        let history = reservation.map { id in events.filter { $0.details["dispatchID"] == id } } ?? events
        let decisions = history.filter { $0.category == "dispatch" }
        let reports = history.filter(\.identifiesWorkflowJob).map { event in
            guard event.category == "signing", let id = event.details["dispatchID"] else { return event }
            // Keep the signing operation intact in the raw trace. Only use its
            // verified assignment as pickup evidence when computing the summary.
            var evidence = event
            evidence.operationID = id
            return evidence
        }
        let operations = Dictionary(grouping: reports, by: \.operationID)
        // A repeated start can fill in a job UUID or runner ID that an earlier message omitted.
        // Only join a partial report when every known runner agrees.
        var aliases: [String: Set<String>] = [:]
        for group in operations.values {
            let scope = (group.first?.repository ?? "") + "/" + (group.first?.details["scaleSetID"] ?? "") + "/"
            let jobs = Set(group.compactMap { $0.details["scaleSetJobID"] })
            for request in Set(group.compactMap({ $0.details["runnerRequestID"] })) where request != "0" {
                aliases[scope + request, default: []].formUnion(jobs)
            }
        }
        let identities = operations.mapValues { group -> (job: String, runner: String?, dispatch: String?, run: String?, attempt: String?) in
            func field(_ key: String) -> String? { group.lazy.compactMap { $0.details[key] }.first }
            let scope = (group.first?.repository ?? "") + "/" + (field("scaleSetID") ?? "") + "/"
            let job: String
            if let id = field("scaleSetJobID") { job = scope + id }
            else if let request = field("runnerRequestID"), request != "0" {
                let known = aliases[scope + request] ?? []
                job = scope + (known.count == 1 ? known.first ?? request : request)
            }
            else { job = group.first?.operationID ?? "" }
            return (job, field("runnerID"), field("dispatchID"), field("githubRunID"), field("attempt"))
        }
        // Each JIT registration serves one job, even if the queue reuses a request ID
        // on another attempt. A report without a runner needs an unambiguous match.
        let byRunner = Dictionary(grouping: identities.values.filter { $0.runner != nil }, by: { $0.runner })
        let grouped = Dictionary(grouping: identities.values, by: \.job)
        let matches = grouped.mapValues { group in
            (runners: Set(group.compactMap(\.runner)), dispatches: Set(group.compactMap(\.dispatch)),
             runs: Set(group.compactMap(\.run)), attempts: Set(group.compactMap(\.attempt)))
        }
        let jobs = Dictionary(grouping: reports) { event -> String in
            guard let key = identities[event.operationID], let known = matches[key.job] else { return event.operationID }
            let inferred: String?
            if key.runner == nil, known.attempts.count <= 1 || key.attempt != nil,
               known.runs.count <= 1 || key.run != nil, known.dispatches.count <= 1 || key.dispatch != nil {
                let candidates = grouped[key.job, default: []].filter { peer in
                    if known.attempts.count > 1 && peer.attempt != key.attempt { return false }
                    if known.runs.count > 1 && peer.run != key.run { return false }
                    if known.dispatches.count > 1 && peer.dispatch != key.dispatch { return false }
                    return true
                }
                let runners = Set(candidates.compactMap(\.runner))
                inferred = runners.count == 1 ? runners.first : nil
            } else { inferred = nil }
            if let runner = key.runner ?? inferred,
               let peers = byRunner[runner], peers.allSatisfy({ peer in
                   (peer.run == nil || key.run == nil || peer.run == key.run) &&
                   (peer.attempt == nil || key.attempt == nil || peer.attempt == key.attempt)
               }) {
                return (event.repository ?? "") + "/runner/" + runner
            }
            var identifier = key.job
            if known.runs.count > 1 { identifier += "/run/" + (key.run ?? event.operationID) }
            if known.attempts.count > 1 { identifier += "/attempt/" + (key.attempt ?? event.operationID) }
            if known.runners.count > 1 { identifier += "/runner/" + (key.runner ?? event.operationID) }
            if known.dispatches.count > 1 { identifier += "/dispatch/" + (key.dispatch ?? event.operationID) }
            if known.runs.count <= 1 && known.attempts.count <= 1 && known.runners.count <= 1 && known.dispatches.count == 1 {
                return known.dispatches.first ?? identifier
            }
            return identifier
        }
        func runID(_ group: [AuditEvent]) -> String? {
            guard let repository = group.first?.repository,
                  let run = group.lazy.compactMap({ $0.details["githubRunID"] }).first else { return nil }
            return repository + "/" + run
        }
        func attempt(_ group: [AuditEvent]) -> Int? {
            let confirmed = group.filter { $0.event == "dispatch.actionsJob" || $0.category == "signing" }
            return confirmed.compactMap { $0.details["attempt"].flatMap(Int.init) }.max()
                ?? group.compactMap { $0.details["attempt"].flatMap(Int.init) }.max()
        }
        var latest = [String: Int]()
        for group in jobs.values {
            if let id = runID(group), let number = attempt(group) {
                latest[id] = max(latest[id] ?? number, number)
            }
        }
        let outcomes = jobs.values.compactMap { group -> String? in
            if let id = runID(group), let number = attempt(group), let mostRecent = latest[id],
               number < mostRecent { return nil }
            if let confirmed = group.last(where: { $0.event == "dispatch.actionsJob" && $0.details["conclusion"] != nil }) {
                return HostRun.State.action(status: confirmed.outcome, conclusion: confirmed.details["conclusion"]) == .failed
                    ? "failed" : confirmed.outcome
            }
            if group.contains(where: { $0.event == "dispatch.jobCompleted" || $0.outcome == "completed" }) { return "completed" }
            if let dispatch = group.compactMap({ $0.details["dispatchID"] }).first {
                let history = history.filter { $0.details["dispatchID"] == dispatch }
                if let listener = history.last(where: { $0.event == "runner.listenerExit" }) {
                    return listener.outcome == "failed" ? "failed" : "unknown"
                }
                if let exit = history.last(where: { $0.event == "dispatch.listenerExit" }) {
                    return exit.outcome == "failed" ? "failed" : "unknown"
                }
                if history.contains(where: { $0.event == "dispatch.released" }) { return "unknown" }
            }
            return "running"
        }
        if outcomes.contains("running") { return "running" }
        if outcomes.contains("failure") || outcomes.contains("failed") { return "failed" }
        if outcomes.contains("unknown") { return "unknown" }
        if let outcome = outcomes.first { return outcomes.allSatisfy { $0 == outcome } ? outcome : "completed" }
        if let exit = history.last(where: { $0.event == "runner.listenerExit" }) {
            return ["failed", "cancelled"].contains(exit.outcome) ? exit.outcome : "unknown"
        }
        return deliveryOutcome(decisions)
    }

    private func deliveryOutcome(_ decisions: [AuditEvent]) -> String {
        let states = ["dispatch.reserved", "dispatch.delivery", "dispatch.withdrawn", "dispatch.dispatched", "dispatch.withdrawalRescinded"]
        if let last = decisions.last(where: { states.contains($0.event) }) {
            if ["delivered", "pending"].contains(last.outcome), let exit = decisions.last(where: {
                $0.event == "dispatch.listenerExit" && $0.operationID == last.operationID
            }) { return exit.outcome == "failed" ? "failed" : "unknown" }
            if ["delivered", "pending"].contains(last.outcome), decisions.contains(where: {
                $0.event == "dispatch.released" && $0.operationID == last.operationID
            }) { return "unknown" }
            return last.outcome
        }
        if let exit = decisions.last(where: { $0.event == "dispatch.listenerExit" }) {
            return exit.outcome == "failed" ? "failed" : "unknown"
        }
        return decisions.contains(where: { $0.event == "dispatch.released" }) ? "unknown" : "pending"
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(1, forKey: .schemaVersion)
        try container.encode(summary, forKey: .summary)
        try container.encode(attempts, forKey: .attempts)
        try container.encode(events, forKey: .events)
        try container.encode(gaps, forKey: .gaps)
    }
    private enum CodingKeys: CodingKey { case schemaVersion, summary, attempts, events, gaps }
}

extension HostSettingsModel {
    func recordChange(_ name: String, _ outcome: String = "succeeded", mac: UUID? = nil,
                      details: [String: String] = [:], operation: UUID? = nil,
                      repository: Int? = nil, reason: String? = nil, restricted: Bool = false) {
        do { try management.restorePairingsIfNeeded() }
        catch { installation.auditQueue.reportAuditLoss(at: .now, destination: "unknown"); return }
        var event = auditEvent(name, category: String(name.prefix { $0 != "." }), mac: mac, outcome: outcome)
        if let operation { event.operationID = operation.uuidString }
        event.details = details
        event.repository = repository.map(String.init)
        event.reason = reason
        event.restricted = restricted
        submitAudit(event)
    }

    func recordSetting(_ field: String, previous: [String: String], current: [String: String],
                       mac: UUID? = nil, outcome: String = "succeeded") {
        var diff = [String: String]()
        for key in Set(previous.keys).union(current.keys) where previous[key] != current[key] {
            diff["before." + key] = previous[key]
            diff["after." + key] = current[key]
        }
        let status = field == "prepareVM" && outcome == "succeeded" ? "pending" : outcome
        recordChange("configuration." + field, status, mac: mac, details: diff)
    }

    func recordDelivery(_ delivery: Result<Void, any Error>) {
        switch delivery {
        case .success: recordChange("operation.reply")
        case .failure: recordChange("operation.reply", "unknown", reason: "replyLost")
        }
    }
}

extension HostSettingsRequest {
    var isChange: Bool {
        if case .read = self { return false }
        return true
    }

    var auditedField: String? {
        switch self {
        case .configureRunner, .configureSharedRunner: "limits"
        case .saveRunnerLabels: "labels"
        case .saveStorage: "storage"
        case .saveXcode: "xcode"
        case .saveBuildService: "buildService"
        case .saveJobDefaults: "jobDefaults"
        case .restart, .restartStoppingVMs: "restartRequested"
        case .prepareVM: "prepareVM"
        case .changeVM(.saveStorage, _): "vmStorage"
        case .changeVM(.setVMCount, _): "vmCount"
        default: nil
        }
    }
}

extension HostSettingsReport {
    func auditValues(_ field: String) -> [String: String] {
        switch field {
        case "limits":
            guard let pool = poolStatus?.configuration else { return [:] }
            let retention: String = switch pool.simulatorRetention {
            case .forever: "forever"
            case .idleTimeout(let minutes): String(minutes)
            }
            return ["simulator": String(pool.maximumConcurrentJobs),
                    "macOS": pool.macOSJobs.map(String.init) ?? "default",
                    "checks": pool.checkJobs.map(String.init) ?? "default",
                    "vmCount": pool.vmCount.map(String.init) ?? "default",
                    "shareSimulatorSlots": String(pool.shareSimulatorSlots ?? false),
                    "simulatorRetentionMinutes": retention]
        case "labels":
            guard runnerLabelsReadError == nil else { return [:] }
            return ["labels": runnerLabels.sorted().joined(separator: ",")]
        case "xcode":
            guard xcodeError == nil else { return [:] }
            guard let savedDeveloperDirectory else { return ["xcode": "default"] }
            return ["xcode": installedXcodes.first { $0.developerDirectory == savedDeveloperDirectory }?.name ?? "custom"]
        case "storage": return ["configured": String(savedStorageDirectory != nil), "pending": String(storageChangeIsPending)]
        case "buildService": return ["configured": String(savedBuildService != nil)]
        case "jobDefaults":
            guard let jobOptions else { return [:] }
            var values = ["buildSettings": String(jobOptions.buildSettings.count), "environment": String(jobOptions.environment.count),
                          "swiftBatchCount": jobOptions.swiftBatchCount.map(String.init) ?? "automatic",
                          "swiftBuild": jobOptions.swiftBuild?.version ?? "runner default"]
            values["swiftBuildRepository"] = jobOptions.swiftBuildSource?.repository
            values["swiftBuildAsset"] = jobOptions.swiftBuildSource?.asset
            values["swiftBuildSHA256"] = jobOptions.swiftBuild?.hexDigest
            return values
        case "vmCount", "vmStorage": return publicVM?.details?.auditValues(field) ?? [:]
        default: return [:]
        }
    }
}

extension PublicRunnerStatus.Details {
    func auditValues(_ field: String) -> [String: String] {
        if field == "vmCount" { return vmCount.map { ["vmCount": String($0)] } ?? [:] }
        return storage.map { ["pending": String($0.pending != nil)] } ?? [:]
    }
}

extension PairedMacs.Status {
    var auditName: String {
        switch self {
        case .notFound: "notFound"
        case .checking: "checking"
        case .online: "online"
        case .rejected: "rejected"
        case .incompatible: "incompatible"
        case .unreachable: "unreachable"
        }
    }
}
