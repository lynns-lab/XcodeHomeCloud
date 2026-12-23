import Foundation
import XcodeRunnerKit

enum AuditGrouping: String, Codable, CaseIterable, Sendable {
    case mac, repository, reason
}

struct AuditSummary: Codable, Sendable {
    struct Timing: Codable, Sendable {
        let samples: Int
        let missing: Int
        let medianMS: Double?
        let p95MS: Double?

        init(_ values: [Int], attempts: Int) {
            samples = values.count
            missing = attempts - samples
            guard !values.isEmpty else {
                medianMS = nil
                p95MS = nil
                return
            }
            let sorted = values.sorted()
            let middle = sorted.count / 2
            medianMS = (Double(sorted[(sorted.count - 1) / 2]) + Double(sorted[middle])) / 2
            p95MS = Double(sorted[sorted.count - 1 - sorted.count / 20])
        }
    }

    struct Example: Codable, Sendable {
        let eventID: String
        let operationID: String
        let dispatchID: String?
        let submissionID: String?
        let outcome: String
        let reason: String?

        init(_ event: AuditEvent) {
            eventID = event.eventID
            operationID = event.operationID
            dispatchID = event.details["dispatchID"]
            submissionID = event.details["submissionID"]
            outcome = event.outcome
            reason = event.reason
        }
    }

    struct Group: Codable, Sendable {
        let key: String
        var macName: String?
        var events = 0
        var jobs = 0
        var dispatchAttempts = 0
        var submissionAttempts = 0
        var retries = 0
        var failures = 0
        var successes = 0
        var cancelled = 0
        var skipped = 0
        var unknown = 0
        var denominator = 0
        var failureRate: Double?
        var durations = [String: Timing]()
        var examples = [Example]()
    }

    let groupBy: AuditGrouping
    let groups: [Group]
}

/// The coordinator scans matching rows newest first. Retain only the facts needed
/// per attempt, so candidate lists and repeated observations don't weight the statistics.
struct AuditAggregation {
    let groupBy: AuditGrouping

    private struct Attempt {
        var latest: AuditEvent
        var selected: AuditEvent?
        var terminal: AuditEvent?
        var failure: AuditEvent?
        var runnerExit: AuditEvent?
        var conclusion: AuditEvent?
        var job: String?
        var retry = false
        var times = [String: Int]()

        mutating func add(_ event: AuditEvent) {
            let fields = event.details
            let isSubmission = event.category == "submission"
            if isSubmission {
                job = "submission/" + event.operationID
                retry = retry || fields["retry"] == "true" || (Int(fields["attempt"] ?? "") ?? 1) > 1
            } else {
                if event.identifiesWorkflowJob, let id = fields["dispatchID"] {
                    // A one-job registration can get a different job from the original demand.
                    job = "dispatch/" + id
                }
                retry = retry || fields["previousDispatchID"] != nil || fields["failedDeliveryID"] != nil
            }
            if event.event == "dispatch.reserved" || (event.event == "submission.finished" && UUID(uuidString: event.mac) != nil) {
                selected = event
            } else if event.event == "submission.candidate" && selected?.event != "submission.finished" {
                let sequence = fields["sequence"].flatMap(Int.init) ?? 0
                if selected == nil || sequence > (selected?.details["sequence"].flatMap(Int.init) ?? 0) { selected = event }
            }
            if event.event == "dispatch.actionsJob", fields["conclusion"] != nil, conclusion == nil { conclusion = event }
            if event.event == "runner.listenerExit" { runnerExit = event }
            if ["submission.finished", "dispatch.delivery"].contains(event.event), terminal == nil { terminal = event }
            if event.event == "dispatch.withdrawn" || event.event == "dispatch.withdrawalRescinded" {
                if terminal == nil { terminal = event }
            }
            if event.outcome == "failed", !["runner.cleanup", "dispatch.released"].contains(event.event), failure == nil {
                failure = event
            }
            for key in ["queueMS", "startupMS", "executionMS", "transferMS"] {
                guard let value = fields[key].flatMap(Int.init), value >= 0 else { continue }
                if times[key] == nil || event.event == "runner.listenerExit" { times[key] = value }
            }
        }

        var result: AuditEvent {
            if let terminal, terminal.event == "submission.finished" { return terminal }
            return conclusion ?? runnerExit ?? failure ?? terminal ?? latest
        }
    }

    private struct Bucket {
        var group: AuditSummary.Group
        var jobs = Set<String>()
        var samples = [String: [Int]]()
        var latest: AuditSummary.Example?
        var failed: AuditSummary.Example?
        var retried: AuditSummary.Example?
        var unknown: AuditSummary.Example?

        init(_ key: String) { group = .init(key: key) }

        mutating func add(_ attempt: Attempt) {
            let result = attempt.result
            if let job = attempt.job { jobs.insert(job) }
            if result.category == "submission" { group.submissionAttempts += 1 }
            else { group.dispatchAttempts += 1 }
            if attempt.retry {
                group.retries += 1
                if retried == nil { retried = .init(result) }
            }
            for (key, value) in attempt.times { samples[key, default: []].append(value) }
            let status = result.event == "dispatch.actionsJob" && HostRun.State.action(status: result.outcome,
                conclusion: result.details["conclusion"]) == .failed ? "failure" : result.outcome
            switch status {
            case "succeeded" where result.event == "submission.finished", "success":
                group.successes += 1
            case "cancelled", "interrupted": group.cancelled += 1
            case "skipped", "neutral": group.skipped += 1
            case "failed" where attempt.failure != nil || result.event == "submission.finished",
                 "failure":
                group.failures += 1
                if failed == nil { failed = .init(result) }
            default:
                group.unknown += 1
                if unknown == nil { unknown = .init(result) }
            }
        }

        func finish() -> AuditSummary.Group {
            var value = group
            value.jobs = jobs.count
            value.denominator = value.successes + value.failures
            if value.denominator > 0 { value.failureRate = Double(value.failures) / Double(value.denominator) }
            for key in ["queue", "startup", "execution", "transfer"] {
                value.durations[key] = .init(samples[key + "MS"] ?? [], attempts: value.dispatchAttempts + value.submissionAttempts)
            }
            var seen = Set<String>()
            value.examples = [failed, retried, unknown, latest].compactMap { $0 }.filter { seen.insert($0.eventID).inserted }
            return value
        }
    }

    private var attempts = [String: Attempt]()
    private var buckets = [String: Bucket]()

    init(groupBy: AuditGrouping) { self.groupBy = groupBy }

    private func key(_ event: AuditEvent) -> String {
        switch groupBy {
        case .mac: event.mac
        case .repository: event.repository ?? "(none)"
        case .reason: event.reason ?? event.details["conclusion"] ?? "(none)"
        }
    }

    mutating func add(_ event: AuditEvent) {
        let group = key(event)
        buckets[group, default: Bucket(group)].group.events += 1
        if buckets[group]?.latest == nil { buckets[group]?.latest = .init(event) }
        if groupBy == .mac, buckets[group]?.group.macName == nil { buckets[group]?.group.macName = event.macName }
        guard event.event != "dispatch.attributed",
              ["submission", "dispatch", "runner"].contains(event.category) || event.identifiesWorkflowJob,
              event.event != "submission.candidate" || event.outcome == "selected", event.event != "dispatch.candidate",
              let id = event.details["attemptID"] ?? event.details["dispatchID"] else { return }
        let scope = event.category == "submission" ? event.operationID : "dispatch"
        attempts[scope + "/" + id, default: Attempt(latest: event)].add(event)
    }

    mutating func finish() -> AuditSummary {
        for id in attempts.keys.sorted() {
            guard let attempt = attempts[id] else { continue }
            let group = key(groupBy == .mac ? attempt.selected ?? attempt.result : attempt.result)
            buckets[group, default: Bucket(group)].add(attempt)
        }
        return AuditSummary(groupBy: groupBy, groups: buckets.keys.sorted().compactMap { buckets[$0]?.finish() })
    }
}
