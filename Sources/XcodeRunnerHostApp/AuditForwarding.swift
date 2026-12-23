import Foundation
import OSLog
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

struct AuditReportState {
    let received: Date
    let lastComplete: Date?
    let outstanding: Int
    let unreadable: Int
}

extension AuditObservation {
    init(event: AuditEvent) {
        var details = event.details
        if event.category == "submission" {
            details["target"] = event.mac
            details["targetName"] = event.macName
        }
        if event.source == "client" {
            details["initiator"] = event.actor
            details["initiatorName"] = event.actorName
        }
        self.init(id: UUID(uuidString: event.eventID) ?? UUID(),
                  operation: UUID(uuidString: event.operationID) ?? UUID(), occurredAt: event.occurredAt,
                  name: event.event, outcome: event.outcome, source: event.source == "client" ? .client : Source(rawValue: event.source) ?? .service,
                  details: details, reason: event.reason, repository: event.repository, category: event.category)
    }

    func event(from pairing: HostPairing?, localName: String) -> AuditEvent {
        let identity = pairing?.id.uuidString
        let prefix = identity.map { $0 + "/" } ?? ""
        let category = self.category ?? String(name.prefix { $0 != "." })
        var event = AuditEvent(eventID: prefix + id.uuidString, operationID: (name == "runner.settingsAcknowledged" ? "" : prefix) + operation.uuidString,
                          occurredAt: occurredAt, actor: identity ?? "local", actorName: pairing?.name,
                          source: source == .client ? "client" : source.rawValue, mac: identity ?? "coordinator", macName: pairing?.name ?? localName,
                          repository: repository, category: category, event: name, outcome: outcome, reason: reason,
                          details: details, restricted: ["signing", "keys", "secrets"].contains(String(name.prefix { $0 != "." })))
        if name.hasPrefix("submission."), let client = details["initiator"], let submission = details["submissionID"] {
            event.operationID = prefix + client + "/" + submission
            if pairing == nil {
                event.actor = client
                event.actorName = details["initiatorName"]
                event.mac = details["target"] ?? "coordinator"
                event.macName = details["targetName"]
            }
        }
        return event
    }
}

extension AuditQueue {
    /// The only acknowledgement is sent after commit. A lost reply retries the same event IDs.
    @concurrent func forwardAudit(to coordinator: HostPairing) async {
        while !Task.isCancelled {
            do {
                let batch = try delivery(for: coordinator.id)
                try Task.checkCancellation()
                guard case .completed = try await coordinator.sendToCoordinator(.deliverAudit(batch)) else {
                    throw HostLinkError.unexpectedReply
                }
                try acknowledge(batch, for: coordinator.id)
                if batch.pending > batch.reports.count + batch.unreadable { continue }
            } catch {
                if Task.isCancelled { return }
                Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Waiting to deliver audit events.")
            }
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
        }
    }
}

extension HostSettingsModel {
    func bindAuditDestination() {
        auditDelivery?.cancel()
        do {
            try management.restorePairingsIfNeeded()
            let coordinator = management.coordinator
            auditDelivery?.cancel()
            try installation.auditQueue.bindAudit(to: coordinator?.id)
            auditDeliveryError = false
            auditDelivery = Task { [weak self, installation] in
                if let coordinator {
                    await installation.auditQueue.forwardAudit(to: coordinator)
                } else {
                    while !Task.isCancelled, self != nil {
                        await self?.importLocalChanges()
                        do { try await Task.sleep(for: .seconds(15)) }
                        catch { return }
                    }
                }
            }
        } catch {
            auditDeliveryError = true
            installation.auditQueue.reportAuditLoss(at: .now, destination: "unknown")
            auditDelivery = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
                self?.bindAuditDestination()
            }
        }
    }

    func importLocalChanges() async {
        guard management.coordinator == nil else { return }
        do {
            let batch = try installation.auditQueue.delivery(for: nil)
            try await audit.receive(batch.reports.map { $0.event(from: nil, localName: management.name) })
            try installation.auditQueue.acknowledge(batch, for: nil)
            auditDeliveryError = batch.unreadable > 0 || batch.pending > batch.reports.count
        } catch { auditDeliveryError = true }
    }

    func queueAcknowledgment(_ operation: UUID, outcome: String, to pairing: HostPairing) {
        let report = AuditObservation(operation: operation, name: "runner.settingsAcknowledged", outcome: outcome, source: .runner)
        do { try installation.auditQueue.enqueue(report, for: pairing.id) }
        catch { auditDeliveryError = true }
    }

    func submitAudit(_ event: AuditEvent) {
        do { try management.restorePairingsIfNeeded() }
        catch {
            do { try installation.auditQueue.enqueueForCurrentInstallation(AuditObservation(event: event)) }
            catch { auditDeliveryError = true }
            return
        }
        guard let coordinator = management.coordinator else { audit.record(event); return }
        // A forwarded change already has a coordinator-side operation and result.
        guard AuditOperation.current?.requester != coordinator.id, event.actor != coordinator.id.uuidString else { return }
        do { try installation.auditQueue.enqueue(AuditObservation(event: event), for: coordinator.id) }
        catch {
            auditDeliveryError = true
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Could not queue a local audit event.")
        }
    }

    func receiveAudit(_ batch: AuditDelivery, from pairing: HostPairing) async throws {
        guard management.coordinator == nil, managedMacs.mac(pairing.id)?.pairing == pairing else { throw HostLinkError.rejected }
        guard batch.pending >= batch.reports.count, batch.unreadable >= 0 else { throw HostLinkError.unexpectedReply }
        let events = try batch.reports.map { report in
            guard report.name == "audit.missing" || report.name.hasPrefix("configuration.") || report.name.hasPrefix("runner.") ||
                  report.name.hasPrefix("publicVM.") || report.name.hasPrefix("pairing.") ||
                  report.name.hasPrefix("github.") || report.name.hasPrefix("operation.") ||
                  report.name.hasPrefix("secrets.") || report.name.hasPrefix("keys.") || report.name.hasPrefix("submission.") else {
                throw HostLinkError.rejected
            }
            return report.event(from: pairing, localName: management.name)
        }
        try await audit.receive(events)
        let remaining = batch.pending - events.count
        let now = Date()
        let lastComplete = remaining == 0 && batch.unreadable == 0 ? now : auditReports[pairing.id]?.lastComplete
        auditReports[pairing.id] = AuditReportState(received: now, lastComplete: lastComplete,
                                                   outstanding: remaining, unreadable: batch.unreadable)
    }

    func finishReports(for mac: PairedMac) {
        // Even an online runner can save a change between its last delivery and unpairing.
        let status = auditReports.removeValue(forKey: mac.id)
        var loss = auditEvent("audit.runnerRemovedWithGap", category: "audit", mac: mac.id, outcome: "unknown")
        loss.operationID = UUID().uuidString
        loss.macName = mac.name
        loss.details["lastCompleteAt"] = status?.lastComplete.map { String($0.timeIntervalSince1970) }
        audit.record(loss)
    }

    func includeReportCoverage(in page: inout AuditPage, for query: AuditQuery) {
        var gaps = Set(page.coverage.gaps)
        if auditDeliveryError { gaps.insert("localReportsUnavailable") }
        if managedMacs.pairingsUnavailable { gaps.insert("runnerInventoryUnavailable") }
        for mac in managedMacs.macs {
            if let target = query.mac, target != mac.name, UUID(uuidString: target) != mac.id { continue }
            let id = mac.id.uuidString
            guard let status = auditReports[mac.id], Date.now.timeIntervalSince(status.received) < 45 else {
                gaps.insert("runnerUnavailable/" + id)
                continue
            }
            if status.outstanding > 0 { gaps.insert("runnerPending/" + id) }
            if status.unreadable > 0 { gaps.insert("runnerUnreadable/" + id) }
        }
        page.coverage.gaps = gaps.sorted()
        page.coverage.complete = gaps.isEmpty
        if !gaps.isEmpty, page.warnings.isEmpty { page.warnings.append("Some Macs have outstanding audit reports.") }
    }
}
