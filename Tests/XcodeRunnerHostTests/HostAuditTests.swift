import DistributionKit
import Foundation
import ParameterStoreKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    @Test func auditTracesSavedLabelsEvenWhenTheReplyIsLost() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let context = AuditOperation(source: "service")
        await AuditOperation.$current.withValue(context) {
            let request = HostSettingsRequest.saveRunnerLabels(["stable"])
            let answer = await host.answer(request)
            host.recordDelivery(.failure(HostLinkError.timedOut))
            await host.finish(request, answeredWith: answer, registersRunners: true)
        }
        host.setPaused(true)
        guard case .audit(let page) = await host.answerAudit(.list(.init(operationID: context.id.uuidString))) else {
            Issue.record("Missing operation")
            return
        }
        let trace = AuditTrace(events: page.events.reversed(), gaps: page.coverage.gaps)
        #expect(trace.events.map(\.event) == ["configuration.labels", "operation.reply", "github.synchronize"])
        #expect(trace.events.first?.details["after.labels"] == "stable")
        #expect(trace.events.first?.outcome == "succeeded")
        #expect(trace.events.first { $0.event == "operation.reply" }?.outcome == "unknown")
        #expect(trace.events.last?.outcome == "pending")
        #expect(trace.summary.outcome == "unknown")
    }

    @Test func auditShowsRejectedSelectionAndSuccessfulReplySeparately() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let context = AuditOperation(source: "service")
        await AuditOperation.$current.withValue(context) {
            let answer = await host.github.answer(.selectRepositoriesWithPrivateRunners([123]))
            guard case .refused = answer else {
                Issue.record("Unexpected repository selection")
                return
            }
            host.recordDelivery(.success(()))
        }
        guard case .audit(let page) = await host.answerAudit(.list(.init(operationID: context.id.uuidString))) else {
            Issue.record("Missing selection history")
            return
        }
        let trace = AuditTrace(events: page.events.reversed(), gaps: [])
        #expect(trace.events.map(\.outcome) == ["refused", "succeeded"])
        #expect(trace.summary.outcome == "refused")
    }

    @Test func sharedDefaultsRefusalBelongsToTheAttemptedSave() {
        let first = HostJobOptions()
        var second = first
        second.buildSettings = [.init(name: "FEATURE", value: "YES")]
        #expect(PairedMacs.deliveryFailure(expected: first, attempted: first, current: second, refused: true) == "refused")
        #expect(PairedMacs.deliveryFailure(expected: second, attempted: first, current: second, refused: true) == "pending")
        #expect(PairedMacs.deliveryFailure(expected: first, attempted: second, current: second, refused: true) == "superseded")
    }

    @Test func auditOmitsSharedValuesAndLocalPaths() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        _ = await host.answer(.saveJobDefaults(.init([.environment: [.init(name: "TOKEN", value: "private-default")]])))
        _ = await host.answer(.saveBuildService(path: "/private/path/to/service"))
        guard case .audit(let page) = await host.answerAudit(.list(.init(category: "configuration"))) else {
            Issue.record("No settings changes")
            return
        }
        #expect(page.events.count == 2)
        let output = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
        #expect(!output.contains("private-default"))
        #expect(!output.contains("private"))
    }

    @Test func localAuditRetriesStayWithTheirPairingAndCommitOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workerStore = MemorySecretStore()
        let peers = MemorySecretStore()
        let mac = UUID()
        let id = UUID()
        let key = Data(repeating: 7, count: 32)
        let coordinator = HostPairing(id: id, name: "Coordinator", key: key)
        let runner = HostPairing(id: id, name: "Mini", key: key)
        try workerStore.write(JSONEncoder().encode(HostManagement.Record(hostID: mac, coordinator: coordinator)))
        try peers.write(JSONEncoder().encode([PairedMac(pairing: runner, hostID: mac)]))
        let worker = managedMac(named: "Mini", store: workerStore, at: root.appending(path: "runner"))
        defer { await closeAuditLogs(worker) }
        let service = HostSettingsService(installation: worker.installation)
        _ = try await service.update(.xcode(developerDirectory: "/private/Xcode.app/Contents/Developer"), source: .mcp)
        try worker.installation.auditQueue.bindAudit(to: id)
        let client = UUID()
        AuditOperation.$current.withValue(.init(requester: client, requesterName: "Lab")) { worker.setPaused(true) }
        let operation = UUID()
        await AuditOperation.$current.withValue(.init(id: operation, requester: id)) {
            _ = await worker.answer(.setPaused(false), requester: id)
            worker.queueAcknowledgment(operation, outcome: "acknowledged", to: coordinator)
        }
        let restored = HostInstallation(homeDirectory: worker.installation.homeDirectory)
        let batch = try restored.auditQueue.delivery(for: id)
        #expect(batch.reports.count == 3)
        #expect(try restored.auditQueue.delivery(for: UUID()).reports.isEmpty)
        #expect(!String(decoding: try JSONEncoder().encode(batch), as: UTF8.self).contains("private"))
        let host = managedMac(at: root, managedStore: peers)
        defer { await closeAuditLogs(host) }
        guard case .audit(let before) = await host.answerAudit(.list(.init())) else {
            Issue.record("Missing audit report")
            return
        }
        #expect(!before.coverage.complete)
        try await host.receiveAudit(batch, from: runner)
        await host.audit.flush()
        let reopened = managedMac(at: root, managedStore: peers)
        defer { await closeAuditLogs(reopened) }
        try await reopened.receiveAudit(batch, from: runner)
        try restored.auditQueue.acknowledge(batch, for: id)
        #expect(try restored.auditQueue.delivery(for: id).reports.isEmpty)
        guard case .audit(let result) = await reopened.answerAudit(.list(.init(mac: id.uuidString))) else {
            Issue.record("Missing runner observations")
            return
        }
        #expect(result.events.count == 3)
        #expect(result.events.allSatisfy { $0.actor == id.uuidString && $0.macName == "Mini" })
        #expect(result.events.contains { $0.source == "mcp" })
        let pause = try #require(result.events.first { $0.event == "runner.pause" })
        #expect(pause.category == "configuration" && pause.source == "client")
        #expect(pause.details["initiator"] == client.uuidString)
        let operationOnRunner = RemoteOperation(repository: "App", name: "App", directory: "",
            command: .xcode(.init(.test, arguments: ["--destination=generic/platform=iOS", "--", "-destination", "platform=macOS"])))
        let run = HostRun(operation: operationOnRunner, client: HostPairing(id: client, name: "Lab", key: nil))
        worker.operations.history.begin(run)
        worker.operations.history.interrupt(run.id)
        await worker.operations.history.flush()
        let runs = try restored.auditQueue.delivery(for: id)
        try await reopened.receiveAudit(runs, from: runner)
        try restored.auditQueue.acknowledge(runs, for: id)
        let filter = AuditQuery(submissionID: run.id.submission.uuidString, clientID: client.uuidString)
        guard case .audit(let history) = await reopened.answerAudit(.list(filter)) else { throw HostLinkError.unexpectedReply }
        #expect(history.events.count == 2)
        #expect(history.events.last?.details["destination"] == "generic/platform=iOS | platform=macOS")
        #expect(Set(history.events.map(\.operationID)).count == 1)
        #expect(AuditTrace(events: history.events, gaps: []).summary.outcome == "interrupted")
        #expect(history.events.allSatisfy { $0.details["target"] == "coordinator" })
        var aggregate = filter
        aggregate.groupBy = .mac
        guard case .audit(let totals) = await reopened.answerAudit(.list(aggregate)) else { throw HostLinkError.unexpectedReply }
        let clientJobs = try #require(totals.summary?.groups.first)
        #expect(clientJobs.jobs == 1 && clientJobs.submissionAttempts == 1)
        #expect(clientJobs.cancelled == 1 && clientJobs.denominator == 0)
        let first = GitHubRunnerJob(id: UUID(), repositoryID: 1, repository: "org/project", runnerID: 2, jit: "one-job", policy: nil)
        let audit = RunnerAudit(job: first, slot: 1, workload: "macOS", coordinator: id,
                                installation: restored, settings: worker)
        var channel: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_DGRAM, 0, &channel) == 0)
        defer { for fd in channel { close(fd) } }
        ListenerReport.launched.send(to: channel[1])
        let stopped = ProcessInfo.processInfo.systemUptime
        ListenerReport.signaled(9).send(to: channel[1], at: stopped)
        try await Task.sleep(for: .milliseconds(20))
        ListenerReport.cleanupFailed.send(to: channel[1])
        ListenerReport.read(from: channel[0], into: audit)
        audit.ended(failed: true, withdrawn: false, cancelled: false)
        audit.cleanedUp()
        let reports = try restored.auditQueue.delivery(for: id)
        #expect(!String(decoding: try JSONEncoder().encode(reports), as: UTF8.self).contains("one-job"))
        for _ in 0..<2 { try await reopened.receiveAudit(reports, from: runner) }
        try restored.auditQueue.acknowledge(reports, for: id)
        guard case .audit(let launch) = await reopened.answerAudit(.list(.init(dispatchID: first.id.uuidString))) else {
            throw HostLinkError.unexpectedReply
        }
        let trace = AuditTrace(events: launch.events, gaps: [], dispatchID: first.id.uuidString)
        #expect(trace.events.map(\.event) == ["runner.received", "runner.launched", "runner.listenerExit", "runner.cleanup"])
        #expect(trace.events.first { $0.event == "runner.listenerExit" }?.details["serviceSignal"] == "9")
        #expect(trace.events.allSatisfy { $0.mac == id.uuidString })
        #expect(trace.events.suffix(2).map(\.reason) == ["startupFailed", "cleanupFailed"])
        let exit = try #require(trace.events.first { $0.event == "runner.listenerExit" })
        #expect(exit.occurredAt <= (trace.events.last?.occurredAt ?? .distantPast))
        let cleanup = try #require(trace.events.last?.details["cleanupMS"].flatMap(Int.init))
        #expect(cleanup >= 19)
        let blocked = restored.hostRoot.appending(path: "PendingAudit/" + id.uuidString)
        try FileManager.default.removeItem(at: blocked)
        try Data().write(to: blocked)
        worker.queueAcknowledgment(UUID(), outcome: "acknowledged", to: coordinator)
        try FileManager.default.removeItem(at: blocked)
        let loss = try restored.auditQueue.delivery(for: id)
        try await reopened.receiveAudit(loss, from: runner)
        try restored.auditQueue.acknowledge(loss, for: id)
        guard case .audit(let incomplete) = await reopened.answerAudit(.list(.init())) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(incomplete.coverage.gaps.contains("writeFailed/" + id.uuidString))
        guard case .audit(let local) = await reopened.answerAudit(.list(.init(mac: "coordinator"))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(local.coverage.complete)
        try peers.write(JSONEncoder().encode([PairedMac]()))
        reopened.managedMacs.reload()
        await reopened.audit.flush()
        let removed = managedMac(at: root, managedStore: peers)
        defer { await closeAuditLogs(removed) }
        guard case .audit(let gaps) = await removed.answerAudit(.list(.init())) else { throw HostLinkError.unexpectedReply }
        #expect(gaps.coverage.gaps.contains("runnerRemoved/" + id.uuidString))
        await removed.audit.flush()
        #expect(result.events.filter { $0.operationID == operation.uuidString }.map(\.event) == ["runner.settingsAcknowledged"])
    }

    @Test func auditListsPauseDecisionsAcrossRestarts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        host.hostState = .stopping
        host.setPaused(false)
        await host.audit.flush()
        let restarted = managedMac(at: root)
        defer { await closeAuditLogs(restarted) }
        guard case .audit(let first) = await restarted.answerAudit(.list(.init(category: "configuration", limit: 1))) else {
            Issue.record("Could not read the audit log")
            return
        }
        #expect(first.events.map(\.event) == ["runner.resume"])
        #expect(first.events.first?.outcome == "refused")
        let next = try #require(first.nextCursor)
        guard case .audit(let last) = await restarted.answerAudit(.list(.init(category: "configuration", cursor: next))) else {
            Issue.record("Could not continue from a cursor")
            return
        }
        #expect(last.events.map(\.event) == ["runner.pause"])
        #expect(last.nextCursor == nil)
        #expect(last.events.first?.outcome == "succeeded")
    }

    @Test func auditChecksAccessBeforePagingAndKeepsTiedEvents() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecretStore()
        let pairing = HostPairing(id: UUID(), name: "Laptop", key: Data(repeating: 3, count: 32))
        try store.write(JSONEncoder().encode(HostManagement.Record(hostID: UUID(), clients: [pairing])))
        let host = managedMac(store: store, at: root)
        defer { await closeAuditLogs(host) }
        let time = Date()
        for i in 0..<3 {
            var event = host.pauseEvent(i == 0, requester: pairing.id)
            event.occurredAt = time
            event.restricted = i == 2
            host.audit.record(event)
        }
        var query = AuditQuery(mac: "Managed", actor: "Laptop", category: "configuration", limit: 1)
        guard case .audit(let first) = await host.answerAudit(.list(query), from: pairing.id) else {
            Issue.record("Client could not read events")
            return
        }
        #expect(first.events.first?.restricted == false)
        #expect(first.events.first?.actor == pairing.id.uuidString)
        var summary = query
        summary.groupBy = .mac
        guard case .audit(let visible) = await host.answerAudit(.list(summary), from: pairing.id) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(visible.summary?.groups.first?.events == 2)
        query.cursor = try #require(first.nextCursor)
        query.since = .distantFuture
        guard case .audit(let second) = await host.answerAudit(.list(query), from: pairing.id) else {
            Issue.record("Client could not continue")
            return
        }
        #expect(second.events.map(\.event) == ["runner.pause"])
        #expect(second.nextCursor == nil)
        guard case .refused = await host.answerAudit(.retention(days: 1), from: pairing.id) else {
            Issue.record("Client without key access changed retention")
            return
        }
        guard case .audit(let all) = await host.answerAudit(.list(.init(category: "configuration"))) else {
            Issue.record("Coordinator could not read events")
            return
        }
        #expect(all.events.count == 3)
    }

    @Test func auditTailContinuesFromAListSnapshotAndResumesAfterEachLine() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let time = Date()
        func emit(_ offset: TimeInterval) -> String {
            var event = host.pauseEvent(true)
            event.occurredAt = time.addingTimeInterval(offset)
            host.audit.record(event)
            return event.eventID
        }
        func page(_ query: AuditQuery) async throws -> AuditPage {
            guard case .audit(let result) = await host.answerAudit(.list(query)) else { throw HostLinkError.unexpectedReply }
            return result
        }
        let old = emit(0)
        let current = emit(0)
        let deadline = AuditQuery(until: time.addingTimeInterval(3600), streamID: UUID())
        #expect(try await page(deadline).events.isEmpty)
        var list = AuditQuery(category: "configuration", limit: 1)
        let first = try await page(list)
        #expect(first.events.map(\.eventID) == [current])
        list.cursor = try #require(first.nextCursor)
        let next = emit(0)
        let second = try await page(list)
        #expect(second.events.map(\.eventID) == [old])
        #expect(first.resumeCursor == second.resumeCursor)
        let late = emit(-300)
        var follow = AuditQuery(category: "configuration", streamID: UUID(), limit: 2, cursor: second.resumeCursor)
        let batch = try await page(follow)
        #expect(batch.events.map(\.eventID) == [next, late])
        let record = try #require(batch.events.first)
        let line = try HostControl.Audit.Tail.line(record, page: batch, fields: "event", jsonl: true)
        #expect(line.filter { $0 == 10 }.count == 1)
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(Set(object.keys) == ["eventID", "schemaVersion", "resumeCursor", "event"])
        #expect(object["eventID"] as? String == next)
        follow.cursor = try #require(object["resumeCursor"] as? String)
        follow.streamID = UUID()
        let resumed = try await page(follow)
        #expect(resumed.events.map(\.eventID) == [late])
        follow.cursor = resumed.resumeCursor
        #expect(try await page(follow).events.isEmpty)
        let newest = emit(-60)
        follow.cursor = first.nextCursor
        #expect(try await page(follow).events.map(\.eventID) == [next, late])
        var replay = AuditQuery(since: time.addingTimeInterval(-600), until: time.addingTimeInterval(1),
                                category: "configuration", streamID: UUID(), limit: 2)
        var ids = [String]()
        repeat {
            let chunk = try await page(replay)
            ids += chunk.events.map(\.eventID)
            replay.cursor = chunk.nextCursor
        } while replay.cursor != nil
        #expect(ids == [old, current, next, late, newest])

        for (index, mac) in [UUID().uuidString, "coordinator"].enumerated() {
            let request = String(index + 1)
            let completion = AuditEvent(actor: "coordinator", source: "github", mac: "coordinator", repository: "42",
                                        category: "dispatch", event: "dispatch.jobCompleted", outcome: "completed",
                                        details: ["scaleSetID": "7", "runnerRequestID": request])
            host.audit.record(completion)
            var filtered = AuditQuery(mac: mac, event: "dispatch.jobCompleted", streamID: UUID())
            let initial = try await page(filtered)
            filtered.cursor = initial.resumeCursor
            let dispatch = UUID().uuidString
            host.audit.record(AuditEvent(operationID: dispatch, actor: "coordinator", source: "github", mac: mac,
                                        repository: "42", category: "dispatch", event: "dispatch.jobStarted", outcome: "running",
                                        details: ["dispatchID": dispatch, "scaleSetID": "7", "runnerRequestID": request, "runnerID": "8"]))
            let correction = try await page(filtered)
            #expect(correction.events.map(\.event) == ["dispatch.attributed"])
            #expect(correction.events.first?.details["originalEventID"] == completion.eventID)
            filtered.cursor = correction.resumeCursor
            #expect(try await page(filtered).events.isEmpty)
        }
    }

    @Test func auditTailStartsLiveWithoutAnAccessLoopAndRechecksPermissions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        var query = AuditQuery(streamID: UUID())
        func read(_ administrator: Bool = true) async throws -> AuditPage {
            let access = host.auditEvent("audit.read", category: "audit", source: "cli")
            return try await host.audit.answer(.list(query), administrator: administrator, access: access) { true }
        }
        host.audit.record(host.pauseEvent(false))
        for _ in 0..<4 {
            let result = try await read()
            #expect(result.events.isEmpty)
            query.cursor = result.resumeCursor
        }
        let access = host.auditEvent("audit.read", category: "audit", source: "cli")
        let reads = try await host.audit.answer(.list(.init(event: "audit.read")), administrator: true, access: access) { true }
        #expect(reads.events.count == 1)
        var restricted = host.pauseEvent(true)
        restricted.restricted = true
        host.audit.record(restricted)
        let visible = host.pauseEvent(false)
        host.audit.record(visible)
        let response = try await read(false)
        #expect(response.events.map(\.eventID) == [access.eventID, visible.eventID])
        query.cursor = response.resumeCursor
        await #expect(throws: HostSettingsError.self) {
            let denied = host.auditEvent("audit.read", category: "audit", source: "cli")
            _ = try await host.audit.answer(.list(query), administrator: false, access: denied) { false }
        }
        query.cursor = "invalid"
        await #expect(throws: HostSettingsError.self) { _ = try await read() }
    }

    @Test func auditSummaryCountsAttemptsAcrossPagesAndKeepsUnknownResultsSeparate() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let first = UUID().uuidString
        let retry = UUID().uuidString
        let missing = UUID().uuidString
        func record(_ id: String, _ name: String, _ outcome: String, _ fields: [String: String], reason: String? = nil) {
            var details = fields
            details["attemptID"] = id
            details["dispatchID"] = id
            if id == retry { details["previousDispatchID"] = first }
            host.audit.record(AuditEvent(operationID: id, actor: "coordinator", source: "github", mac: "coordinator",
                                         repository: "42", category: String(name.prefix { $0 != "." }),
                                         event: name, outcome: outcome, reason: reason, details: details))
        }
        record(first, "dispatch.reserved", "pending", ["queueMS": "20"])
        record(first, "runner.listenerExit", "failed", [:], reason: "startupFailed")
        for _ in 0..<501 { record(retry, "dispatch.candidate", "excluded", [:]) }
        record(retry, "dispatch.reserved", "pending", ["queueMS": "40"])
        record(retry, "runner.workerObserved", "running", ["startupMS": "60"])
        record(retry, "runner.listenerExit", "finished", ["executionMS": "90"])
        record(retry, "dispatch.actionsJob", "success", ["executionMS": "35", "conclusion": "success"])
        record(missing, "dispatch.dispatched", "delivered", [:])
        record(missing, "dispatch.listenerExit", "failed", [:])
        record(missing, "runner.listenerExit", "unknown", [:], reason: "guestStatusMissing")
        let query = AuditQuery(repository: "42", groupBy: .repository, limit: 1)
        guard case .audit(let report) = await host.answerAudit(.list(query)) else { throw HostLinkError.unexpectedReply }
        let group = try #require(report.summary?.groups.first)
        #expect(report.nextCursor == nil && report.events.isEmpty)
        #expect(group.events == 510 && group.jobs == 1 && group.dispatchAttempts == 3 && group.retries == 1)
        #expect(group.failures == 1 && group.denominator == 2 && group.failureRate == 0.5 && group.unknown == 1)
        #expect(group.examples.contains { $0.dispatchID == first && $0.reason == "startupFailed" })
        #expect(group.durations["queue"]?.medianMS == 30 && group.durations["queue"]?.p95MS == 40)
        #expect(group.durations["queue"]?.missing == 1)
        #expect(group.durations["execution"]?.samples == 1 && group.durations["execution"]?.medianMS == 90)
        #expect(group.durations["transfer"]?.missing == 3)
        let filtered = AuditQuery(repository: "42", event: "runner.listenerExit", groupBy: .reason)
        guard case .audit(let reasons) = await host.answerAudit(.list(filtered)) else { throw HostLinkError.unexpectedReply }
        let unknown = try #require(reasons.summary?.groups.first { $0.key == "guestStatusMissing" })
        #expect(unknown.unknown == 1 && unknown.failureRate == nil)

        let selected = UUID().uuidString
        let submission = UUID().uuidString
        let fields = ["attemptID": UUID().uuidString, "submissionID": submission]
        var event = AuditEvent(operationID: submission, actor: "local", source: "app", mac: selected,
                               category: "submission", event: "submission.candidate", outcome: "selected", details: fields)
        host.audit.record(event)
        event.eventID = UUID().uuidString
        event.mac = "coordinator"
        event.event = "submission.exit"
        event.outcome = "failed"
        host.audit.record(event)
        event.eventID = UUID().uuidString
        event.event = "submission.finished"
        event.outcome = "interrupted"
        host.audit.record(event)
        let command = AuditQuery(category: "submission", groupBy: .mac)
        guard case .audit(let submissions) = await host.answerAudit(.list(command)) else { throw HostLinkError.unexpectedReply }
        let worker = try #require(submissions.summary?.groups.first { $0.key == selected })
        #expect(worker.submissionAttempts == 1 && worker.cancelled == 1 && worker.denominator == 0)
        let signing = UUID().uuidString
        var verified = AuditEvent(actor: "local", source: "app", mac: selected, category: "signing",
                                  event: "signing.authorization", outcome: "succeeded", details: ["dispatchID": signing])
        verified.restricted = true
        host.audit.record(verified)
        guard case .audit(let authorized) = await host.answerAudit(.list(.init(category: "signing", groupBy: .mac))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(authorized.summary?.groups.first?.jobs == 1 && authorized.summary?.groups.first?.unknown == 1)
    }

    @Test func auditReportsExpiredHistoryAndRecoversAfterAWriteFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let file = host.installation.hostRoot.appending(path: "Audit.sqlite")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        host.setPaused(true)
        await host.audit.flush()
        #expect(host.isPaused)
        try FileManager.default.removeItem(at: file)
        let restoredHost = managedMac(at: root)
        defer { await closeAuditLogs(restoredHost) }
        guard case .audit(let recovered) = await restoredHost.answerAudit(.list(.init())) else {
            Issue.record("Could not recover after a failed write")
            return
        }
        #expect(recovered.coverage.gaps == ["writeFailed"])
        await restoredHost.audit.flush()
        guard case .audit(let recent) = await host.answerAudit(.list(.init(since: .now.addingTimeInterval(1)))) else {
            Issue.record("Missing recent search")
            return
        }
        #expect(recent.coverage.complete)
        await host.audit.flush()
        let reopened = managedMac(at: root)
        defer { await closeAuditLogs(reopened) }
        guard case .audit(let restored) = await reopened.answerAudit(.list(.init())) else {
            Issue.record("Could not reopen audit history")
            return
        }
        #expect(restored.coverage.gaps == ["writeFailed"])
        await reopened.audit.flush()
        var old = host.pauseEvent(false)
        old.occurredAt = Date.now.addingTimeInterval(-2 * 86400)
        host.audit.record(old)
        guard case .audit = await host.answerAudit(.retention(days: 1)),
              case .audit(let page) = await host.answerAudit(.list(.init(since: old.occurredAt))) else {
            Issue.record("Could not restore audit writes")
            return
        }
        #expect(page.coverage.gaps.contains("writeFailed"))
        #expect(page.coverage.gaps.contains("beforeAvailableHistory"))
        #expect(!page.coverage.complete)
        #expect(page.events.map(\.event) == ["audit.retentionChanged", "audit.read", "audit.read", "audit.read"])
        _ = await host.answerAudit(.retention(days: nil))
        try await host.audit.receive([old])
        guard case .audit(let replay) = await host.answerAudit(.list(.init(operationID: old.operationID))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(replay.events.isEmpty)
    }

    @Test func auditFlushWaitsForRetentionAndItsReceipt() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        var entry = host.auditEvent("audit.retentionChanged", category: "audit")
        entry.retentionDays = 7
        var shutdown: Task<AuditPage?, Never>?
        let saved = try await host.audit.answer(.retention(days: 7), administrator: true, access: entry) {
            // Enter flush synchronously before authorization returns and the write can start.
            shutdown = Task.immediate { @MainActor in
                await host.audit.flush()
                let reopened = managedMac(at: root)
                defer { await closeAuditLogs(reopened) }
                let reply = await reopened.answerAudit(.list(.init(category: "audit")))
                await reopened.audit.flush()
                guard case .audit(let page) = reply else { return nil }
                return page
            }
            #expect(host.audit.isWaitingForRequests)
            return true
        }
        let page = await shutdown?.value
        #expect(page?.retentionDays == 7)
        #expect(page?.events.first?.eventID == saved.events.first?.eventID)
    }

    @Test func idleAuditExpirationSurvivesRemovingRetention() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let start = Date()
        let clock = Mutex(start)
        host.audit = AuditLog(root: host.installation.hostRoot, now: { clock.withLock { $0 } })
        host.setPaused(true)
        guard case .audit = await host.answerAudit(.retention(days: 1)) else {
            Issue.record("Could not set retention")
            return
        }
        guard case .audit(let initial) = await host.answerAudit(.list(.init())) else { throw HostLinkError.unexpectedReply }
        let stream = AuditQuery(streamID: UUID(), cursor: try #require(initial.resumeCursor))
        clock.withLock { $0 = start.addingTimeInterval(2 * 86400) }
        guard case .refused(let error) = await host.answerAudit(.list(stream)) else {
            Issue.record("Expired cursor silently resumed")
            return
        }
        #expect(error.contains("cursor"))
        guard case .audit = await host.answerAudit(.retention(days: nil)),
              case .audit(let page) = await host.answerAudit(.list(.init(since: start))) else {
            Issue.record("Could not read history")
            return
        }
        #expect(page.coverage.gaps == ["beforeAvailableHistory"])
        #expect(page.events.allSatisfy { $0.event != "runner.pause" })
        guard case .audit(let past) = await host.answerAudit(.list(.init(until: start))) else {
            Issue.record("Could not check expired history")
            return
        }
        #expect(past.coverage.complete == false)
        guard case .audit(let unbounded) = await host.answerAudit(.list(.init())) else {
            Issue.record("Could not check unbounded history")
            return
        }
        #expect(!unbounded.coverage.complete)
    }

    @Test func auditUsesInclusiveStartAndExclusiveEndAtStoredPrecision() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let now = Date()
        let start = try HostControl.Audit.List.bound("2026-12-23T16:33:18.123Z", now: now)
        let end = try HostControl.Audit.List.bound("2026-12-23T16:33:18.123500Z", now: now)
        let relative = try HostControl.Audit.List.bound("24h", now: start.addingTimeInterval(86400.0005))
        #expect(relative == end)
        var event = host.pauseEvent(true)
        event.occurredAt = start
        host.audit.record(event)
        guard case .audit(let page) = await host.answerAudit(.list(.init(since: start, until: end))),
              case .audit(let earlier) = await host.answerAudit(.list(.init(until: start, category: "configuration"))) else {
            Issue.record("Could not search by time")
            return
        }
        #expect(page.events.map(\.eventID) == [event.eventID])
        #expect(earlier.events.isEmpty)
        #expect(throws: (any Error).self) { try HostControl.Audit.List.bound("2026-02-31T00:00:00Z", now: now) }
    }

    @Test func auditDistinguishesRemoteRefusalFromLostReply() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let id = UUID()
        host.recordRemotePause(host.pauseEvent(true, mac: id), error: HostLinkError.refused("private detail"))
        host.recordRemotePause(host.pauseEvent(false, mac: id), error: HostLinkError.timedOut)
        guard case .audit(let page) = await host.answerAudit(.list(.init(mac: id.uuidString.lowercased()))) else {
            Issue.record("Could not read history")
            return
        }
        #expect(page.events.map(\.outcome) == ["unknown", "refused"])
        #expect(!String(decoding: try JSONEncoder().encode(page), as: UTF8.self).contains("private detail"))
    }
}
