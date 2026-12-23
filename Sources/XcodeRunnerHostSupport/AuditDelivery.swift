import Foundation
import OSLog
import Synchronization

/// A report contains only the observation. Pairing credentials and the reporting Mac's identity stay off the wire.
package struct AuditObservation: Sendable, Codable, Equatable {
    package enum Source: String, Codable, Sendable {
        case cli, mcp, app, service, system, runner, vm
        case client = "dashboard"
    }
    package let id: UUID
    package let operation: UUID
    package let occurredAt: Date
    package let category: String?
    package let name: String
    package let outcome: String
    package let source: Source
    package let details: [String: String]
    package let reason: String?
    package let repository: String?

    package init(id: UUID = UUID(), operation: UUID = UUID(), occurredAt: Date = .now, name: String,
                 outcome: String, source: Source, details: [String: String] = [:], reason: String? = nil,
                 repository: String? = nil, category: String? = nil) {
        self.id = id
        self.operation = operation
        self.occurredAt = occurredAt
        self.category = category
        self.name = name
        self.outcome = outcome
        self.source = source
        self.details = details
        self.reason = reason
        self.repository = repository
    }
}

package struct AuditDelivery: Sendable, Codable {
    package let reports: [AuditObservation]
    package let pending: Int
    package let unreadableIDs: [UUID]
    package var unreadable: Int { unreadableIDs.count }

    package init(reports: [AuditObservation], pending: Int, unreadableIDs: [UUID] = []) {
        self.reports = reports
        self.pending = pending
        self.unreadableIDs = unreadableIDs
    }
}

extension HostInstallation {
    package var clientAuditQueue: AuditQueue { AuditQueue(hostRoot: hostRoot.appending(path: "DashboardAudit")) }
    package var auditQueue: AuditQueue { AuditQueue(hostRoot: hostRoot) }
}

package struct AuditQueue: Sendable {
    let hostRoot: URL
    private var reportsDirectory: URL { hostRoot.appending(path: "PendingAudit") }
    private var auditDestination: URL { hostRoot.appending(path: "Audit.destination") }

    private struct Binding: Codable {
        let current: String
        let first: String
    }

    private func binding() throws -> Binding? {
        do { return try JSONDecoder().decode(Binding.self, from: Data(contentsOf: auditDestination)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    /// A CLI write before the first launch belongs to the pairing the service restores at that launch.
    package func bindAudit(to pairing: UUID?) throws {
        let key = pairing?.uuidString ?? "local"
        let old = try binding()
        guard old?.current != key else { return }
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(Binding(current: key, first: old?.first ?? key)).write(to: auditDestination, options: .atomic)
    }

    func auditDestinationKey() throws -> String { try binding()?.current ?? "initial" }

    package func enqueueForCurrentInstallation(_ event: AuditObservation) throws {
        let destination: String
        do { destination = try auditDestinationKey() }
        catch {
            reportAuditLoss(at: event.occurredAt, destination: "unknown")
            throw error
        }
        try enqueue(event, destination: destination)
    }

    package func enqueue(_ event: AuditObservation, for pairing: UUID?) throws {
        try enqueue(event, destination: pairing?.uuidString ?? "local")
    }

    // If both writes fail, the running service can still report the loss when storage returns.
    private static let unsaved = Mutex<[URL: [AuditObservation]]>([:])

    func enqueue(_ event: AuditObservation, destination: String) throws {
        do {
            try save(event, in: reportsDirectory.appending(component: destination))
        } catch {
            reportAuditLoss(at: event.occurredAt, destination: destination)
            throw error
        }
    }

    package func reportAuditLoss(at time: Date, destination: String) {
        let marker = AuditObservation(occurredAt: time, name: "audit.missing", outcome: "failed", source: .service)
        let root = hostRoot.appending(component: "Audit.loss-" + destination)
        do { try save(marker, in: root) }
        catch {
            Self.unsaved.withLock { $0[root, default: []].append(marker) }
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Could not persist the audit gap.")
        }
    }

    private func save(_ event: AuditObservation, in root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(event).write(to: root.appending(component: event.id.uuidString + ".json"), options: .atomic)
    }

    private func folders(for pairing: UUID?) throws -> [URL] {
        let key = pairing?.uuidString ?? "local"
        var keys = [key, "unknown"]
        if try binding()?.first == key { keys.append("initial") }
        return keys.flatMap { [hostRoot.appending(component: "Audit.loss-" + $0), reportsDirectory.appending(component: $0)] }
    }

    // A damaged record still has its original UUID in the file name. A directory-level failure
    // has no record ID, so give it one until this process can enumerate the directory again.
    private static let failuresByURL = Mutex<[URL: UUID]>([:])

    private static func incident(at url: URL) -> UUID {
        failuresByURL.withLock { failures in
            let id = failures[url] ?? UUID()
            failures[url] = id
            return id
        }
    }

    package func delivery(for pairing: UUID?) throws -> AuditDelivery {
        var events: [AuditObservation] = []
        var unreadable: [UUID] = []
        var count = 0
        for folder in try folders(for: pairing) {
            let lost = Self.unsaved.withLock { $0[folder] ?? [] }
            count += lost.count
            events.append(contentsOf: lost.prefix(100 - events.count))
            let files: [URL]
            do { files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
            catch CocoaError.fileReadNoSuchFile { files = [] }
            catch {
                unreadable.append(Self.incident(at: folder))
                continue
            }
            Self.failuresByURL.withLock { $0[folder] = nil }
            for file in files where file.pathExtension == "json" {
                count += 1
                guard events.count < 100 else { continue }
                do {
                    let event = try JSONDecoder().decode(AuditObservation.self, from: Data(contentsOf: file))
                    guard event.id.uuidString == file.deletingPathExtension().lastPathComponent else {
                        unreadable.append(UUID(uuidString: file.deletingPathExtension().lastPathComponent) ?? event.id)
                        continue
                    }
                    events.append(event)
                } catch {
                    unreadable.append(UUID(uuidString: file.deletingPathExtension().lastPathComponent) ?? Self.incident(at: file))
                }
            }
        }
        return AuditDelivery(reports: events.sorted { $0.occurredAt < $1.occurredAt }, pending: count, unreadableIDs: unreadable)
    }

    package func acknowledge(_ delivery: AuditDelivery, for pairing: UUID?) throws {
        guard !delivery.reports.isEmpty else { return }
        let ids = Set(delivery.reports.map(\.id))
        for root in try folders(for: pairing) {
            Self.unsaved.withLock { $0[root]?.removeAll { ids.contains($0.id) } }
            for id in ids {
                do { try FileManager.default.removeItem(at: root.appending(component: id.uuidString + ".json")) }
                catch CocoaError.fileNoSuchFile {}
            }
        }
    }
}
