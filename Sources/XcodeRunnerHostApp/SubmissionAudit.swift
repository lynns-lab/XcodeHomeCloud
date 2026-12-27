import ComputeKit
import Foundation

@MainActor
final class SubmissionAudit {
    private struct Attempt {
        let id: String
        let number: Int
        let historyStartedAt: Date?
        var sequence = 0
        var since = ProcessInfo.processInfo.systemUptime
        var candidates: [String: [String: String]] = [:]
    }

    private struct Candidate {
        let time = Date()
        let mac: UUID?
        let name: String
        let result: String
        let fields: [String: String]
    }

    private var probes: [HostRun.ID: [Candidate]] = [:]
    private weak var host: HostSettingsModel?
    private var attempts: [HostRun.ID: Attempt] = [:]

    init(host: HostSettingsModel) { self.host = host }

    private var name: String { host?.management.name ?? "coordinator" }

    private static func project(_ name: String) -> String {
        if name.wholeMatch(of: /[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/) != nil { return name }
        return (name as NSString).lastPathComponent
    }

    func begin(_ run: HostRun, retry: Bool) {
        attempts[run.id] = Attempt(id: run.attemptID?.uuidString ?? UUID().uuidString, number: run.attemptNumber ?? 1,
                                      historyStartedAt: run.historyStartedAt)
        var details = ["action": run.action, "project": Self.project(run.project)]
        details[run.action == "workflow" ? "workflow" : "scheme"] = run.target
        details["destination"] = run.destination
        details["retry"] = String(retry)
        emit(run, "queued", "pending", fields: details)
        for candidate in probes.removeValue(forKey: run.id) ?? [] { record(candidate, for: run) }
    }

    func discardProbe(_ id: HostRun.ID) {
        probes[id] = nil
    }

    func transition(_ run: HostRun, reason: String? = nil) {
        switch run.state {
        case .queued: break
        case .transferring: emit(run, "checkout", "pending", duration: "queueMS")
        case .running: emit(run, "execution", "pending", duration: "checkoutMS")
        case .collecting:
            var fields = [String: String]()
            fields["exitCode"] = run.exitCode.map(String.init)
            fields["skipped"] = run.workflowSkipped.map(String.init)
            emit(run, "exit", run.workflowSkipped == true ? "skipped" : (run.exitCode == 0 ? "succeeded" : "failed"),
                 fields: fields, duration: run.startedAt == nil ? nil : "executionMS")
            emit(run, "results", "pending")
        case .succeeded, .failed, .interrupted:
            let stopped = run.state == .interrupted
            let delivered = !stopped && run.cleanupWarning != nil
            if delivered {
                emit(run, "transfer", "succeeded", duration: run.exitCode == nil ? nil : "transferMS")
                emit(run, "cleanup", run.cleanupWarning == true ? "warning" : "succeeded",
                     reason: run.cleanupWarning == true ? "cleanupWarning" : nil)
            }
            let outcome = reason == "connectionCancelled" ? "cancelled" : run.outcome
            let code = reason ?? (run.exitCode == nil ? "admissionOrExecutionFailed" : delivered ? nil : "transferFailed")
            var fields = ["stage": run.exitCode != nil ? "results" : run.startedAt != nil ? "execution" :
                            run.runner != nil ? "checkout" : "queue"]
            fields["exitCode"] = run.exitCode.map(String.init)
            emit(run, "finished", outcome, reason: code, fields: fields,
                 duration: !delivered && attempts[run.id] != nil ? "interruptedAfterMS" : nil)
            attempts[run.id] = nil
        }
    }

    func candidate(_ run: HostRun, mac: PairedMac?, result: String, fields: [String: String]) {
        let candidate = Candidate(mac: mac?.id, name: mac?.name ?? name, result: result, fields: fields)
        if attempts[run.id] == nil {
            probes[run.id, default: []].append(candidate)
        } else { record(candidate, for: run) }
    }

    private func record(_ candidate: Candidate, for run: HostRun) {
        var signature = candidate.fields
        signature["decision"] = candidate.result
        let id = candidate.mac?.uuidString ?? "coordinator"
        guard attempts[run.id]?.candidates[id] != signature else { return }
        attempts[run.id]?.candidates[id] = signature
        var target = run
        target.runnerID = candidate.mac
        target.runner = candidate.name
        emit(target, "candidate", candidate.result == "selected" ? "selected" : "excluded",
             reason: candidate.result, fields: candidate.fields, time: candidate.time)
    }

    private func emit(_ run: HostRun, _ step: String, _ outcome: String, reason: String? = nil,
                      fields: [String: String] = [:], duration: String? = nil, time: Date = .now) {
        var details = fields
        details["submissionID"] = run.id.submission.uuidString
        details["attemptID"] = attempts[run.id]?.id ?? run.attemptID?.uuidString
        details["attempt"] = String(attempts[run.id]?.number ?? run.attemptNumber ?? 1)
        let start = attempts[run.id]?.historyStartedAt ?? run.historyStartedAt
        details["historyStartedAt"] = start.map { String($0.timeIntervalSince1970) }
        attempts[run.id]?.sequence += 1
        details["sequence"] = attempts[run.id].map { String($0.sequence) }
        if let duration, let start = attempts[run.id]?.since {
            let now = ProcessInfo.processInfo.systemUptime
            details[duration] = String(Int((now - start) * 1000))
            attempts[run.id]?.since = now
        }
        let project = Self.project(run.project)
        host?.submitAudit(AuditEvent(operationID: run.id.client.uuidString + "/" + run.id.submission.uuidString,
                              occurredAt: time, actor: run.id.client.uuidString, actorName: run.client, source: "client",
                              mac: run.runnerID?.uuidString ?? "coordinator", macName: run.runner ?? name,
                              repository: project.contains("/") ? project : nil, category: "submission",
                              event: "submission." + step, outcome: outcome, reason: reason, details: details))
    }
}

extension RunnerRanking {
    func auditFields(for id: UUID, rank: Int, slots: RunnerSlots?, xcode: String?) -> [String: String] {
        let estimate = estimates.times[id]
        var fields = ["rank": String(rank), "rotation": String(rotation.firstIndex(of: id) ?? rank),
                      "samples": String(estimates.sampleCounts[id] ?? 0), "comparisons": String(estimates.comparisons[id] ?? 0),
                      "tieBreak": "rotation", "unit": estimates.seconds.isEmpty ? "ratio" : "seconds",
                      "activeOnMac": String(jobsPerMac[id, default: 0]), "weightedEstimate": String(cost(id))]
        fields["estimate"] = estimate.map { String($0) }
        fields["basis"] = estimate == nil ? "missing" : estimates.seconds.isEmpty || estimates.sampleCounts[id] == nil ? "relative" : "measured"
        if estimate == nil { fields["fallback"] = String(fallback) }
        fields["xcode"] = xcode
        fields["capacity"] = slots?.state ?? "unknown"
        fields["available"] = slots?.available.map(String.init)
        fields["limit"] = slots?.limit.map(String.init)
        for workload in slots?.workloads ?? [] {
            let pool = workload.sharedWorkloads == nil ? workload.id : "sharedNative"
            fields[pool + ".active"] = String(workload.active)
            fields[pool + ".limit"] = String(workload.limit)
            fields[pool + ".waiting"] = String(workload.waiting)
        }
        return fields
    }
}
