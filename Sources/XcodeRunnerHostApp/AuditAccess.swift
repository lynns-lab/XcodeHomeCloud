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
        guard management.coordinator == nil, management.client(pairing.id) == pairing else { throw HostLinkError.rejected }
        var events = try batch.reports.map { report in
            guard report.name == "audit.missing" ||
                    (["secrets.change", "secrets.refresh"].contains(report.name) &&
                     report.details["store"] == "githubActions" &&
                     Set(report.details.keys).isSubset(of: ["store", "action", "kind", "item", "environment"])) else {
                throw HostLinkError.rejected
            }
            var event = report.event(from: pairing, localName: management.name)
            event.source = "client"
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

    func recordAdminRefusal(_ request: HostLinkRequest, from client: UUID) {
        func configuration(_ field: String, on mac: UUID) -> AuditEvent {
            auditEvent("configuration." + field, category: "configuration", requester: client, mac: mac)
        }
        var event: AuditEvent
        switch request {
        case .settings(.setPaused(let paused)):
            event = pauseEvent(paused, requester: client)
        case .settings(.setWorkloadPaused(let paused, let workload)):
            event = pauseEvent(paused, workload: workload, requester: client)
        case .settings(.changeVM(.setPaused(let paused), let target)):
            event = pauseEvent(paused, vm: target, requester: client)
        case .settings(let change):
            event = auditEvent("configuration." + (change.auditedField ?? "change"), category: "configuration", requester: client)
        case .macs(.setPaused(let paused, let mac)):
            event = pauseEvent(paused, requester: client, mac: mac)
        case .macs(.setWorkloadPaused(let paused, let workload, let mac)):
            event = pauseEvent(paused, workload: workload, requester: client, mac: mac)
        case .macs(.changePublic(.setPaused(let paused), let target, let mac)),
             .macs(.changeHostedVM(.setPaused(let paused), let target, let mac)):
            event = pauseEvent(paused, vm: target, requester: client, mac: mac)
        case .macs(.configureRunner(_, let mac)), .macs(.configureSharedRunner(_, let mac)):
            event = configuration("limits", on: mac)
        case .macs(.saveRunnerLabels(_, let mac)): event = configuration("labels", on: mac)
        case .macs(.saveStorage(_, let mac)): event = configuration("storage", on: mac)
        case .macs(.saveXcode(_, let mac)): event = configuration("xcode", on: mac)
        case .macs(.saveBuildService(_, let mac)): event = configuration("buildService", on: mac)
        case .macs(.restart(let mac)), .macs(.restartStoppingVMs(let mac)): event = configuration("restartRequested", on: mac)
        case .macs(.prepareVM(_, let mac)): event = configuration("prepareVM", on: mac)
        case .macs(.changePublic(let operation, let target, let mac)), .macs(.changeHostedVM(let operation, let target, let mac)):
            event = configuration(HostSettingsRequest.changeVM(operation, target: target).auditedField ?? "checkNativeRunners", on: mac)
        case .macs(.remove(let mac)):
            event = auditEvent("pairing.runnerRemoved", category: "pairing", requester: client, mac: mac)
        case .repositoryEntries(let edit):
            event = auditEvent("secrets.change", category: "secrets", requester: client)
            event.repository = String(edit.repository.id)
            event.details = edit.action.audit(kind: edit.kind, store: "coordinator") ?? [:]
            event.restricted = true
        case .github(let change):
            event = auditEvent(change.updatesRunnerRegistrations ? "github.repositories" : "github.request", category: "github", requester: client)
        case .simulatorRuntimes(_, let mac):
            event = auditEvent("configuration.runtime", category: "configuration", requester: client, mac: mac)
        default:
            event = auditEvent("configuration.runner", category: "configuration", requester: client)
        }
        event.outcome = "refused"
        event.reason = "adminRequired"
        submitAudit(event)
    }

    func recordKeyAccess(_ name: String, _ outcome: String, client: UUID, operation: UUID? = nil) {
        recordChange("keys." + name, outcome, details: ["clientID": client.uuidString],
                     operation: operation, restricted: true)
    }
}

extension CoordinatorSource {
    func reportActionsEdit(_ event: AuditObservation) async throws {
        switch self {
        case .local(let settings):
            var entry = event.event(from: nil, localName: settings.management.name)
            entry.restricted = true
            settings.submitAudit(entry)
        case .remote(let hosts, let host):
            if let queue = hosts.clientAudit {
                try queue.enqueue(event, for: host.id)
                hosts.scheduleActionsAudit(to: host)
            } else {
                let batch = AuditDelivery(reports: [event], pending: 1)
                guard case .completed = try await hosts.clientReply(.deliverAudit(batch), from: host) else {
                    throw HostLinkError.unexpectedReply
                }
            }
        }
    }
}

extension PairedMacs {
    func scheduleActionsAudit(to host: PairedMac) {
        guard let queue = clientAudit, sendingAudit[host.id] == nil else { return }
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
                guard case .completed = try await clientReply(.deliverAudit(batch), from: host) else {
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
        case .list, .workflowBranch, .identities, .developmentMacs, .lookupAccount, .connectedAccount, .checkWorkflows: nil
        case .allowDistribution(let access):
            ("keys.allowDistribution", nil, access.repository.id, ["userID": String(access.account.id)])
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

extension KeyGrant {
    var auditFields: [String: String] {
        var fields = ["grant": id.uuidString, "operation": operation.rawValue, "repositoryID": String(repository.id)]
        if !operation.workflow.isEmpty {
            fields["workflow"] = workflow
            fields["environment"] = environment
            fields["branch"] = branch
        }
        fields["userID"] = user.map { String($0.id) }
        return fields
    }
}

extension ReleaseKey {
    func restoredPermissionDetails(previous: [ReleaseKey]) -> [[String: String]] {
        guard let signing, let api = previous.first(where: { $0.id == id }), api.signing == nil,
              let identity = previous.first(where: { $0.id == signing.identity }) else { return [] }
        return api.releasePermissions(with: identity, team: signing.teamID).map { grant in
            var fields = grant.auditFields
            fields["teamID"] = signing.teamID
            fields["api"] = id.uuidString
            fields["identity"] = identity.id.uuidString
            return fields
        }
    }

    func addedPermissionDetails(since previous: ReleaseKey?) -> [[String: String]] {
        permissions.compactMap { grant in
            guard previous?.permissions.contains(grant) != true else { return nil }
            var details = grant.auditFields
            details["keyID"] = id.uuidString
            details["revision"] = revision.uuidString
            return details
        }
    }

    var auditFields: [String: String] {
        var fields = ["keyID": id.uuidString, "revision": revision.uuidString,
                      "repositories": Set(permissions.map { String($0.repository.id) }).sorted().joined(separator: ","),
                      "users": Set(permissions.compactMap { $0.user.map { String($0.id) } }).sorted().joined(separator: ",")]
        fields["teamID"] = signing?.teamID
        switch kind {
        case .development(let identity):
            fields["type"] = "development"
            fields["fingerprint"] = identity?.certificate.id
            fields["provisioningKey"] = provisioning?.api.id.uuidString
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
