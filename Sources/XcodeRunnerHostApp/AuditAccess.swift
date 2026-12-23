import DistributionKit
import Foundation
import OSLog
import SecretsManagerKit
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

extension RepositoryEnvironmentRequest.Action {
    func audit(kind: RepositoryKeyKind, store: String, environment: String? = nil) -> [String: String]? {
        let name: String
        let action: String
        switch self {
        case .list: return nil
        case .set(let key, _, let replacing):
            name = key
            action = replacing ? "replace" : "create"
        case .remove(let key):
            name = key
            action = "remove"
        }
        var fields = ["store": store, "kind": kind.rawValue, "action": action]
        fields["item"] = try? RepositoryEnvironmentRequest.normalized(name)
        fields["environment"] = environment
        return fields
    }
}

extension HostSettingsModel {
    func receiveActionsAudit(_ batch: AuditDelivery, from pairing: HostPairing) async throws {
        guard management.manager == nil, management.dashboard(pairing.id) == pairing else { throw HostLinkError.rejected }
        var events = try batch.reports.map { report in
            guard report.name == "audit.missing" ||
                    (["secrets.change", "secrets.refresh"].contains(report.name) &&
                     report.details["store"] == "githubActions" &&
                     Set(report.details.keys).isSubset(of: ["store", "action", "kind", "item", "environment"])) else {
                throw HostLinkError.rejected
            }
            var event = report.event(from: pairing, localName: management.name)
            event.source = "dashboard"
            event.category = report.name == "audit.missing" ? "audit" : "secrets"
            event.restricted = true
            return event
        }
        for id in batch.unreadableIDs {
            var loss = auditEvent("audit.missing", category: "audit", requester: pairing.id, mac: pairing.id,
                                  outcome: "unknown")
            loss.eventID = pairing.id.uuidString + "/unreadableActions/" + id.uuidString
            loss.macName = pairing.name
            loss.reason = "unreadableActions"
            loss.restricted = true
            events.append(loss)
        }
        try await audit.receive(events)
    }

    func recordKeyAccess(_ name: String, _ outcome: String, dashboard: UUID, operation: UUID? = nil) {
        recordChange("keys." + name, outcome, details: ["dashboardID": dashboard.uuidString],
                     operation: operation, restricted: true)
    }
}

extension ManagerSource {
    func reportActionsEdit(_ event: AuditObservation) async throws {
        switch self {
        case .local(let settings):
            var entry = event.event(from: nil, localName: settings.management.name)
            entry.restricted = true
            settings.submitAudit(entry)
        case .remote(let hosts, let host):
            if let queue = hosts.dashboardAudit {
                try queue.enqueue(event, for: host.id)
                hosts.scheduleActionsAudit(to: host)
            } else {
                let batch = AuditDelivery(reports: [event], pending: 1)
                guard case .completed = try await hosts.dashboardReply(.deliverAudit(batch), from: host) else {
                    throw HostLinkError.unexpectedReply
                }
            }
        }
    }
}

extension PairedMacs {
    func scheduleActionsAudit(to host: PairedMac) {
        guard let queue = dashboardAudit, sendingAudit[host.id] == nil else { return }
        sendingAudit[host.id] = Task { [weak self] in
            defer { self?.sendingAudit[host.id] = nil }
            await self?.deliverActionsAudit(queue, to: host)
        }
    }

    private func deliverActionsAudit(_ queue: AuditQueue, to host: PairedMac) async {
        do {
            var reportedLosses = Set<UUID>()
            while !Task.isCancelled {
                let batch = try queue.delivery(for: host.id)
                guard !batch.reports.isEmpty || !Set(batch.unreadableIDs).isSubset(of: reportedLosses) else { return }
                guard case .completed = try await dashboardReply(.deliverAudit(batch), from: host) else {
                    throw HostLinkError.unexpectedReply
                }
                try queue.acknowledge(batch, for: host.id)
                reportedLosses.formUnion(batch.unreadableIDs)
            }
        } catch {
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Waiting to deliver GitHub Actions changes.")
        }
    }
}

extension ReleaseKeyRequest {
    func auditFields() -> (event: String, key: UUID?, repository: Int?, fields: [String: String])? {
        switch self {
        case .list, .testFlight, .identities: nil
        case .pin(let key, _, let identity): ("keys.selectIdentity", key, nil, ["identity": identity.uuidString])
        case .test(let key, _, let grant): ("keys.test", key, grant?.repository.id, ["grant": grant?.id.uuidString ?? "local"])
        case .localTest(let key, _, let allow): ("keys.allowLocalTest", key, nil, ["allow": String(allow)])
        case .grant(let key, _, let grant, _):
            ("keys.grant", key, grant.repository.id, ["operation": grant.operation.rawValue, "grant": grant.id.uuidString])
        case .revoke(let key, _, let grant): ("keys.revoke", key, nil, ["grant": grant.uuidString])
        case .add: ("keys.add", nil, nil, [:])
        case .edit(let key, _, _, let replacement): (replacement == nil ? "keys.rename" : "keys.replace", key, nil, [:])
        case .remove(let key, _): ("keys.remove", key, nil, [:])
        case .access(let key, _, let repository, let allow):
            ("keys.repository", key, repository.id, ["allow": String(allow)])
        case .automatic(let key, _, let team): ("keys.automatic", key, nil, ["enabled": String(team != nil)])
        case .addUser(let key, _, _): ("keys.user", key, nil, ["allow": "true"])
        case .removeUser(let key, _, let user): ("keys.user", key, nil, ["allow": "false", "userID": String(user)])
        }
    }
}

extension ReleaseKey {
    var auditFields: [String: String] {
        var fields = ["keyID": id.uuidString, "revision": revision.uuidString,
                      "repositories": Set(permissions.map { String($0.repository.id) }).sorted().joined(separator: ","),
                      "users": Set(permissions.compactMap { $0.user.map { String($0.id) } }).sorted().joined(separator: ",")]
        fields["teamID"] = signing?.teamID
        switch kind {
        case .developerID(let identity):
            fields["type"] = "developerID"
            fields["fingerprint"] = identity.id
        case .shared: fields["type"] = "shared"
        case .distribution(let fingerprint):
            fields["type"] = "distribution"
            fields["fingerprint"] = fingerprint
        case .notarization: fields["type"] = "notarization"
        }
        return fields
    }
}

extension ReleaseCloudAction {
    var auditName: String {
        switch self {
        case .restore: "keys.restore"
        case .startNew: "keys.startNew"
        case .enable: "keys.enableCloud"
        case .refresh: "keys.refresh"
        }
    }
}
