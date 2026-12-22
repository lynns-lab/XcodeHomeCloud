import DistributionKit
import Foundation
import Network
import XcodeRunnerHostProtocol

struct SigningRun: Sendable {
    let id: Int64
    let attempt: Int
    let sha: String
    let actor: SigningUser
    let triggeringActor: SigningUser
}

@MainActor
final class SigningAudit {
    private let host: HostSettingsModel
    private let operation = UUID()
    private let mac: UUID?
    private let repository: Int
    private let source: String
    private var fields: [String: String]
    private var authorized = false
    private var terminal = false
    var stage = "authorization"
    var reason = "assignmentMissing"
    var revoked = false

    init(_ request: ReleaseSigning, on host: HostSettingsModel, mac: UUID, paired: Bool) {
        self.host = host
        self.mac = paired ? mac : nil
        self.repository = request.repository
        source = request.publicVM ? "vm" : "runner"
        fields = ["runnerID": String(request.runner), "assignmentMacID": mac.uuidString]
    }

    func assignment(_ id: UUID, slot: Int) {
        fields["dispatchID"] = id.uuidString
        fields["slot"] = String(slot)
    }

    func verified(_ run: SigningRun) {
        fields["githubRunID"] = String(run.id)
        fields["attempt"] = String(run.attempt)
        fields["commit"] = run.sha
        fields["actorID"] = String(run.actor.id)
        fields["actorLogin"] = run.actor.login
        fields["triggeringActorID"] = String(run.triggeringActor.id)
        fields["triggeringActorLogin"] = run.triggeringActor.login
    }

    func record(_ step: String, _ outcome: String = "succeeded", reason: String? = nil) {
        guard !terminal else { return }
        var event = host.auditEvent("signing." + step, category: "signing", mac: mac, outcome: outcome)
        event.operationID = operation.uuidString
        event.source = source
        event.actor = mac?.uuidString ?? "local"
        event.actorName = event.macName
        event.repository = String(repository)
        event.details = fields
        event.reason = reason
        event.restricted = true
        host.audit.record(event)
    }

    func allowed(key: UUID) {
        fields["keyID"] = key.uuidString
        record(authorized ? "recheck" : "authorization")
        authorized = true
    }

    func progress(_ change: ReleaseSigningProgress) {
        switch change {
        case .identity(let fingerprint): fields["certificateSHA1"] = fingerprint
        case .signed:
            record("sign")
            stage = "package"
            reason = "packagingFailed"
        case .notarization(let id, let accepted):
            fields["notarizationID"] = id.uuidString
            record("notarize", accepted ? "succeeded" : "failed", reason: accepted ? nil : "notAccepted")
            if !accepted { terminal = true }
            stage = "prepareProduct"
            reason = "verificationOrStaplingFailed"
        }
    }

    func failed(_ error: any Error) {
        if error is CancellationError || Task.isCancelled {
            record(stage, "cancelled", reason: "cancelled")
        } else if revoked {
            record(stage, authorized ? "revoked" : "refused", reason: reason)
        } else if error is NWError || (error as? HostLinkError)?.isConnectionFailure == true ||
                    stage == "receipt" && reason == "receiptSendFailed" {
            record(stage, "unknown", reason: "connectionLost")
        } else if reason == "keyUnavailable" {
            record(stage, "failed", reason: reason)
        } else if stage == "authorization" || stage == "recheck" {
            let denied = error is HostSettingsError || error as? HostLinkError == .rejected
            record(stage, denied ? (authorized ? "revoked" : "refused") : "failed", reason: reason)
        } else {
            record(stage, "failed", reason: reason)
        }
        terminal = true
    }
}
