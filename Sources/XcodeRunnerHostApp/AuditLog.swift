import Foundation
import OSLog
import SQLiteData
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// Only fields approved for sharing belong here. In particular, an error is a reason code, never its description.
@Table("auditEvents")
struct AuditEvent: Codable, Sendable {
    var id: Int64?
    var eventID = UUID().uuidString
    var operationID = UUID().uuidString
    var occurredAt = Date.now
    var recordedAt = Date.now
    var actor: String
    var actorName: String?
    var source: String
    var mac: String
    var macName: String?
    var repository: String?
    var category: String
    var event: String
    var outcome: String
    var reason: String?
    @Column(as: [String: String].JSONRepresentation.self)
    var details: [String: String] = [:]
    var restricted = false
    var retentionDays: Int?
}

extension AuditEvent {
    var identifiesWorkflowJob: Bool {
        switch event {
        case "dispatch.jobStarted", "dispatch.jobCompleted", "dispatch.actionsJob": true
        case "signing.authorization", "signing.recheck": outcome == "succeeded" && details["dispatchID"] != nil
        default: false
        }
    }
}

private struct AuditCursor: Codable {
    let eventID: String
    let since: Date?
    let until: Date?
    // Every descending page carries the same snapshot boundary for a later forward read.
    var resumeID: String?

    func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self).base64EncodedString()
    }

    init(eventID: String, since: Date?, until: Date?, resumeID: String? = nil) {
        self.eventID = eventID
        self.since = since
        self.until = until
        self.resumeID = resumeID
    }

    init(_ value: String) throws {
        guard let bytes = Data(base64Encoded: value),
              let decoded = try? JSONDecoder().decode(Self.self, from: bytes) else {
            throw HostSettingsError("Invalid audit cursor. Use a cursor returned by the coordinator.")
        }
        self = decoded
    }
}

struct AuditQuery: Codable, Sendable, Equatable {
    var since: Date?
    var until: Date?
    var mac: String?
    var actor: String?
    var repository: String?
    var category: String?
    var event: String?
    var outcome: String?
    var operationID: String?
    var submissionID: String?
    var clientID: String?
    var dispatchID: String?
    var githubRunID: String?
    var githubAttempt: Int?
    var groupBy: AuditGrouping?
    var streamID: UUID?
    var limit = 100
    var cursor: String?
}

enum AuditRequest: Codable, Sendable {
    case list(AuditQuery)
    case retention(days: Int?)
}

struct AuditPage: Codable, Sendable {
    struct Coverage: Codable, Sendable {
        var scope = "coordinatorAndRunners"
        var earliestAvailableAt: Date
        var complete: Bool
        var gaps: [String]
    }

    var schemaVersion = 1
    var summary: AuditSummary?
    var events: [AuditEvent]
    var nextCursor: String?
    var resumeCursor: String?
    var streamFinished: Bool?

    func cursor(after event: AuditEvent) throws -> String {
        guard let resumeCursor else { throw HostSettingsError("Missing audit resume cursor.") }
        let bounds = try AuditCursor(resumeCursor)
        return try AuditCursor(eventID: event.eventID, since: bounds.since, until: bounds.until,
                               resumeID: event.eventID).encoded()
    }

    var coverage: Coverage
    var warnings: [String]
    var retentionDays: Int?
}

@Table("auditState")
private struct AuditState {
    var id: Int
    var since: Date
    var retentionDays: Int?
    var expired = false
    var runnerSince: Date?
    var expiredBefore: Date?
    var firstFailure: Date?
    var lastFailure: Date?

    func cutoff(at now: Date) -> Date? {
        retentionDays.map { now.addingTimeInterval(-Double($0) * 86400) }
    }

    mutating func expire(in db: Database, at now: Date) throws {
        guard let cutoff = cutoff(at: now) else { return }
        try AuditEvent.where { $0.occurredAt.lt(cutoff) }.delete().execute(db)
        if db.changesCount > 0 { expired = true }
        since = Swift.max(since, cutoff)
        expiredBefore = Swift.max(expiredBefore ?? cutoff, cutoff)
        if let firstFailure, firstFailure < cutoff { expired = true }
        if let lastFailure, lastFailure < cutoff {
            firstFailure = nil
            self.lastFailure = nil
        }
    }

    mutating func includeFailure(_ date: Date) {
        firstFailure = Swift.min(firstFailure ?? date, date)
        lastFailure = Swift.max(lastFailure ?? date, date)
    }

    func page(_ events: [AuditEvent], cursor: String? = nil, start: Date? = nil, end: Date? = nil, now: Date) -> AuditPage {
        let earliest = Swift.max(since, cutoff(at: now) ?? since)
        var gaps: [String] = []
        if start.map({ $0 < earliest }) ?? (expired || end != nil || cutoff(at: now).map { $0 > since } == true) { gaps.append("beforeAvailableHistory") }
        if let runnerSince, runnerSince > earliest, (start ?? earliest) < runnerSince {
            gaps.append("beforeRunnerCollection")
        }
        if let firstFailure, let lastFailure, lastFailure >= (start ?? .distantPast),
           firstFailure < (end ?? .distantFuture), lastFailure >= (cutoff(at: now) ?? .distantPast) {
            gaps.append("writeFailed")
        }
        return AuditPage(events: events, nextCursor: cursor,
                         coverage: .init(earliestAvailableAt: earliest, complete: gaps.isEmpty, gaps: gaps),
                         warnings: gaps.isEmpty ? [] : ["Some audit events may be unavailable."],
                         retentionDays: retentionDays)
    }
}

/// The coordinator owns one database. Sequence numbers stay local so a cursor cannot disclose hidden events.
private actor AuditStore {
    let root: URL
    private var database: DatabaseQueue?
    private var missedWrite: ClosedRange<Date>?

    // A failed database write cannot reliably store its own coverage gap.
    private var marker: URL { root.appending(path: "Audit.pending-gap") }

    nonisolated let now: @Sendable () -> Date

    init(root: URL, now: @escaping @Sendable () -> Date) {
        self.root = root
        self.now = now
    }

    func close() throws {
        try database?.close()
        database = nil
    }

    func open(since start: Date = .now) throws -> DatabaseQueue {
        if let database { return database }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let gap = try JSONDecoder().decode(ClosedRange<Date>.self, from: Data(contentsOf: marker))
            includeMissing(gap.lowerBound)
            includeMissing(gap.upperBound)
        } catch CocoaError.fileReadNoSuchFile {}
        let beginning = min(start, missedWrite?.lowerBound ?? start)
        let queue = try DatabaseQueue(path: root.appending(path: "Audit.sqlite").path(percentEncoded: false))
        var migrator = DatabaseMigrator()
        migrator.registerMigration("Create audit log") { db in
            try #sql("""
                CREATE TABLE auditEvents (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    eventID TEXT NOT NULL UNIQUE, operationID TEXT NOT NULL,
                    occurredAt TEXT NOT NULL, recordedAt TEXT NOT NULL,
                    actor TEXT NOT NULL, actorName TEXT, source TEXT NOT NULL,
                    mac TEXT NOT NULL, macName TEXT, repository TEXT,
                    category TEXT NOT NULL, event TEXT NOT NULL, outcome TEXT NOT NULL,
                    reason TEXT, restricted INTEGER NOT NULL, retentionDays INTEGER
                ) STRICT
                """).execute(db)
            try #sql("CREATE INDEX auditTime ON auditEvents(occurredAt)").execute(db)
            try #sql("CREATE INDEX auditOperation ON auditEvents(operationID)").execute(db)
            try #sql("""
                CREATE TABLE auditState (
                    id INTEGER PRIMARY KEY, since TEXT NOT NULL, retentionDays INTEGER, expired INTEGER NOT NULL, firstFailure TEXT, lastFailure TEXT
                ) STRICT
                """).execute(db)
            try #sql("INSERT INTO auditState (id, since, expired) VALUES (1, \(bind: beginning), 0)").execute(db)
        }
        migrator.registerMigration("Add operation details") { db in
            try #sql("ALTER TABLE auditEvents ADD COLUMN details TEXT NOT NULL DEFAULT '{}'").execute(db)
        }
        let upgrade = now()
        migrator.registerMigration("Track runner coverage") { db in
            try #sql("ALTER TABLE auditState ADD COLUMN runnerSince TEXT").execute(db)
            try #sql("ALTER TABLE auditState ADD COLUMN expiredBefore TEXT").execute(db)
            if try AuditEvent.all.fetchCount(db) > 0 {
                try #sql("UPDATE auditState SET runnerSince = \(bind: upgrade)").execute(db)
            }
        }
        migrator.registerMigration("Index audit submissions") { db in
            try #sql("CREATE INDEX auditSubmission ON auditEvents(json_extract(details, '$.submissionID'))").execute(db)
        }
        migrator.registerMigration("Index dispatch observations") { db in
            try #sql("CREATE INDEX auditRunner ON auditEvents(repository, json_extract(details, '$.runnerID'))").execute(db)
            try #sql("CREATE INDEX auditDispatch ON auditEvents(json_extract(details, '$.dispatchID'))").execute(db)
            try #sql("CREATE INDEX auditPreviousDispatch ON auditEvents(json_extract(details, '$.previousDispatchID'))").execute(db)
            try #sql("CREATE INDEX auditFailedDelivery ON auditEvents(json_extract(details, '$.failedDeliveryID'))").execute(db)
            try #sql("CREATE INDEX auditJobIdentity ON auditEvents(repository, json_extract(details, '$.scaleSetJobID'))").execute(db)
            try #sql("CREATE INDEX auditRequestIdentity ON auditEvents(repository, json_extract(details, '$.runnerRequestID'))").execute(db)
            try #sql("CREATE INDEX auditGitHubRun ON auditEvents(json_extract(details, '$.githubRunID'))").execute(db)
        }
        migrator.registerMigration("Index audit event kinds") { db in
            try #sql("CREATE INDEX auditKind ON auditEvents(event)").execute(db)
            try #sql("""
                CREATE INDEX auditStreamKind ON auditEvents(
                    CASE WHEN event = 'dispatch.attributed'
                    THEN json_extract(details, '$.originalEvent') ELSE event END
                )
                """).execute(db)
        }
        migrator.registerMigration("Use coordinator identifiers in the audit log") { db in
            try #sql("UPDATE auditEvents SET mac = 'coordinator' WHERE mac = 'manager'").execute(db)
            try #sql("UPDATE auditEvents SET actor = 'coordinator' WHERE actor = 'manager'").execute(db)
            try #sql("UPDATE auditEvents SET source = 'client' WHERE source = 'dashboard'").execute(db)
        }
        try migrator.migrate(queue)
        database = queue
        return queue
    }

    static func state(_ db: Database) throws -> AuditState {
        guard let state = try AuditState.all.fetchOne(db) else { throw HostSettingsError("Audit settings are missing.") }
        return state
    }

    func identify(_ jobs: [ActionJob], repository: Int, run: Int64, attempt: Int?) {
        let pickedUp = jobs.filter { ($0.runnerId ?? 0) > 0 }
        guard !pickedUp.isEmpty else { return }
        let time = now()
        do {
            try open().write { db in
                let repo = String(repository)
                let cutoff = try Self.state(db).cutoff(at: time) ?? .distantPast
                for job in pickedUp {
                    guard let runner = job.runnerId else { continue }
                    let key = String(runner)
                    let number = attempt.map(String.init)
                    let id = "actions/\(repo)/\(run)/\(number ?? "unknown")/\(job.id)/\(job.conclusion ?? job.status)"
                    let matches = AuditEvent.where {
                        $0.repository.eq(repo) && $0.occurredAt.gte(cutoff) && $0.category.eq("dispatch") &&
                        #sql("json_extract(\($0.details), '$.runnerID')", as: String?.self).eq(key)
                    }
                    let candidates = try matches.order { $0.id.desc() }.fetchAll(db).filter { candidate in
                        if let known = candidate.details["actionsJobID"], known != String(job.id) { return false }
                        if let known = candidate.details["githubRunID"], known != String(run) { return false }
                        if let known = candidate.details["attempt"], let number, known != number { return false }
                        return true
                    }
                    guard var entry = candidates.first(where: { $0.event == "dispatch.jobStarted" }) ?? candidates.first,
                          try AuditEvent.where({ $0.eventID.eq(id) }).fetchOne(db) == nil else { continue }
                    entry.id = nil
                    entry.eventID = id
                    entry.event = "dispatch.actionsJob"
                    entry.reason = nil
                    entry.occurredAt = time
                    entry.recordedAt = time
                    entry.details["githubRunID"] = String(run)
                    if let number { entry.details["attempt"] = number }
                    entry.details["actionsJobID"] = String(job.id)
                    entry.details["match"] = "actionsRunner"
                    entry.details["conclusion"] = job.conclusion
                    if let start = job.startedAt, let end = job.completedAt, end >= start {
                        entry.details["executionMS"] = String(Int(end.timeIntervalSince(start) * 1000))
                    }
                    entry.outcome = job.conclusion ?? job.status
                    try Self.insertReport(entry, in: db, cutoff: cutoff)
                }
            }
        } catch { markMissing(time) }
    }

    private static let pickupEvents = ["dispatch.jobStarted", "dispatch.jobCompleted"]

    private static func related(to entry: AuditEvent, in db: Database, cutoff: Date) throws -> [AuditEvent] {
        guard let repository = entry.repository else { return [] }
        var candidates = [AuditEvent]()
        if let runner = entry.details["runnerID"] {
            candidates += try AuditEvent.where {
                $0.repository.eq(repository) && $0.occurredAt.gte(cutoff) &&
                $0.category.eq("dispatch") &&
                #sql("json_extract(\($0.details), '$.runnerID')", as: String?.self).eq(runner)
            }.fetchAll(db)
        }
        if let set = entry.details["scaleSetID"] {
            let reports = AuditEvent.where {
                $0.repository.eq(repository) && $0.occurredAt.gte(cutoff) &&
                $0.event.in(pickupEvents + ["dispatch.actionsJob"]) &&
                #sql("json_extract(\($0.details), '$.scaleSetID')", as: String?.self).eq(set)
            }
            if let uuid = entry.details["scaleSetJobID"] {
                candidates += try reports.where {
                    #sql("json_extract(\($0.details), '$.scaleSetJobID')", as: String?.self).eq(uuid)
                }.fetchAll(db)
            }
            if let request = entry.details["runnerRequestID"], request != "0" {
                candidates += try reports.where {
                    #sql("json_extract(\($0.details), '$.runnerRequestID')", as: String?.self).eq(request)
                }.fetchAll(db)
            }
        }
        var seen = Set([entry.eventID])
        return candidates.filter { seen.insert($0.eventID).inserted }
    }

    private static let identityKeys = ["runnerID", "scaleSetJobID", "runnerRequestID", "githubRunID", "attempt"]

    private static func resolve(_ entry: inout AuditEvent, in db: Database, cutoff: Date) throws {
        let keys = identityKeys
        let candidates = try related(to: entry, in: db, cutoff: cutoff)
        var matches = [AuditEvent]()
        var checked = Set([entry.operationID])
        for var candidate in candidates where checked.insert(candidate.operationID).inserted {
            let linked = try AuditEvent.where {
                $0.operationID.eq(candidate.operationID) && $0.occurredAt.gte(cutoff) &&
                $0.event.in(pickupEvents + ["dispatch.actionsJob"])
            }.fetchAll(db)
            for item in linked {
                for key in keys where candidate.details[key] == nil { candidate.details[key] = item.details[key] }
            }
            guard !keys.contains(where: { key in
                guard let existing = candidate.details[key], let incoming = entry.details[key] else { return false }
                return existing != incoming
            }) else { continue }
            if let id = candidate.details["dispatchID"] {
                // Restricted evidence can rule out a match. Never copy signing fields
                // into an operational event visible to clients.
                let authorizations = try AuditEvent.where {
                    $0.category.eq("signing") && $0.occurredAt.gte(cutoff) &&
                    #sql("json_extract(\($0.details), '$.dispatchID')", as: String?.self).eq(id)
                }.fetchAll(db)
                if authorizations.contains(where: { report in
                    report.identifiesWorkflowJob && keys.contains { key in
                        guard let existing = report.details[key], let incoming = entry.details[key] else { return false }
                        return existing != incoming
                    }
                }) { continue }
            }
            matches.append(candidate)
        }
        // A request ID can recur across workflow attempts. Prefer an explicit runner
        // or job match and leave an ambiguous observation unattached.
        // A report carrying both a request and a job UUID can connect an
        // unresolved group to one dispatch. All known identifiers must agree.
        if matches.count > 1, matches.count(where: { $0.details["dispatchID"] != nil }) == 1,
           keys.allSatisfy({ key in Set(matches.compactMap { $0.details[key] }).count <= 1 }) {
            matches.removeAll { $0.details["dispatchID"] == nil }
        }
        for key in keys {
            if let value = entry.details[key], matches.contains(where: { $0.details[key] == value }) {
                matches.removeAll { $0.details[key] != value }
            }
        }
        guard matches.count == 1, let match = matches.first else { return }
        attach(&entry, to: match)
        for key in keys where entry.details[key] == nil { entry.details[key] = match.details[key] }
    }

    private static func attach(_ entry: inout AuditEvent, to match: AuditEvent) {
        entry.mac = match.mac
        entry.macName = match.macName
        entry.operationID = match.operationID
        for key in ["dispatchID", "previousDispatchID", "failedDeliveryID", "attemptID", "macID", "slot", "demandID", "demandRunID", "demandJobID"] {
            entry.details[key] = match.details[key]
        }
        entry.details["match"] = match.details["dispatchID"] == nil ? "unresolved" : "runner"
    }

    private static func insertReport(_ entry: AuditEvent, in db: Database, cutoff: Date) throws {
        try AuditEvent.insert { entry }.execute(db)
        // Completion can precede the first report that names the runner.
        let related = try Self.related(to: entry, in: db, cutoff: cutoff)
        var checked = Set<String>()
        for var orphan in related where orphan.details["dispatchID"] == nil {
            let id = orphan.operationID
            guard id != entry.operationID, checked.insert(id).inserted else { continue }
            let group = try AuditEvent.where {
                $0.operationID.eq(id) && $0.category.eq("dispatch") && $0.occurredAt.gte(cutoff)
            }.fetchAll(db)
            for report in group {
                for key in Self.identityKeys where orphan.details[key] == nil {
                    orphan.details[key] = report.details[key]
                }
            }
            try Self.resolve(&orphan, in: db, cutoff: cutoff)
            guard orphan.operationID == entry.operationID || orphan.details["dispatchID"] != nil else { continue }
            for var report in group {
                let previousDispatch = report.details["dispatchID"]
                Self.attach(&report, to: orphan)
                try AuditEvent.update(report).execute(db)
                guard previousDispatch == nil, report.details["dispatchID"] != nil else { continue }
                // A Mac-filtered reader may already have passed the original row.
                // Give the attribution its own recording position and stable ID.
                var change = AuditEvent(operationID: report.operationID, occurredAt: report.occurredAt,
                                        recordedAt: entry.recordedAt, actor: report.actor, source: report.source,
                                        mac: report.mac, macName: report.macName, repository: report.repository,
                                        category: "dispatch", event: "dispatch.attributed", outcome: report.outcome,
                                        details: ["originalEvent": report.event, "originalEventID": report.eventID],
                                        restricted: report.restricted)
                change.details["dispatchID"] = report.details["dispatchID"]
                try AuditEvent.insert { change }.execute(db)
            }
        }
    }

    func append(_ event: AuditEvent) throws {
        var entry = event
        entry.recordedAt = now()
        do {
            try open(since: min(entry.occurredAt, entry.recordedAt)).write { db in
                var settings = try Self.state(db)
                includeFailures(in: &settings)
                if entry.category == "dispatch", Self.pickupEvents.contains(entry.event) {
                    let cutoff = settings.cutoff(at: entry.recordedAt) ?? .distantPast
                    if entry.details["dispatchID"] == nil {
                        try Self.resolve(&entry, in: db, cutoff: cutoff)
                    }
                    try Self.insertReport(entry, in: db, cutoff: cutoff)
                } else {
                    try AuditEvent.insert { entry }.execute(db)
                }
                try settings.expire(in: db, at: entry.recordedAt)
                if missedWrite != nil || settings.retentionDays != nil {
                    try AuditState.update(settings).execute(db)
                }
            }
            clearGap()
        } catch {
            markMissing(event.occurredAt)
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Could not save an audit event.")
            throw HostSettingsError("The coordinator could not save the audit event. Check disk space and permissions.")
        }
    }

    func markMissing(_ date: Date) {
        includeMissing(date)
        do { try JSONEncoder().encode(missedWrite).write(to: marker, options: .atomic) }
        catch {
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Could not save the audit gap marker.")
        }
    }

    private func clearGap() {
        guard missedWrite != nil else { return }
        do { try FileManager.default.removeItem(at: marker) }
        catch CocoaError.fileNoSuchFile {}
        catch {
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Could not remove the audit gap marker.")
            return
        }
        missedWrite = nil
    }

    private func includeMissing(_ date: Date) {
        let first = min(missedWrite?.lowerBound ?? date, date)
        let last = max(missedWrite?.upperBound ?? date, date)
        missedWrite = first...last
    }

    func receive(_ reports: [AuditEvent]) throws {
        guard !reports.isEmpty else { return }
        let time = now()
        try open(since: reports.map(\.occurredAt).min() ?? time).write { db in
            var state = try Self.state(db)
            try state.expire(in: db, at: time)
            for var event in reports {
                if let cutoff = state.expiredBefore, event.occurredAt < cutoff {
                    state.expired = true
                    continue
                }
                let id = event.eventID
                guard try AuditEvent.where({ $0.eventID.eq(id) }).fetchOne(db) == nil else { continue }
                event.recordedAt = time
                try AuditEvent.insert { event }.execute(db)
            }
            try AuditState.update(state).execute(db)
        }
    }

    private func includeFailures(in settings: inout AuditState) {
        guard let missedWrite else { return }
        settings.includeFailure(missedWrite.lowerBound)
        settings.includeFailure(missedWrite.upperBound)
    }

    func maintain() {
        persistGap()
        do {
            let queue = try open()
            guard try queue.read({ try Self.state($0).retentionDays != nil }) else { return }
            try queue.write { db in
                var settings = try Self.state(db)
                try settings.expire(in: db, at: now())
                try AuditState.update(settings).execute(db)
            }
        } catch {
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Audit cleanup failed. Will retry.")
        }
    }

    func persistGap() {
        guard missedWrite != nil else { return }
        do {
            try open().write { db in
                var settings = try Self.state(db)
                includeFailures(in: &settings)
                try AuditState.update(settings).execute(db)
            }
            clearGap()
        } catch {
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Could not persist the audit gap.")
        }
    }

    func list(_ query: AuditQuery, administrator: Bool, distributions: Set<String>?, excluding receipt: String?) throws -> AuditPage {
        guard query.limit > 0 else { throw HostSettingsError("Use a positive audit page size.") }
        // Bound memory per HostLink reply. The cursor continues the same search without dropping rows.
        let limit = min(query.limit, 1000)
        let now = now()
        let following = query.streamID != nil
        let bounds = try query.cursor.map(AuditCursor.init) ?? AuditCursor(eventID: "", since: query.since, until: query.until)
        if following, query.cursor != nil, bounds.resumeID == nil {
            throw HostSettingsError("Use a resume cursor from a current audit list or tail command.")
        }
        if following, query.groupBy != nil { throw HostSettingsError("Cannot follow an audit summary.") }
        return try open().read { db in
            var settings = try Self.state(db)
            includeFailures(in: &settings)
            var rows = AuditEvent.all
            if !administrator { rows = rows.where { !$0.restricted } }
            if let distributions {
                let visible = distributions.map(Optional.some)
                rows = rows.where { !$0.category.eq("distribution") || $0.repository.in(visible) }
            }
            if let cutoff = settings.cutoff(at: now) {
                rows = rows.where { $0.occurredAt.gte(cutoff) }
            }
            // Capture the boundary in the same read transaction as the page. Never
            // put a private event ID or an internal sequence number in the token.
            let head = try bounds.resumeID ?? rows.order { $0.id.desc() }.fetchOne(db)?.eventID ?? ""
            let visibleRows = rows
            var traceGaps: [String] = []
            if query.githubRunID != nil || query.dispatchID != nil {
                var ids = Set([query.dispatchID].compactMap { $0 })
                var unresolved = Set<String>()
                if let run = query.githubRunID {
                    let matches = try rows.where {
                        #sql("json_extract(\($0.details), '$.githubRunID')", as: String?.self).eq(run)
                    }.fetchAll(db)
                    let evidence = matches.filter(\.identifiesWorkflowJob)
                    let operations = Array(Set(evidence.map { $0.details["dispatchID"] ?? $0.operationID }))
                    let reports = try rows.where {
                        $0.operationID.in(operations) && $0.event.in(Self.pickupEvents + ["dispatch.actionsJob"])
                    }.fetchAll(db)
                    let verified = evidence.filter { $0.category == "signing" }
                    for (id, group) in Dictionary(grouping: reports + verified, by: { $0.details["dispatchID"] ?? $0.operationID }) {
                        let confirmed = group.filter { $0.event == "dispatch.actionsJob" || $0.category == "signing" }
                        let known = Set(confirmed.compactMap { $0.details["attempt"] })
                        let attempts = known.isEmpty ? Set(group.compactMap { $0.details["attempt"] }) : known
                        if let number = query.githubAttempt, !attempts.contains(String(number)) {
                            if attempts.isEmpty { traceGaps.append("unresolvedAttempt/" + id) }
                            continue
                        }
                        if group.contains(where: { $0.details["dispatchID"] != nil }) { ids.insert(id) }
                        else { unresolved.insert(id); traceGaps.append("unresolvedDispatch/" + id) }
                    }
                }
                let confirmed = ids
                var demandByDispatch = [String: String]()
                var pickedUp = Set<String>()
                var remaining = ids
                while !remaining.isEmpty {
                    let batch = remaining.map(Optional.some)
                    remaining.removeAll()
                    let matches = try rows.where {
                        $0.event.neq("dispatch.candidate") && (
                        #sql("json_extract(\($0.details), '$.dispatchID')", as: String?.self).in(batch) ||
                        #sql("json_extract(\($0.details), '$.failedDeliveryID')", as: String?.self).in(batch) ||
                        #sql("json_extract(\($0.details), '$.previousDispatchID')", as: String?.self).in(batch))
                    }.fetchAll(db)
                    for match in matches {
                        if match.identifiesWorkflowJob, let id = match.details["dispatchID"] { pickedUp.insert(id) }
                        guard match.category == "dispatch" else { continue }
                        if let demand = match.details["demandID"], let id = match.details["dispatchID"] {
                            demandByDispatch[id] = demand
                        }
                        let linked = ["previousDispatchID", "failedDeliveryID", "dispatchID"]
                        for id in linked.compactMap({ match.details[$0] }) {
                            if ids.insert(id).inserted { remaining.insert(id) }
                        }
                    }
                }
                if query.githubRunID != nil {
                    // Keep retries which never picked up a job. Only confirmed pickups
                    // contribute job outcomes to a workflow or attempt trace.
                    ids.subtract(pickedUp.subtracting(confirmed))
                }
                let demands = Set(ids.compactMap { demandByDispatch[$0] })
                let dispatches = ids.map(Optional.some)
                let other = Array(demands.union(unresolved))
                rows = rows.where {
                    #sql("json_extract(\($0.details), '$.dispatchID')", as: String?.self).in(dispatches) || $0.operationID.in(other)
                }
            }
            let liveOnly = following && query.cursor == nil && bounds.since == nil
            if query.cursor != nil || liveOnly {
                let anchor = following ? head : bounds.eventID
                if !anchor.isEmpty || !following {
                    guard let boundary = try rows.where({ $0.eventID.eq(anchor) }).fetchOne(db)?.id else {
                        throw HostSettingsError("This audit cursor is no longer available. Start a new search.")
                    }
                    if following { rows = rows.where { $0.id.gt(Optional(boundary)) } }
                    else { rows = rows.where { $0.id.lt(Optional(boundary)) } }
                }
            }
            if let receipt { rows = rows.where { $0.eventID.neq(receipt) } }
            if following && !(bounds.resumeID ?? "").isEmpty {
                // A bounded time range can make SQLite scan the time index and sort
                // the entire range per poll. Unary + keeps the rowid seek available
                // and excludes the time index for these forward reads.
                if let since = bounds.since {
                    rows = rows.where { #sql("+\($0.occurredAt)", as: Date.self).gte(since) }
                }
                if let until = bounds.until {
                    rows = rows.where { #sql("+\($0.occurredAt)", as: Date.self).lt(until) }
                }
            } else {
                if let since = bounds.since { rows = rows.where { $0.occurredAt.gte(since) } }
                if let until = bounds.until { rows = rows.where { $0.occurredAt.lt(until) } }
            }
            if let mac = query.mac {
                let id = UUID(uuidString: mac)?.uuidString ?? mac
                rows = rows.where { $0.mac.eq(id) || $0.macName.eq(mac) }
            }
            if let actor = query.actor {
                let id = UUID(uuidString: actor)?.uuidString ?? actor
                rows = rows.where { $0.actor.eq(id) || $0.actorName.eq(actor) }
            }
            if let repository = query.repository { rows = rows.where { $0.repository.eq(repository) } }
            if let category = query.category { rows = rows.where { $0.category.eq(category) } }
            if let event = query.event {
                if following && query.mac != nil && Self.pickupEvents.contains(event) {
                    rows = rows.where {
                        #sql("""
                            CASE WHEN \($0.event) = 'dispatch.attributed'
                            THEN json_extract(\($0.details), '$.originalEvent') ELSE \($0.event) END
                            """, as: String.self).eq(event)
                    }
                } else { rows = rows.where { $0.event.eq(event) } }
            }
            if let operation = query.operationID { rows = rows.where { $0.operationID.eq(operation) } }
            if let client = query.clientID {
                rows = rows.where { #sql("coalesce(json_extract(\($0.details), '$.initiator'), \($0.actor))", as: String.self).eq(client) }
            }
            if let id = query.submissionID {
                rows = rows.where { #sql("json_extract(\($0.details), '$.submissionID')", as: String?.self).eq(id) }
            }
            if let outcome = query.outcome { rows = rows.where { $0.outcome.eq(outcome) } }

            var ordered = rows.order { following ? $0.id.asc() : $0.id.desc() }
            var summary: AuditSummary?
            var events: [AuditEvent] = []
            if let groupBy = query.groupBy {
                let filtered = ordered
                var aggregation = AuditAggregation(groupBy: groupBy)
                while true {
                    let batch = try ordered.limit(500).fetchAll(db)
                    for event in batch { aggregation.add(event) }
                    guard batch.count == 500, let last = batch.last?.id else { break }
                    ordered = filtered.where { $0.id.lt(Optional(last)) }
                }
                summary = aggregation.finish()
            } else {
                events = try ordered.limit(limit + 1).fetchAll(db)
            }
            var next: String?
            if events.count > limit {
                events.removeLast()
                if let last = events.last {
                    next = try AuditCursor(eventID: last.eventID, since: bounds.since, until: bounds.until,
                                           resumeID: following ? last.eventID : head).encoded()
                }
            }
            for index in events.indices { events[index].id = nil }
            var page = settings.page(events, cursor: next, start: bounds.since, end: bounds.until, now: now)
            if summary == nil {
                let anchor = try following ? events.last?.eventID ?? visibleRows.order { $0.id.desc() }.fetchOne(db)?.eventID ?? "" : head
                page.resumeCursor = try AuditCursor(eventID: anchor, since: bounds.since, until: bounds.until,
                                                    resumeID: anchor).encoded()
                if following { page.streamFinished = next == nil && bounds.until.map { $0 <= now } == true }
            }
            page.summary = summary
            page.coverage.gaps += traceGaps
            var losses = AuditEvent.where { $0.event.eq("audit.runnerRemovedWithGap") || $0.event.eq("audit.missing") }
            if !administrator { losses = losses.where { !$0.restricted } }
            if let start = bounds.since { losses = losses.where { $0.occurredAt.gte(start) } }
            if let cutoff = settings.cutoff(at: now) { losses = losses.where { $0.occurredAt.gte(cutoff) } }
            for loss in try losses.fetchAll(db) {
                if let mac = query.mac, mac != loss.macName, (UUID(uuidString: mac)?.uuidString ?? mac) != loss.mac { continue }
                if loss.event == "audit.missing" {
                    if let end = bounds.until, loss.occurredAt >= end { continue }
                    page.coverage.gaps.append("writeFailed/" + loss.mac)
                    page.coverage.complete = false
                    continue
                }
                if let end = bounds.until, let from = loss.details["lastCompleteAt"].flatMap(Double.init),
                   end.timeIntervalSince1970 <= from { continue }
                page.coverage.gaps.append("runnerRemoved/" + loss.mac)
                page.coverage.complete = false
            }
            return page
        }
    }
}

@MainActor
final class AuditLog {
    private let store: AuditStore
    private var pending: Task<Void, Never>?
    let idleActivity = IdleActivity()

    func receive(_ events: [AuditEvent]) async throws {
        for var event in events {
            event.occurredAt = min(event.occurredAt, .now)
            idleActivity.observe(event)
        }
        try await store.receive(events)
    }

    func identify(_ jobs: [ActionJob], repository: Int, run: Int64, attempt: Int?) {
        let previous = pending
        pending = Task { [store] in
            await previous?.value
            await store.identify(jobs, repository: repository, run: run, attempt: attempt)
        }
    }
    private struct Follower {
        let actor: String
        let receipt: String
        let next: AuditQuery
        let lastRead: ContinuousClock.Instant
    }

    private var followers: [UUID: Follower] = [:]
    private var activeRequests = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    var isWaitingForRequests: Bool { !drainWaiters.isEmpty }

    init(root: URL, now: @escaping @Sendable () -> Date = { .now }) {
        store = AuditStore(root: root, now: now)
    }

    /// Synchronous controls enqueue in action order. Reads and shutdown wait for preceding writes.
    func record(_ event: AuditEvent) {
        idleActivity.observe(event)
        let previous = pending
        pending = Task { [store] in
            await previous?.value
            do { try await store.append(event) }
            catch { /* The store reports the gap on the next read. */ }
        }
    }

    func markMissing(_ time: Date) {
        let previous = pending
        pending = Task { [store] in
            await previous?.value
            await store.markMissing(time)
        }
    }

    func flush() async {
        if activeRequests > 0 {
            await withCheckedContinuation { drainWaiters.append($0) }
        }
        await pending?.value
        await store.persistGap()
    }

    /// Finish pending writes and close the database before removing the host directory.
    func close() async throws {
        await flush()
        try await store.close()
    }

    func maintain() async {
        while !Task.isCancelled {
            await store.maintain()
            do { try await Task.sleep(for: .seconds(3600)) }
            catch { return }
        }
    }

    func answer(_ request: AuditRequest, administrator: Bool, access: AuditEvent,
                distributions: Set<String>? = nil, importReports: @MainActor () async -> Void = {},
                authorized: @MainActor () -> Bool) async throws -> AuditPage {
        // XPC handlers outlive their callers. Shutdown also needs the access record queued below.
        activeRequests += 1
        defer {
            activeRequests -= 1
            if activeRequests == 0 {
                for waiter in drainWaiters { waiter.resume() }
                drainWaiters.removeAll()
            }
        }
        await importReports()
        await pending?.value
        await store.persistGap()
        var result = access
        var recorded = false
        defer { if !recorded { record(result) } }
        do {
            switch request {
            case .list(let query):
                // Each successful page authorizes only its exact continuation. Record
                // the opening read once, including when a paired Mac reconnects.
                let follower = query.streamID.flatMap { followers[$0] }
                let continuing = follower?.actor == access.actor && follower?.next == query
                let receipt = continuing ? follower?.receipt : nil
                let page = try await store.list(query, administrator: administrator, distributions: distributions, excluding: receipt)
                guard authorized() else {
                    result.outcome = "refused"
                    throw HostSettingsError("Audit access changed. Repeat the request.")
                }
                if let stream = query.streamID {
                    recorded = continuing
                    result.details["command"] = "tail"
                    let now = ContinuousClock.now
                    followers = followers.filter { $0.value.lastRead.duration(to: now) < .seconds(60) }
                    if page.streamFinished == true {
                        followers[stream] = nil
                    } else {
                        var next = query
                        next.cursor = page.resumeCursor
                        followers[stream] = Follower(actor: access.actor, receipt: receipt ?? access.eventID, next: next, lastRead: now)
                    }
                }
                return page
            case .retention(let days):
                guard administrator, days.map({ $0 > 0 }) ?? true else {
                    result.outcome = "refused"
                    throw HostSettingsError("Only an administrator can set a positive retention period or keep all events.")
                }
                let queue = try await store.open()
                // Recheck after opening the store, immediately before submitting the write.
                guard authorized() else {
                    result.outcome = "refused"
                    throw HostSettingsError("Audit access changed. Repeat the request.")
                }
                let page = try await Self.changeRetention(access, in: queue, at: store.now())
                recorded = true
                return page
            }
        } catch {
            if result.outcome != "refused" { result.outcome = "failed" }
            throw error
        }
    }

    private static func changeRetention(_ access: AuditEvent, in queue: DatabaseQueue, at date: Date) async throws -> AuditPage {
        try await queue.write { db in
            var entry = access
            entry.recordedAt = date
            var settings = try AuditStore.state(db)
            try settings.expire(in: db, at: entry.recordedAt)
            settings.retentionDays = entry.retentionDays
            try settings.expire(in: db, at: entry.recordedAt)
            try AuditState.update(settings).execute(db)
            try AuditEvent.insert { entry }.execute(db)
            return settings.page([entry], now: entry.recordedAt)
        }
    }
}

extension HostSettingsModel {
    func auditEvent(_ event: String, category: String, requester: UUID? = nil, source: String? = nil,
                    mac: UUID? = nil, outcome: String = "succeeded") -> AuditEvent {
        let context = AuditOperation.current
        let requester = requester ?? context?.requester
        return AuditEvent(operationID: (context?.id ?? UUID()).uuidString, actor: requester?.uuidString ?? "local",
                   actorName: requester.flatMap { management.client($0)?.name } ?? context?.requesterName,
                   source: requester == nil ? (context?.source ?? source ?? "app") : "client", mac: mac?.uuidString ?? "coordinator",
                   macName: mac == nil ? management.name : mac.flatMap { managedMacs.mac($0)?.name },
                   category: category, event: event, outcome: outcome)
    }

    func answerAudit(_ request: AuditRequest, from requester: UUID? = nil) async -> HostLinkReply {
        do { try management.restorePairingsIfNeeded() }
        catch { return .refused("The service could not verify its pairings.") }
        guard management.coordinator == nil else { return .refused("Read the audit log on the coordinator.") }
        let administrator: Bool
        if let requester {
            guard let pairing = management.client(requester) else { return .refused("The paired Mac pairing changed.") }
            administrator = management.isAdmin(pairing)
        } else {
            administrator = true
        }
        var access = auditEvent("audit.read", category: "audit", requester: requester, source: "cli")
        if case .retention(let days) = request {
            access.event = "audit.retentionChanged"
            access.retentionDays = days
        }
        func visibleDistributions() -> Set<String>? {
            guard requester != nil else { return nil }
            return Set(distribution.ledger.environments.compactMap { hasPrivateRepository($0.id) ? String($0.id) : nil })
        }
        let distributions = visibleDistributions()
        do {
            var page = try await audit.answer(request, administrator: administrator, access: access,
                                              distributions: distributions, importReports: importLocalChanges) {
                guard management.coordinator == nil else { return false }
                guard let requester else { return true }
                guard let pairing = management.client(requester) else { return false }
                return (!administrator || management.isAdmin(pairing)) && distributions == visibleDistributions()
            }
            if case .list(let query) = request { includeReportCoverage(in: &page, for: query) }
            return .audit(page)
        } catch let error as HostSettingsError { return .refused(error.message) }
        catch { return .refused("The coordinator could not access its audit log. Check storage and permissions.") }
    }

    func pauseEvent(_ paused: Bool, vm: PublicRunnerChange.Target? = nil, workload: RunnerWorkload? = nil, requester: UUID? = nil,
                    source: String = "app", mac: UUID? = nil) -> AuditEvent {
        let target = vm == nil ? "runner" : "publicVM"
        var event = auditEvent(target + (paused ? ".pause" : ".resume"), category: "configuration",
                               requester: requester, source: source, mac: mac)
        if let vm, vm.repository != PublicRunnerStatus.poolTarget { event.repository = String(vm.repository) }
        if let workload { event.details["workload"] = workload.commandName }
        return event
    }

    private func canAttribute(_ event: AuditEvent) -> Bool {
        do { try management.restorePairingsIfNeeded() }
        catch {
            installation.auditQueue.reportAuditLoss(at: event.occurredAt, destination: "unknown")
            return false
        }
        return true
    }

    func recordRemotePause(_ event: AuditEvent?, error: (any Error)? = nil) {
        guard var event, canAttribute(event) else { return }
        if let error {
            if case .refused = error as? HostLinkError {
                event.outcome = "refused"
                event.reason = "changeRefused"
            } else if error is HostSettingsError {
                event.outcome = "refused"
                event.reason = "changeRefused"
            } else {
                event.outcome = "unknown"
                event.reason = "changeNotConfirmed"
            }
        }
        submitAudit(event)
    }

    func recordPause(_ event: AuditEvent?, succeeded: Bool) {
        guard var event, canAttribute(event) else { return }
        if !succeeded {
            event.outcome = "refused"
            event.reason = "changeRefused"
        }
        submitAudit(event)
    }
}
