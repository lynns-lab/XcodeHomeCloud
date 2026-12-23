import Foundation

/// Only identifiers and stage metadata leave the distribution ledger.
package struct DistributionEvent: Sendable {
    package let action: String
    package let restricted: Bool
    package let repository: Int?
    package let runID: UUID?
    package let operationID: UUID?
    package let client: UUID?
    package let runner: UUID?
    package let outcome: String
    package let reason: String?
    package let details: [String: String]

    init(_ action: String, _ outcome: String, client: UUID?, run: DistributionRun? = nil,
         plan: ArchivePlan? = nil, repository: Int? = nil, runner: UUID? = nil,
         reason: String? = nil, operationID: UUID? = nil, restricted: Bool = false, details: [String: String] = [:]) {
        let plan = plan ?? run?.plan
        self.action = action
        self.restricted = restricted
        self.repository = plan?.environment.id ?? repository
        self.runID = plan?.id
        self.operationID = operationID ?? plan?.id
        self.client = client
        self.runner = runner
        self.outcome = outcome
        self.reason = reason
        var fields = details
        if let plan {
            fields["distributionID"] = plan.id.uuidString
            fields["commit"] = plan.commit
            fields["buildNumber"] = String(plan.number)
            fields["delivery"] = plan.delivery.rawValue
            fields["environmentRevision"] = plan.environment.revision.uuidString
        }
        if let run {
            fields["stage"] = run.stage.rawValue
            fields["archiveOperatorID"] = run.operatorID.uuidString
            fields["runner"] = run.runner
            fields["appleBuildID"] = run.appleID
            if run.cleanupWarning != nil { fields["cleanupWarning"] = "true" }
            let attempt = run.attempts + (run.stage == .preparing ? 1 : 0)
            if attempt > 0 {
                fields["attemptID"] = "\(run.id.uuidString)/upload/\(attempt)"
                fields["attempt"] = String(attempt)
            }
        }
        self.details = fields
    }
}

extension DistributionRun {
    var auditOutcome: String {
        if cancelled == true { return "cancelled" }
        switch stage {
        case .building, .preparing, .sending, .processing, .compliance: return "pending"
        case .interrupted: return "interrupted"
        case .buildFailed, .failed, .rejected: return "failed"
        case .archived, .ready, .testing: return "succeeded"
        case .unknown: return "unknown"
        case .expired: return "expired"
        }
    }
}
