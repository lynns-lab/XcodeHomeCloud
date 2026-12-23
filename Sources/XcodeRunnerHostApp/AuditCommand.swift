import ArgumentParser
import Foundation
import XcodeRunnerHostProtocol

extension HostControl {
    struct Audit: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Read the manager’s audit log.", subcommands: [List.self, Trace.self, Summary.self, Tail.self, Retention.self]
        )

        @MainActor static func page(_ request: AuditRequest, on host: LocalHostOption) async throws -> AuditPage {
            guard case .audit(let report) = try await HostControl.reply(to: .audit(request), on: host.destination()) else {
                throw HostControl.unexpectedAnswer
            }
            return report
        }

        static func encoder() -> JSONEncoder {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .custom { date, encoder in
                var value = encoder.singleValueContainer()
                let millis = (date.timeIntervalSince1970 * 1000).rounded()
                let second = floor(millis / 1000)
                let base = Date(timeIntervalSince1970: second).ISO8601Format().dropLast()
                try value.encode(String(base) + String(format: ".%03dZ", Int(millis - second * 1000)))
            }
            return encoder
        }

        static func selectedFields(_ fields: String) -> Set<String> {
            Set(fields.split(separator: ",").map(String.init))
        }

        struct Filters: ParsableArguments {
            @Option(help: "Inclusive ISO 8601 time or age such as 24h or 7d.") var since: String?
            @Option(help: "Exclusive ISO 8601 time or age.") var until: String?
            @Option(help: "Target Mac name or pairing ID.") var mac: String?
            @Option(help: "Actor name or pairing ID.") var actor: String?
            @Option var repository: String?
            @Option var category: String?
            @Option var event: String?
            @Option var outcome: String?
            @OptionGroup var host: LocalHostOption

            func query() throws -> AuditQuery {
                let now = Date()
                return try AuditQuery(since: since.map { try List.bound($0, now: now) },
                                      until: until.map { try List.bound($0, now: now) },
                                      mac: mac, actor: actor, repository: repository, category: category,
                                      event: event, outcome: outcome)
            }
        }

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List events in reverse recording order.")
            @OptionGroup var filters: Filters
            @Option var limit = 100
            @Option(help: "Continue after the previous page’s nextCursor.") var cursor: String?
            @Option(help: "Comma-separated event fields for JSON.") var fields: String?
            @Flag var json = false

            static func bound(_ value: String, now: Date) throws -> Date {
                if let match = value.wholeMatch(of: /([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]+))?(Z|[+-][0-9]{2}:?[0-9]{2})/) {
                    let parser = DateFormatter()
                    parser.locale = Locale(identifier: "en_US_POSIX")
                    parser.calendar = Calendar(identifier: .iso8601)
                    parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
                    parser.isLenient = false
                    guard let date = parser.date(from: String(match.1) + match.3) else {
                        throw ValidationError("Invalid audit timestamp.")
                    }
                    // Stored times have millisecond precision. Round up finer bounds in decimal
                    // so [since, until) includes exactly the matching stored instants.
                    let digits = match.2 ?? ""
                    let milliseconds = Int((String(digits.prefix(3)) + "000").prefix(3)) ?? 0
                    let remainder = digits.dropFirst(3).contains { $0 != "0" } ? 1 : 0
                    return date.addingTimeInterval(Double(milliseconds + remainder) / 1000)
                }
                if let unit = value.last, let seconds = ["s": 1, "m": 60, "h": 3600, "d": 86400][String(unit)],
                   let amount = Int(value.dropLast()), amount >= 0 {
                    let time = now.addingTimeInterval(-Double(amount) * Double(seconds))
                    let millis = (time.timeIntervalSinceReferenceDate * 1000).rounded()
                    let rounded = Date(timeIntervalSinceReferenceDate: millis / 1000)
                    return rounded < time ? Date(timeIntervalSinceReferenceDate: (millis + 1) / 1000) : rounded
                }
                throw ValidationError("Use an ISO 8601 timestamp or a duration such as 30m, 24h or 7d.")
            }

            @MainActor func run() async throws {
                var query = try filters.query()
                query.limit = limit
                query.cursor = cursor
                let report = try await Audit.page(.list(query), on: filters.host)
                if json || fields != nil {
                    let encoder = Audit.encoder()
                    var data = try encoder.encode(report)
                    if let fields {
                        let selected = Audit.selectedFields(fields)
                        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let entries = object["events"] as? [[String: Any]] else { throw HostControl.unexpectedAnswer }
                        object["events"] = entries.map { $0.filter { selected.contains($0.key) } }
                        data = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
                    }
                    try FileHandle.standardOutput.write(contentsOf: data + Data([10]))
                    return
                }
                for event in report.events {
                    print(event.occurredAt.ISO8601Format(), event.eventID, event.operationID, event.event, event.actorName ?? event.actor,
                          "→", event.macName ?? event.mac, event.outcome, event.reason ?? "")
                }
                if let cursor = report.nextCursor { print("Next page: --cursor \(cursor)") }
                if let cursor = report.resumeCursor { print("Repeat the same filters and destination with audit tail --cursor \(cursor)") }
                for warning in report.warnings {
                    try FileHandle.standardError.write(contentsOf: Data((warning + "\n").utf8))
                }
            }
        }

        struct Tail: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Follow manager recording order. Use --since to replay history first.")
            @OptionGroup var filters: Filters
            @Option(help: "Resume from a list page or stream record.") var cursor: String?
            @Option(help: "Comma-separated event fields. Keeps eventID and resumeCursor.") var fields: String?
            @Flag var jsonl = false

            static func line(_ event: AuditEvent, page: AuditPage, fields: String?, jsonl: Bool) throws -> Data {
                let resume = try page.cursor(after: event)
                if jsonl || fields != nil {
                    let encoded = try Audit.encoder().encode(event)
                    guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
                        throw HostControl.unexpectedAnswer
                    }
                    if let fields {
                        let selected = Audit.selectedFields(fields)
                        object = object.filter { selected.contains($0.key) }
                    }
                    object["eventID"] = event.eventID
                    object["schemaVersion"] = page.schemaVersion
                    object["resumeCursor"] = resume
                    return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys) + Data([10])
                }
                let text = [event.occurredAt.ISO8601Format(), event.eventID, event.operationID, event.event,
                            event.actorName ?? event.actor, "→", event.macName ?? event.mac, event.outcome, event.reason,
                            "--cursor", resume].compactMap { $0 }.joined(separator: " ")
                return Data((text + "\n").utf8)
            }

            @concurrent private static func output(_ page: AuditPage, fields: String?, jsonl: Bool) async throws {
                for event in page.events {
                    try Task.checkCancellation()
                    try FileHandle.standardOutput.write(contentsOf: line(event, page: page, fields: fields, jsonl: jsonl))
                }
            }

            @MainActor func run() async throws {
                let target = try filters.host.destination()
                var query = try filters.query()
                query.streamID = UUID()
                query.cursor = cursor
                var diagnostics = Set<String>()
                do {
                    while !Task.isCancelled {
                        guard case .audit(let report) = try await HostControl.reply(to: .audit(.list(query)), on: target),
                              let next = report.resumeCursor else { throw HostControl.unexpectedAnswer }
                        let current = Set(report.coverage.gaps.map { "Gap: " + $0 } + report.warnings)
                        for note in current.subtracting(diagnostics).sorted() {
                            try FileHandle.standardError.write(contentsOf: Data((note + "\n").utf8))
                        }
                        diagnostics = current
                        try await Self.output(report, fields: fields, jsonl: jsonl)
                        query.cursor = next
                        if report.streamFinished == true { return }
                        if report.nextCursor == nil { try await Task.sleep(for: .seconds(1)) }
                    }
                } catch is CancellationError where Task.isCancelled { return }
            }
        }

        struct Summary: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Summarize the full matching interval on the manager.")
            @OptionGroup var filters: Filters
            @Option(help: "Group by mac, repository or reason.") var groupBy = "mac"
            @Flag var json = false

            @MainActor func run() async throws {
                var query = try filters.query()
                guard let grouping = AuditGrouping(rawValue: groupBy) else {
                    throw ValidationError("Choose --group-by mac, repository or reason.")
                }
                query.groupBy = grouping
                let report = try await Audit.page(.list(query), on: filters.host)
                guard let summary = report.summary else { throw HostControl.unexpectedAnswer }
                if json { return try HostControl.write(report) }
                for group in summary.groups {
                    print(group.macName ?? group.key, "events", group.events, "jobs", group.jobs,
                          "dispatches", group.dispatchAttempts, "submissions", group.submissionAttempts,
                          "retries", group.retries, "failed", "\(group.failures)/\(group.denominator)", "unknown", group.unknown)
                    for key in group.durations.keys.sorted() {
                        guard let timing = group.durations[key] else { continue }
                        print("  ", key, "median ms", timing.medianMS.map { String($0) } ?? "-",
                              "p95 ms", timing.p95MS.map { String($0) } ?? "-", "samples", timing.samples, "missing", timing.missing)
                    }
                    for example in group.examples {
                        print("  ", example.eventID, example.dispatchID ?? example.submissionID ?? example.operationID, example.outcome)
                    }
                }
                for gap in report.coverage.gaps { print("Gap", gap) }
            }
        }

        struct Trace: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Follow an operation through its recorded steps.")
            @Option var operation: String?
            @Option var submission: String?
            @Option var dispatch: String?
            @Option var githubRun: String?
            @Option var attempt: Int?
            @Option(help: "Submitting dashboard pairing ID.") var dashboard: String?
            @Option(help: "Archive or TestFlight run ID.") var distribution: String?
            @OptionGroup var host: LocalHostOption
            @Flag var json = false

            @MainActor func run() async throws {
                let target = try host.destination()
                guard [operation, distribution, submission, dispatch, githubRun].compactMap({ $0 }).count == 1,
                      attempt == nil || githubRun != nil,
                      dashboard == nil || submission != nil else {
                    throw ValidationError("Choose --operation ID, --distribution ID, --submission ID [--dashboard ID], --dispatch ID or --github-run ID [--attempt N].")
                }
                var query = AuditQuery()
                if let dispatch {
                    guard let id = UUID(uuidString: dispatch) else { throw ValidationError("Invalid dispatch ID.") }
                    query.dispatchID = id.uuidString
                } else if let githubRun {
                    guard let id = Int64(githubRun), id > 0, attempt.map({ $0 > 0 }) ?? true else {
                        throw ValidationError("Use a positive GitHub run ID and attempt.")
                    }
                    query.githubRunID = String(id)
                    query.githubAttempt = attempt
                } else if let submission {
                    guard let id = UUID(uuidString: submission) else { throw ValidationError("Invalid submission ID.") }
                    query.submissionID = id.uuidString
                    if let dashboard {
                        guard let actor = UUID(uuidString: dashboard) else { throw ValidationError("Invalid dashboard ID.") }
                        query.dashboardID = actor.uuidString
                    }
                } else if let identifier = operation ?? distribution {
                    query.category = distribution == nil ? nil : "distribution"
                    query.operationID = UUID(uuidString: identifier)?.uuidString ?? identifier
                }
                var events: [AuditEvent] = []
                var gaps = Set<String>()
                repeat {
                    guard case .audit(let page) = try await HostControl.reply(to: .audit(.list(query)), on: target)
                    else { throw HostControl.unexpectedAnswer }
                    events += page.events
                    query.cursor = page.nextCursor
                    gaps.formUnion(page.coverage.gaps)
                } while query.cursor != nil
                if submission != nil, Set(events.map { $0.details["initiator"] ?? $0.actor }).count > 1 {
                    throw ValidationError("Multiple dashboards used this submission ID. Add --dashboard ID.")
                }
                let trace = AuditTrace(events: events.reversed(), gaps: gaps.sorted(),
                                       workflow: githubRun != nil, dispatchID: query.dispatchID)
                if json { return try HostControl.write(trace) }
                for item in trace.events {
                    print(item.occurredAt.ISO8601Format(), item.eventID, item.event, item.outcome,
                          item.reason ?? "", item.details.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
                }
                print("Outcome: \(trace.summary.outcome)")
                for gap in trace.gaps { print("Gap: \(gap)") }
            }
        }

        struct Retention: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Set how long to keep audit events. Expired events are deleted.")
            @Option var days: Int?
            @Flag var unlimited = false
            @OptionGroup var host: LocalHostOption
            @MainActor func run() async throws {
                guard (days != nil) != unlimited else { throw ValidationError("Choose --days N or --unlimited.") }
                try HostControl.write(await Audit.page(.retention(days: days), on: host))
            }
        }
    }
}
