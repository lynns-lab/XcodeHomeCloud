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

    init(events: [AuditEvent], gaps: [String]) {
        self.gaps = gaps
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
        self.events = ordered
    }

    var attempts: [String] {
        var seen = Set<String>()
        return events.compactMap { $0.details["attemptID"] }.filter { seen.insert($0).inserted }
    }

    var summary: Summary {
        if let latest = events.last(where: { $0.category == "submission" }) {
            return Summary(outcome: latest.event == "submission.finished" ? latest.outcome : "pending", steps: events.count)
        }
        if let latest = events.last(where: {
            $0.category == "distribution" && $0.event != "distribution.cancel" && $0.event != "distribution.upload" &&
                !($0.event == "distribution.appleStatus" && $0.reason != nil)
        }) {
            return Summary(outcome: latest.outcome, steps: events.count)
        }
        if let last = events.last, last.category == "signing" {
            let complete = last.event == "signing.receipt" || !["requested", "succeeded"].contains(last.outcome)
            return Summary(outcome: complete ? last.outcome : "pending", steps: events.count)
        }
        if events.contains(where: { $0.category == "dispatch" }) {
            let actions = events.filter { $0.event == "dispatch.actionsJob" }
            let result: String
            if actions.contains(where: { $0.outcome == "failure" }) { result = "failed" }
            else if let job = actions.last { result = job.outcome }
            else if events.contains(where: { $0.event == "dispatch.jobCompleted" }) { result = "completed" }
            else if let last = events.last(where: { ["dispatch.delivery", "dispatch.jobStarted", "dispatch.withdrawn",
                                                       "dispatch.dispatched", "dispatch.listenerExit"].contains($0.event) }) {
                result = last.event == "dispatch.listenerExit" && last.outcome == "finished" ? "unknown" : last.outcome
            } else { result = "pending" }
            return Summary(outcome: result, steps: events.count)
        }
        let results = Set(events.map(\.outcome))
        let outcome = ["failed", "refused", "unknown", "pending", "cancelled", "superseded"].first(where: results.contains)
            ?? events.last?.outcome ?? "unknown"
        return Summary(outcome: outcome, steps: events.count)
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
        case .saveJobOptions: "jobDefaults"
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
            return ["buildSettings": String(jobOptions.buildSettings.count), "environment": String(jobOptions.environment.count)]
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
