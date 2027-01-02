@testable import CompilerCacheKit
import ComputeKit
import DistributionKit
import Darwin
import Foundation
import Network
import Observation
import RunnerBuildKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    @Test func clientWaiterSurvivesUntilDispatchCanReturnBusy() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let activities = RunActivityCounter()
        let clock = ManualClock()
        let host = HostLink.$clock.withValue(clock) { managedMac(at: root, activities: activities) }
        defer { await closeAuditLogs(host) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage())
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let job = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                  submission: .init(id: UUID(), requestedAt: Date()))
        func queueUntilExpired(from client: UUID) async throws -> UUID {
            let id = try await host.pool.withSlot {
                try await host.dispatch(job, from: client, includingManagedMacs: false, allowRuntimeDownload: false,
                    next: { throw HostLinkError.unexpectedReply }, reply: { response in
                        guard case .operation(.busy) = response else { throw HostLinkError.unexpectedReply }
                        clock.advance(by: .seconds(6))
                        let status = try await host.pool.status()
                        #expect(status?.waitingJobCount == 1)
                        #expect(activities.active == 1)
                    })
                return try #require(try await host.pool.status()?.waitingJobIDs?.first)
            }
            #expect(activities.active == 1)
            clock.advance(by: .seconds(5))
            try await waitForObservation { activities.active == 0 }
            #expect(host.poolError == nil)
            #expect(try await host.pool.status()?.waitingJobCount == 0)
            return id
        }
        let client = UUID()
        let first = try await queueUntilExpired(from: client)
        #expect(try await queueUntilExpired(from: client) == first)
        #expect(try await queueUntilExpired(from: UUID()) != first)
    }

    @Test(arguments: [false, true])
    func clientWaitersReleaseAcrossMacsWhenTheHoldEnds(silent: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let timeout = Duration.seconds(8)
        let coordinatorActivity = RunActivityCounter()
        let workerActivity = RunActivityCounter()
        let coordinatorClock = ManualClock()
        let workerClock = ManualClock()
        let (host, _, shown, endpoint, _) = try await HostLink.$clock.withValue(coordinatorClock) {
            try await hostAndCheckout(at: root, operationKeepaliveTimeout: timeout, activities: coordinatorActivity)
        }
        defer { await closeAuditLogs(host) }
        let logs = host.installation.logsDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let worker = HostLink.$clock.withValue(workerClock) {
            managedMac(at: root.appending(path: "Worker"), operationKeepaliveTimeout: timeout, activities: workerActivity)
        }
        defer { await closeAuditLogs(worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))

        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = UUID()
        let job = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                  submission: submission, submissionHold: token)
        let identity = shown.id.uuidString
        let key = try shown.pairing.symmetricKey
        let pools = [host.pool, worker.pool]
        let after = Date().addingTimeInterval(1)
        let successors = Mutex<[HostExecutionPool.WaitingJob]>([])
        let dispatch: @Sendable (RemoteOperation) async throws -> HostLinkReply = { operation in
            try await HostLink.exchange(with: endpoint, key: key, identity: identity) { link in
                try await link.send(.operation(.dispatch(operation, allowRuntimeDownload: false)))
                let first = try await link.receive()
                if case .refused = first { return first }
                guard case .operation(.dispatching) = first else { throw HostLinkError.unexpectedReply }
                return try await link.receive()
            }
        }

        try await HostLink.exchange(with: endpoint, key: key, identity: identity) { link in
            try await link.send(.operation(.monitorSubmission(submission.id, hold: token)))
            guard case .completed = try await link.receive() else { throw HostLinkError.unexpectedReply }
            #expect(coordinatorActivity.active == 1 && workerActivity.started == 0)
            try await host.pool.withSlot {
                try await worker.pool.withSlot {
                    guard case .operation(.busy) = try await dispatch(job) else { throw HostLinkError.unexpectedReply }
                    #expect(coordinatorActivity.active == 1 && workerActivity.active == 1)
                    let successorsOnPools = try await [pools[0].enqueue(requestedAt: after), pools[1].enqueue(requestedAt: after)]
                    successors.withLock { $0 = successorsOnPools }
                }
            }
            let younger = successors.withLock { $0 }
            for (pool, next) in zip(pools, younger) {
                #expect(try await pool.status()?.waitingJobCount == 2)
                #expect(try await pool.reserve(next) == nil)
            }
            let samples = await [host.readRunnerSlots(), worker.readRunnerSlots()]
            let reported = try JSONDecoder().decode([RunnerSlots].self, from: JSONEncoder().encode(samples))
            let count = await MainActor.run {
                RunnerSummary(reported.map { slots in
                    let mac = RunnerMacStatus(name: "Runner", slots: slots)
                    return RunnerCardData(mac: mac, activity: RunnerActivity(sample: mac, report: nil))
                }).waiting
            }
            // One paired request waiting on both Macs, plus one local request on each.
            #expect(count == 3)
            if silent {
                try await coordinatorClock.waitForTimer(after: timeout)
                try await workerClock.waitForTimer(after: timeout)
                coordinatorClock.advance(by: .seconds(4))
                workerClock.advance(by: .seconds(4))
                try await link.send(.operation(.keepalive))
                // The worker reads its clock when the coordinator relays this renewal.
                try await workerClock.waitForCurrentTimeRead()
                coordinatorClock.advance(by: .seconds(5))
                workerClock.advance(by: .seconds(5))
                try await coordinatorClock.waitForTimer(after: .seconds(3))
                try await workerClock.waitForTimer(after: .seconds(3))
                for (pool, next) in zip(pools, younger) {
                    #expect(try await pool.status()?.waitingJobCount == 2)
                    #expect(try await pool.reserve(next) == nil)
                }
                coordinatorClock.advance(by: .seconds(3))
                guard case .refused("Lost contact while waiting for an execution slot.") =
                    try await HostLink.within(.seconds(8), link.receive) else { throw HostLinkError.unexpectedReply }
            }
        }

        let younger = successors.withLock { $0 }
        try await HostLink.within(.seconds(2)) {
            try await waitForObservation { coordinatorActivity.active == 0 && workerActivity.active == 0 }
            for (pool, next) in zip(pools, younger) {
                try await waitUntil { try await pool.status()?.waitingJobCount == 1 }
                let entries = try FileManager.default.contentsOfDirectory(atPath: pool.directory.path)
                #expect(entries.filter { $0.hasPrefix("waiter-") } == [next.identifier])
                let slot = try #require(try await pool.reserve(next))
                try await slot.withDescriptor { _ in }
            }
        }
        guard case .refused("Lost contact while waiting for an execution slot.") = try await dispatch(job)
        else { throw HostLinkError.unexpectedReply }
        try await HostLink.exchange(with: endpoint, key: key, identity: identity) { replacement in
            try await replacement.send(.operation(.monitorSubmission(submission.id, hold: UUID())))
            guard case .completed = try await replacement.receive(), case .refused = try await dispatch(job)
            else { throw HostLinkError.unexpectedReply }
        }
        var missingID = job
        missingID.submission = nil
        guard case .refused = try await dispatch(missingID) else { throw HostLinkError.unexpectedReply }
        await host.operations.timeline.flush()
        let timeline = logs.appending(path: "github-job-timeline.jsonl")
        let entries = try String(contentsOf: timeline, encoding: .utf8)
        #expect(entries.split(separator: "\n").contains { entry in
            entry.contains(submission.id.uuidString) && entry.contains("\"event\":\"admissionEnded\"")
                && entry.contains(silent ? "\"reason\":\"keepaliveExpired\"" : "\"reason\":\"connectionLost\"")
        })
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func aSupersededConnectionDoesNotKeepTheRunnerAwake() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let activities = RunActivityCounter()
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root, activities: activities)
        defer { await closeAuditLogs(host) }
        let key = try shown.pairing.symmetricKey
        let identity = shown.id.uuidString
        let submission = UUID()
        try await HostLink.exchange(with: endpoint, key: key, identity: identity) { original in
            try await original.send(.operation(.monitorSubmission(submission, hold: UUID())))
            guard case .completed = try await original.receive() else { throw HostLinkError.unexpectedReply }
            try await HostLink.exchange(with: endpoint, key: key, identity: identity) { replacement in
                try await replacement.send(.operation(.monitorSubmission(submission, hold: UUID())))
                guard case .completed = try await replacement.receive() else { throw HostLinkError.unexpectedReply }
                #expect(activities.active == 1)
            }
            try await HostLink.within(.seconds(2)) { try await waitForObservation { activities.active == 0 } }
        }
        await host.management.shutDown()
    }

    @Test func directRunKeysKeepSelectorsAndOmitPrivateArguments() throws {
        func key(_ arguments: [String]) -> JobDurations.Job {
            RemoteOperation(repository: "checkout", name: "folder", directory: "Apps",
                            command: .xcode(.init(.test, arguments: arguments)), githubRepository: "Org/Project").durationKey
        }
        let options = ["--package=.", "--scheme=App", "--destination=platform=macOS"]
        let forwarded = ["-configuration", "Debug", "-testPlan", "Unit", "-destination", "platform=iOS Simulator"]
        let selected = key(options + ["--environment=TOKEN=secret", "--only-testing=Tests", "--"] + forwarded)
        #expect(selected == key(options + ["--"] + forwarded + ["-only-testing:Tests", "PASSWORD=secret"]))
        #expect(selected != key(options + ["--"] + forwarded + ["-skip-testing:Tests"]))
        #expect(selected != key(options + ["--only-testing=Tests", "--", "-testPlan", "Other"]))
        #expect(!String(decoding: try JSONEncoder().encode(selected), as: UTF8.self).contains("secret"))

        func workflow(_ path: String, event: String, sha: String, ref: String = "refs/heads/main") -> JobDurations.Job {
            let invocation = WorkflowInvocation(file: path, event: event, repository: "org/project", sha: sha,
                                                ref: ref, base: "main", definition: "", localWorkflows: [:], routingLabels: [])
            return RemoteOperation(repository: "checkout", name: "folder", directory: "", command: .workflow(invocation)).durationKey
        }
        let build = workflow("ci.yml", event: "push", sha: "a")
        #expect(build == workflow("ci.yml", event: "push", sha: "b", ref: "refs/pull/1/merge"))
        #expect(build != workflow("other/ci.yml", event: "push", sha: "a"))
        #expect(build != workflow("ci.yml", event: "pull_request", sha: "a"))
    }

    @Test func onlyCompletedSuccessfulExecutionsContributeToJobDurations() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = RunHistory(root: root)
        let client = HostPairing(id: UUID(), name: "Client", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        let key = operation.durationKey
        let coordinator = UUID(), peer = UUID()
        let start = Date.now.addingTimeInterval(-600)
        func run(_ index: Int, seconds: Double, runner: UUID? = nil, code: Int32 = 0, skipped: Bool = false, finished: Bool = true) {
            var run = HostRun(operation: operation, client: client)
            let end = start.addingTimeInterval(Double(index))
            run.startedAt = end.addingTimeInterval(-seconds)
            run.runnerID = runner
            history.begin(run)
            history.record(.operation(.exited(code, workflowSkipped: skipped)), for: run.id, measuring: (key, coordinator), at: end)
            if finished { history.record(.operation(.finished()), for: run.id) }
            else { history.interrupt(run.id) }
        }
        run(0, seconds: 100)
        run(1, seconds: 20)
        #expect(history.durations.estimates(for: key).seconds[coordinator] == 60)
        run(2, seconds: 10)
        run(3, seconds: 50)
        run(4, seconds: 30)
        run(5, seconds: 40)
        run(6, seconds: 200, code: 1)
        run(7, seconds: 200, skipped: true)
        run(8, seconds: 200, finished: false)
        run(9, seconds: 90, runner: peer)
        await history.flush()
        let file = root.appending(path: "JobDurations.json")
        let samples = try JSONDecoder().decode([JobDurations.Sample].self, from: Data(contentsOf: file))
        #expect(samples.count == 6)
        let restored = RunHistory(root: root).durations
        #expect(restored.estimates(for: key).seconds == [coordinator: 30, peer: 90])
        #expect(restored.estimates(at: Date.now.addingTimeInterval(30 * 86400)).ratios.isEmpty)
    }

    @Test func jobEstimatesUseSharedJobsAndKeepNewMacsInTheRotation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let coordinator = host.management.hostID
        let peer = PairedMac(pairing: HostPairing(id: UUID(), name: "Fast", key: Data()), hostID: UUID())
        let other = UUID()
        let durations = host.operations.history.durations
        let now = Date.now
        func job(_ name: String) -> JobDurations.Job {
            .direct(repository: name, directory: "", action: "test", options: [])
        }
        func add(_ name: String, _ mac: UUID, _ seconds: Double) {
            durations.record(.init(job: job(name), mac: mac, startedAt: now.addingTimeInterval(-seconds), exitedAt: now))
        }
        add("A", coordinator, 20)
        add("A", peer.id, 10)
        add("B", coordinator, 40)
        #expect(durations.estimates(for: job("B")).seconds[peer.id] == 20)
        add("B", peer.id, 5)
        add("C", coordinator, 30)
        add("C", peer.id, 30)
        add("D", coordinator, 60)
        add("D", other, 90)
        let old = now.addingTimeInterval(-31 * 86400)
        durations.record(.init(job: job("A"), mac: other, startedAt: old.addingTimeInterval(-500), exitedAt: old))
        let estimates = durations.estimates(for: job("B"))
        #expect(estimates.ratios == [coordinator: 1, peer.id: 0.5, other: 1.5])
        #expect(estimates.seconds == [coordinator: 40, peer.id: 5, other: 37.5])
        let unknown = durations.estimates(for: job("New"))
        #expect(unknown.seconds.isEmpty)
        #expect(RunnerRanking([coordinator, peer.id], estimates: unknown, jobsPerMac: [:]).orderedIndices == [1, 0])
        let newMac = UUID()
        #expect(RunnerRanking([newMac, peer.id], estimates: unknown, jobsPerMac: [:]).orderedIndices == [0, 1])
        #expect(RunnerRanking([peer.id, newMac], estimates: unknown, jobsPerMac: [:]).orderedIndices == [0, 1])
        let build = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let history = host.operations.history
        let id = history.begin(HostRun(operation: build, client: HostPairing(id: UUID(), name: "Client", key: Data())))
        #expect(host.operations.archiveOrder(peers: [peer], coordinator: coordinator)[0]?.id == peer.id)
        history.record(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: peer.name)), for: id, runnerID: peer.id)
        // Sharing the faster Mac ties its estimate with the coordinator. The next turn starts on the peer.
        #expect(host.operations.archiveOrder(peers: [peer], coordinator: coordinator)[0]?.id == peer.id)
        #expect(host.operations.archiveOrder(peers: [peer], coordinator: coordinator)[0] == nil)
        history.record(.operation(.exited(0)), for: id)
        #expect(host.jobsPerMac.isEmpty)
        history.record(.operation(.finished()), for: id)
        await host.operations.history.flush()
    }

    @Test func directMeasurementsSurviveAddingGitHubJobsAndReadingThemAgain() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "JobDurations.json")
        let mac = UUID()
        let now = Int(Date.now.timeIntervalSinceReferenceDate)
        let legacy = """
        [{"job":{"direct":{"repository":"App","directory":"","action":"build","options":[]}},
          "mac":"\(mac)","startedAt":\(now - 70),"exitedAt":\(now)}]
        """
        try Data(legacy.utf8).write(to: file)
        let durations = JobDurations(root: root)
        let direct = JobDurations.Job.direct(repository: "App", directory: "", action: "build", options: [])
        #expect(durations.estimates(for: direct).seconds == [mac: 70])
        let job = JobDurations.Job.github(route: .runner, repository: 1, workflow: ".github/workflows/ci.yml", name: "Build")
        let vm = JobDurations.Job.github(route: .publicVM, repository: 1, workflow: ".github/workflows/ci.yml", name: "Build")
        let end = Date(timeIntervalSinceReferenceDate: Double(now))
        let sample = JobDurations.Sample(job: job, mac: mac, startedAt: end.addingTimeInterval(-10), exitedAt: end)
        durations.record(sample)
        #expect(await durations.warning() == nil)
        let restored = JobDurations(root: root)
        restored.record(sample)
        restored.record(.init(job: vm, mac: mac, startedAt: end.addingTimeInterval(-20), exitedAt: end))
        #expect(await restored.warning() == nil)
        #expect(restored.estimates(for: direct).seconds == [mac: 70])
        #expect(restored.estimates(for: job).seconds == [mac: 10])
        #expect(restored.estimates(for: vm).seconds == [mac: 20])
        #expect(try JSONDecoder().decode([JobDurations.Sample].self, from: Data(contentsOf: file)).count == 3)
    }

    @Test func unreadableDurationsRemainIntactWhileNewRunsInformDispatch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "JobDurations.json")
        let unreadable = Data([0xff])
        try unreadable.write(to: file)
        let history = RunHistory(root: root)
        let job = JobDurations.Job.direct(repository: "App", directory: "", action: "build", options: [])
        let now = Date.now
        let mac = UUID()
        history.durations.record(.init(job: job, mac: mac, startedAt: now.addingTimeInterval(-70), exitedAt: now))
        #expect(await history.report().warning != nil)
        #expect(try Data(contentsOf: file) == unreadable)
        #expect(history.durations.estimates(for: job).seconds[mac] == 70)
    }

    @Test func aDurationWriteFailurePreservesTheRunAndItsMeasurement() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = RunHistory(root: root)
        try FileManager.default.createDirectory(at: root.appending(path: "JobDurations.json"), withIntermediateDirectories: true)
        let client = HostPairing(id: UUID(), name: "Client", key: Data())
        let coordinator = UUID(), runner = UUID()
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        var run = HostRun(operation: operation, client: client)
        run.startedAt = Date.now.addingTimeInterval(-60)
        let send = history.trackingDispatch(run, tracksQueue: true, measuring: (operation.durationKey, coordinator)) { _ in }
        try await send(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: "Peer")), runner)
        try await send(.operation(.exited(0)), nil)
        #expect(history.durations.estimates(for: operation.durationKey).seconds.isEmpty)
        try await send(.operation(.finished()), nil)
        let report = await history.report()
        #expect(report.warning != nil)
        #expect(report.runs.first?.state == .succeeded)
        #expect(history.durations.estimates(for: operation.durationKey).seconds[runner] != nil)
    }

    @Test func recoveryRetainsAnOlderSubmissionThatWasStillActive() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let now = Date.now
        var records = (0...200).map { index in
            HostRun(operation: operation, client: client, requestedAt: now.addingTimeInterval(-Double(index + 1)))
        }
        for index in 0..<200 {
            records[index].finishedAt = records[index].requestedAt
            records[index].state = .succeeded
        }
        let data = try JSONEncoder().encode(records)
        #expect(!String(decoding: data, as: UTF8.self).contains("\"runnerID\""))
        try data.write(to: root.appending(path: "RunHistory.json"))
        let report = await RunHistory(root: root).report()
        #expect(report.runs.count == 200)
        #expect(report.runs.last?.id == records.last?.id)
        #expect(report.runs.last?.state == .interrupted)
    }

    @Test func aLostFinalMessageLeavesTheTransferInterrupted() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let run = HostRun(operation: operation, client: client)
        let coordinator = managedMac(at: root)
        defer { await closeAuditLogs(coordinator) }
        let history = RunHistory(root: root, audit: SubmissionAudit(host: coordinator))
        let send = history.tracking(run) { reply in
            if case .operation(.finished) = reply { throw HostLinkError.timedOut }
        }
        try await send(.operation(.exited(0)))
        await #expect(throws: HostLinkError.timedOut) { try await send(.operation(.finished())) }
        history.interrupt(run.id)
        let recorded = try #require(await history.report().runs.first)
        #expect(recorded.state == .interrupted && recorded.exitCode == 0)
        guard case .audit(let page) = await coordinator.answerAudit(.list(.init(submissionID: run.id.submission.uuidString))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(page.events.first?.outcome == "interrupted")
        #expect(page.events.first?.details["stage"] == "results")
        #expect(page.events.contains { $0.event == "submission.exit" && $0.details["exitCode"] == "0" })
    }

    @Test func aRetriedSubmissionReplacesTheInterruptedTransferInHistory() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let submitted = Date.now.addingTimeInterval(-60)
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.test)),
                                        submission: .init(id: UUID(), requestedAt: submitted))
        let run = HostRun(operation: operation, client: client)
        let coordinator = managedMac(at: root)
        defer { await closeAuditLogs(coordinator) }
        let history = RunHistory(root: root, audit: SubmissionAudit(host: coordinator))
        let probe = history.trackingDispatch(run, tracksQueue: false) { _ in }
        try await probe(.operation(.busy), nil)
        #expect(await history.report().runs.isEmpty)
        history.begin(run)
        history.record(.operation(.unavailable("Unavailable")), for: run.id)
        let runnerID = UUID()
        let send = history.trackingDispatch(run, tracksQueue: true) { _ in }
        try await send(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: "A")), runnerID)
        #expect(await history.report().runs.first?.runnerID == runnerID)
        history.interrupt(run.id)
        history.begin(HostRun(operation: operation, client: client))
        history.record(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: "B")), for: run.id)
        history.record(.operation(.exited(0)), for: run.id)
        history.record(.operation(.finished()), for: run.id)
        var earlier = operation
        earlier.submission = .init(id: UUID(), requestedAt: submitted.addingTimeInterval(-30))
        history.begin(HostRun(operation: earlier, client: client))
        await history.flush()
        let report = await RunHistory(root: root).report()
        #expect(report.runs.map(\.state) == [.succeeded, .interrupted])
        #expect(report.runs.first?.runner == "B")
        #expect(report.runs.first?.runnerID == nil)
        #expect(report.runs.first?.requestedAt == submitted)
        let query = AuditQuery(actor: client.id.uuidString, submissionID: run.id.submission.uuidString)
        guard case .audit(let page) = await coordinator.answerAudit(.list(query)) else { throw HostLinkError.unexpectedReply }
        let trace = AuditTrace(events: page.events.reversed(), gaps: page.coverage.gaps)
        #expect(trace.attempts.count == 3 && trace.summary.outcome == "succeeded")
        var tied = trace.events
        for index in tied.indices { tied[index].occurredAt = submitted }
        #expect(AuditTrace(events: tied.reversed(), gaps: []).summary.outcome == "succeeded")
        var reused = trace.events
        for index in reused.indices { reused[index].details["attempt"] = "1" }
        let interruption = try #require(reused.firstIndex { $0.outcome == "interrupted" })
        reused[interruption].details["sequence"] = nil
        #expect(AuditTrace(events: reused, gaps: []).summary.outcome == "succeeded")
        var reset = trace.events.filter { $0.details["attempt"] != "1" }
        for index in reset.indices where reset[index].details["attempt"] == "3" {
            reset[index].details["attempt"] = "1"
            reset[index].details["historyStartedAt"] = String(Date.now.addingTimeInterval(10).timeIntervalSince1970)
        }
        #expect(AuditTrace(events: reset.reversed(), gaps: []).summary.outcome == "succeeded")
        #expect(trace.events.filter { $0.event == "submission.finished" }.map(\.outcome) == ["failed", "interrupted", "succeeded"])
    }

    @Test func aFailedAcceptanceReplyLeavesTheHeldSubmissionRetryable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))
        let occupied = Task { try await worker.pool.withSlot { try await Task.sleep(for: .seconds(60)) } }
        defer { occupied.cancel() }
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 1 }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = UUID()
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                        submission: submission, submissionHold: token)
        let failedSend = HostLinkError.unreachable("Could not send acceptance.")
        try await HostLink.exchange(with: endpoint, key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { link in
            try await link.send(.operation(.monitorSubmission(submission.id, hold: token)))
            guard case .completed = try await link.receive() else { throw HostLinkError.unexpectedReply }
            try await host.pool.withSlot {
                try await host.dispatch(operation, from: shown.id, includingManagedMacs: true, allowRuntimeDownload: false,
                    next: { throw HostLinkError.unexpectedReply }, reply: { answer in
                        if case .operation(.dispatching) = answer { return }
                        guard case .operation(.busy) = answer else { throw HostLinkError.unexpectedReply }
                    })
                let directory = await host.pool.directory
                let waiters = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("waiter-") }
                try #require(waiters.count == 1)
                occupied.cancel()
                _ = await occupied.result
                for attempt in 0..<2 {
                    try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
                    await #expect(throws: failedSend) {
                        try await host.dispatch(operation, from: shown.id, includingManagedMacs: true, allowRuntimeDownload: false,
                        next: { throw HostLinkError.unexpectedReply }, reply: { answer in
                            if case .operation(.dispatching) = answer { return }
                            guard case .operation(.accepted) = answer else { throw HostLinkError.unexpectedReply }
                            if attempt == 0 {
                                try await host.dispatch(operation, from: shown.id, includingManagedMacs: false, allowRuntimeDownload: false,
                                    next: { throw HostLinkError.unexpectedReply }, reply: { answer in
                                        guard case .operation(.dispatchInProgress) = answer else { throw HostLinkError.unexpectedReply }
                                    })
                            }
                            throw failedSend
                        })
                    }
                    let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("waiter-") }
                    #expect(remaining == waiters)
                    let queued = await host.operations.history.report().runs
                    #expect(queued.map(\.state) == [.queued])
                    #expect(queued.first?.runnerID == nil)
                }
            }
        }
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func anUnavailableLocalCheckoutDoesNotBlockOtherSubmissions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, storage, shown, endpoint, _) = try await hostAndCheckout(at: root)
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer {
            await host.management.shutDown(); await host.managedMacs.shutDown()
            await worker.management.shutDown(); await closeAuditLogs(host, worker)
        }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let (_, server) = try await pairedRunner(worker, for: host, state: .full)
        defer { server.cancel() }
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: .now)
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                        submission: submission, submissionHold: token)
        var occupied = try await host.pool.reserveAvailableSlot()
        try #require(occupied != nil)
        guard case .busy = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        let next = try await host.pool.enqueue(requestedAt: submission.requestedAt.addingTimeInterval(1))
        defer { try? next.withdraw() }
        try Data("not a directory".utf8).write(to: storage.workDirectory.appending(path: "Remote"))
        occupied = nil
        guard case .busy = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        #expect((try await host.pool.status())?.waitingJobCount == 1)
        let slot = try #require(try await host.pool.reserve(next))
        try await slot.withDescriptor { _ in }
    }

    @Test func aPauseBeforeAcceptanceKeepsTheOriginalWaiterAndItsTimeline() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await host.management.shutDown(); await closeAuditLogs(host) }
        let logs = host.installation.logsDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: .now)
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "",
                                        command: .xcode(.init(.build, arguments: ["--destination=generic/platform=iOS Simulator"])),
                                        submission: submission, submissionHold: token)
        var occupied = try await host.pool.reserveAvailableSlot()
        try #require(occupied != nil)
        guard case .busy = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        let directory = host.pool.directory
        let original = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first { $0.hasPrefix("waiter-") })
        let younger = try await host.pool.enqueue(requestedAt: submission.requestedAt)
        defer { try? younger.withdraw() }
        occupied = nil
        let attempted = Mutex(false)
        try await host.dispatch(operation, from: shown.id, includingManagedMacs: true, allowRuntimeDownload: false,
            next: { throw HostLinkError.unexpectedReply }, reply: { answer in
                if case .operation(.dispatching) = answer { return }
                if case .operation(.busy) = answer { return }
                guard case .operation(.accepted) = answer else { throw HostLinkError.unexpectedReply }
                attempted.withLock { $0 = true }
                #expect(FileManager.default.fileExists(atPath: directory.appending(path: "claimed-" + original).path))
                try Data("keep".utf8).write(to: directory.appending(path: "retained-" + original))
                await host.setWorkloadPaused(true, workload: .simulator)
                throw HostAvailability.busy
            })
        #expect(attempted.withLock { $0 })
        #expect(host.pauseError != nil)
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "claimed-" + original).path))
        try FileManager.default.removeItem(at: directory.appending(path: "retained-" + original))
        host.setWorkloadPaused(true, workload: .simulator)
        #expect(host.pauseError == nil)
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "retained-" + original).path))
        #expect((try await host.pool.status())?.waitingJobCount == 2)
        #expect((try await host.pool.status())?.activeJobCount == 0)
        host.setWorkloadPaused(false, workload: .simulator)
        #expect(try await host.pool.reserve(younger) == nil)
        guard case .accepted = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        await host.operations.timeline.flush()
        let log = logs.appending(path: "github-job-timeline.jsonl")
        let entries = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").filter { $0.contains(submission.id.uuidString) }
        #expect(entries.filter { $0.contains("\"event\":\"admissionQueued\"") }.count == 1)
        #expect(!entries.contains { $0.contains("\"event\":\"admissionEnded\"") && $0.contains("runnerUnavailable") })
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "claimed-" + original).path))
    }

    @Test(arguments: [RunnerWorkload.simulator, .macOS])
    func independentlyPausedQueuesKeepPairedSubmissionsWaiting(workload: RunnerWorkload) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let physicalPool = root.appending(path: "SharedPool")
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: physicalPool, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: installation.poolDirectory, withDestinationURL: physicalPool)
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer {
            await host.management.shutDown()
            await closeAuditLogs(host)
        }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 1))
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let destination = workload == .simulator ? "generic/platform=iOS Simulator" : "platform=macOS"
        let invocation = XcodeInvocation(.build, arguments: ["--destination=\(destination)"])
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(invocation),
                                        submission: submission, submissionHold: token)
        host.setWorkloadPaused(true, workload: workload)
        _ = await host.readRunnerSlots()
        let changed = Mutex(false)
        withObservationTracking { _ = host.runnerSlots } onChange: { changed.withLock { $0 = true } }
        guard case .busy = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        #expect(changed.withLock { $0 })
        let pool = workload.pool(in: host.pool)
        let status = try #require(try await pool.status())
        #expect(status.waitingJobCount == 1 && status.activeJobCount == 0 && status.admissionWaitingJobCount == 0)
        #expect((await host.readRunnerSlots()).waiting == 1)
        let laterHold = RemoteOperationClient.SubmissionHold()
        defer { laterHold.close() }
        let later = RemoteOperation.Submission(id: UUID(), requestedAt: submission.requestedAt.addingTimeInterval(1))
        let laterToken = try await laterHold.connect(later.id, to: shown, at: endpoint)
        let younger = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(invocation),
                                      submission: later, submissionHold: laterToken)
        guard case .busy = try await admission(younger, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        #expect((try await pool.status())?.waitingJobCount == 2)
        #expect((await host.readRunnerSlots()).waiting == 2)
        let other: RunnerWorkload = workload == .simulator ? .macOS : .simulator
        let free = try #require(try await other.pool(in: host.pool).reserveAvailableSlot())
        try await free.withDescriptor { _ in }
        // A reader opening the physical path still uses the writer's host root for the older paused waiter.
        let physical = workload.pool(in: HostExecutionPool(directory: physicalPool))
        let local = try await physical.enqueue(requestedAt: submission.requestedAt.addingTimeInterval(1))
        defer { try? local.withdraw() }
        let step = try #require(try await physical.reserve(local))
        try await step.withDescriptor { _ in }
        host.setPaused(true)
        host.setWorkloadPaused(false, workload: workload)
        guard case .busy = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        host.setPaused(false)
        #expect((try await pool.status())?.activeJobCount == 0)
        guard case .busy = try await admission(younger, on: shown, at: endpoint) else {
            Issue.record("A younger held submission overtook the older one after resume.")
            return
        }
        guard case .accepted = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
    }

    enum QueuedAction: CaseIterable { case resume, restartWorker, cancel, restartCoordinator, jobDefaultsDuringUpdate, anotherRunnerBecomesAvailable }

    @Test(arguments: QueuedAction.allCases)
    func aPausedRunnerKeepsTheSubmissionQueuedWithoutTakingASlot(action: QueuedAction) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        if action == .resume {
            // Moving Pool leaves the host's pause record next to the link.
            let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
            let directory = root.appending(path: "SharedPool")
            try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: installation.poolDirectory, withDestinationURL: directory)
        }
        let activities = RunActivityCounter()
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root, activities: activities)
        var worker: HostSettingsModel?
        var alternateID: UUID?
        var handoff: FileHandle?
        let updateID = UUID()
        defer { try? handoff?.close() }
        defer {
            await host.managedMacs.shutDown()
            await host.management.shutDown()
            if let worker {
                await worker.management.shutDown()
                await closeAuditLogs(worker)
            }
            await closeAuditLogs(host)
        }
        if action == .restartWorker || action == .jobDefaultsDuringUpdate {
            // Only this managed runner can take the job. Its reply must keep the client queued.
            try await host.pool.configureHosted(.init(maximumConcurrentJobs: 0))
            let mac = managedMac(named: "Worker", at: root.appending(path: "Worker"), operationTool: try operationTool(at: root))
            worker = mac
            mac.storageDidBecomeAvailable(try mac.installation.initializeStorage())
            let paired = try await pair(host.managedMacs, with: mac.management)
            try await waitForObservation { mac.management.managementPort != nil }
            await host.managedMacs.checkStatus(of: paired.id, at: try local(mac.management.managementPort))
        }
        let runner = worker ?? host
        try await runner.pool.configure(maximumConcurrentJobs: 1)
        runner.setPaused(true)
        let executionLog = root.appending(path: "executions")
        let tool = root.appending(path: "xcode-runner")
        let script = try String(contentsOf: tool, encoding: .utf8)
        try script.replacingOccurrences(of: "#!/bin/bash\n", with: "#!/bin/bash\nprintf 'start\\n' >> \"\(executionLog.path)\"\n")
            .write(to: tool, atomically: false, encoding: .utf8)
        if action == .jobDefaultsDuringUpdate {
            try await host.saveJobOptions(.init([.environment: [.init(name: "LANG", value: "fr")]]))
            try runner.installation.pauseForUpdate(updateID)
            try runner.refreshPause()
            try Data(("A" + updateID.uuidString).utf8).write(to: runner.installation.updateHandoffLock)
            handoff = try FileHandle(forUpdating: runner.installation.updateHandoffLock)
            #expect(flock(try #require(handoff).fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        }
        let checkout = try await Checkout.containing(directory)
        let id = UUID()
        let clock = ManualClock()
        let address = Mutex(endpoint)
        let launching = Mutex(action == .restartCoordinator)
        let waiting = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { waiting.continuation.finish() }
            return try await HostLink.$clock.withValue(clock) {
                try await RemoteOperationClient.run(
                    ["build"], in: checkout, host: shown, outputDirectory: root.appending(path: "Output"),
                    endpoint: { _ in
                        let first = launching.withLock { value in
                            defer { value = false }
                            return value
                        }
                        if first {
                            throw HostLinkError.unreachable("The coordinator is starting.")
                        }
                        return address.withLock { $0 }
                    }, submissionID: id, progress: { progress in
                        if progress == RemoteOperationProgress.Stage.waitingForSlot.message { waiting.continuation.yield() }
                    }
                ) { _ in }
            }
        }
        defer { task.cancel() }
        if action == .restartCoordinator {
            try await clock.waitForTimer(after: .seconds(1))
            clock.advance(by: .seconds(1))
        }
        var events = waiting.stream.makeAsyncIterator()
        guard await events.next() != nil else {
            Issue.record("The paused runner finished the submission instead of queuing it: \(await task.result)")
            return
        }
        try await clock.waitForTimer(after: .seconds(1))
        let queued = await host.operations.history.report().runs
        #expect(queued.map(\.state) == [.queued])
        #expect(queued.first?.id.submission == id)
        let status = try #require(try await runner.pool.status())
        #expect(status.activeJobCount == 0 && status.waitingJobCount == (action == .jobDefaultsDuringUpdate ? 0 : 1))
        #expect((await runner.readRunnerSlots()).waiting == (action == .jobDefaultsDuringUpdate ? 0 : 1))
        let first = try #require(queued.first)
        if action == .resume {
            // A command using --pool-directory can open the same pool by its physical path.
            let pool = HostExecutionPool(directory: runner.pool.directory)
            let step = try await pool.enqueue(requestedAt: first.requestedAt.addingTimeInterval(1))
            defer { try? step.withdraw() }
            let local = try await pool.enqueue(requestedAt: first.requestedAt.addingTimeInterval(2))
            defer { try? local.withdraw() }
            #expect(try await pool.reserve(local) == nil)
            let slot = try #require(try await pool.reserve(step))
            #expect(try await pool.reserve(local) == nil)
            try await slot.withDescriptor { _ in }
            // Resume republishes the same older ticket before the next client retry.
            runner.setPaused(false)
            #expect(try await pool.reserve(local) == nil)
        }
        if action == .cancel {
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            try await waitForObservation { activities.active == 0 }
            #expect(host.operations.history.unfinishedRuns.isEmpty)
            #expect((await runner.readRunnerSlots()).waiting == 0)
            #expect(try await runner.pool.status()?.waitingJobCount == 0)
            #expect(!FileManager.default.fileExists(atPath: executionLog.path))
        } else {
            if action == .anotherRunnerBecomesAvailable {
                let available = managedMac(named: "Worker", at: root.appending(path: "Worker"), operationTool: tool)
                worker = available
                available.storageDidBecomeAvailable(try available.installation.initializeStorage())
                available.hostState = .running
                try await available.pool.configure(maximumConcurrentJobs: 1)
                let paired = try await pair(host.managedMacs, with: available.management)
                alternateID = paired.id
                try await waitForObservation { available.management.managementPort != nil }
                await host.managedMacs.checkStatus(of: paired.id, at: try local(available.management.managementPort))
            }
            if action == .restartCoordinator {
                await host.management.shutDown()
                try await waitForObservation { activities.active == 0 }
                host.management.start()
                try await waitForObservation { host.management.ports[shown.id] != nil }
                let restarted = try local(host.management.ports[shown.id])
                address.withLock { $0 = restarted }
            }
            if action == .jobDefaultsDuringUpdate {
                try handoff?.close()
                handoff = nil
                try runner.installation.finishUpdate(updateID)
                try runner.refreshPause()
            }
            if action == .restartWorker, let worker {
                let paired = try #require(host.managedMacs.nativeMacs.first)
                await worker.management.shutDown()
                worker.management.start()
                try await waitForObservation { worker.management.managementPort != nil }
                await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))
            }
            if action != .anotherRunnerBecomesAvailable { runner.setPaused(false) }
            // A restart can close the monitor either before or after the first retry.
            let retries = Task {
                while !Task.isCancelled {
                    try await clock.waitForTimer(after: .seconds(1))
                    clock.advance(by: .seconds(1))
                }
            }
            defer { retries.cancel() }
            #expect(try await task.value == 3)
            let runs = await host.operations.history.report().runs
            #expect(runs.map(\.id) == queued.map(\.id))
            #expect(runs.first?.requestedAt == queued.first?.requestedAt)
            #expect(try String(contentsOf: executionLog, encoding: .utf8).split(separator: "\n").count == 1)
            if action == .anotherRunnerBecomesAvailable { #expect(runs.first?.runnerID == alternateID) }
            if action == .jobDefaultsDuringUpdate { #expect(runner.jobOptions == host.jobOptions?.enabledEntries) }
        }
    }

    @Test func aRestartedCoordinatorCanRenewAnUnrecognizedHoldWhilePreparingStorage() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, storage, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer {
            await host.management.shutDown()
            await closeAuditLogs(host)
        }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        host.setPaused(true)
        // Discovery can reach the new listener before the old monitor observes a disconnect.
        let (old, previous) = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            guard case .operation(.monitorSubmission) = request else { throw HostLinkError.unexpectedReply }
            try await reply(.completed)
            while case .operation(.keepalive) = try await next() {}
        }
        defer { old.cancel() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let token = try await hold.connect(submission.id, to: shown, at: previous)
        var job = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)),
                                  submission: submission, submissionHold: token)
        let failure = await #expect(throws: HostAvailability.self) {
            try await RemoteOperationClient.exchange(.dispatch(job, allowRuntimeDownload: false), with: shown, at: endpoint, hold: hold) { _, _ in }
        }
        guard case .retryDispatch? = failure else {
            Issue.record("A stale hold must reconnect before dispatch.")
            return
        }
        try #require(hold.canRetryDispatch(for: RemoteOperation.keepaliveTimeout))
        job.submissionHold = try await hold.connect(submission.id, to: shown, at: endpoint)
        #expect(job.submissionHold != token)
        host.operations.storage = nil
        host.hostState = .waitingForStorage
        let invalid = RemoteOperationClient.SubmissionHold()
        defer { invalid.close() }
        let probe = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let other = try await invalid.connect(probe.id, to: shown, at: endpoint)
        let missing = root.appending(path: "Missing.app/Contents/Developer")
        let build = XcodeInvocation(.test, arguments: ["--developer-directory=" + missing.path])
        let incompatible = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(build),
                                           submission: probe, submissionHold: other)
        guard case .unavailable = try await admission(incompatible, on: shown, at: endpoint) else {
            Issue.record("Waiting for storage cannot make the requested Xcode available.")
            return
        }
        for state in [HostState.waitingForStorage, .preparingStorage, .stillPreparingStorage] {
            host.hostState = state
            guard case .dispatchInProgress = try await admission(job, on: shown, at: endpoint) else {
                Issue.record("The coordinator rejected a queued job before its storage was ready: \(state).")
                return
            }
        }
        host.storageDidBecomeAvailable(storage)
        host.hostState = .running
        guard case .busy = try await admission(job, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        #expect(try await host.pool.status()?.waitingJobCount == 1)
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        host.hostState = .waitingForStorage
        guard case .unavailable(let reason) = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("A disabled queue cannot become eligible by waiting for storage.")
            return
        }
        #expect(reason.contains("no slots enabled"))
    }

    @Test func aCoordinatorCanForwardWhileItsOwnStorageIsPreparing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        let worker = managedMac(named: "Worker", at: root.appending(path: "Worker"), operationTool: try operationTool(at: root))
        defer {
            await worker.management.shutDown()
            await host.managedMacs.shutDown()
            await host.management.shutDown()
            await closeAuditLogs(host, worker)
        }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        let paired = try await pair(host.managedMacs, with: worker.management)
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let job = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)),
                                  submission: submission, submissionHold: token)
        // The coordinator knows its pairing before Bonjour rediscovers the worker.
        #expect(host.managedMacs.nativeStatus(of: paired.id) == .checking)
        guard case .dispatchInProgress = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("The submission ended before discovery finished.")
            return
        }
        // Discovery may find a service that stops before the first settings read.
        let (transient, firstEndpoint) = try await listener(key: paired.pairing.symmetricKey, identity: paired.id.uuidString) { _, _, _ in
            throw CancellationError()
        }
        defer { transient.cancel() }
        await host.managedMacs.checkStatus(of: paired.id, at: firstEndpoint)
        guard case .dispatchInProgress = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("The first failed settings read must not abandon a held submission.")
            return
        }
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))
        host.hostState = .stopping
        guard case .dispatchInProgress = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("Shutdown must not accept a checkout.")
            return
        }
        host.hostState = .preparingStorage
        host.operations.storage = nil
        worker.hostState = .waitingForStorage
        guard case .dispatchInProgress = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("Waiting for the worker to start must not reset the reconnect deadline.")
            return
        }
        worker.hostState = .running
        guard case .accepted(_, _, "Worker") = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("Storage preparation on the coordinator blocked a healthy worker.")
            return
        }
    }

    @Test func aClientReleasesItsWaiterWhenDiscoveryKeepsFailing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clientActivity = RunActivityCounter()
        let coordinatorActivity = RunActivityCounter()
        let clock = ManualClock()
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root, activities: coordinatorActivity)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let checkout = try await Checkout.containing(directory)
        let initial = ManualClock()
        await HostLink.$clock.withValue(initial) {
            let error = await #expect(throws: RemoteOperationFailure.self) {
                try await RemoteOperationClient.run(
                    ["build"], in: checkout, host: shown, outputDirectory: root.appending(path: "Output"),
                    endpoint: { _ in
                        initial.advance(by: .seconds(2))
                        return endpoint
                    }, dispatchRetryTimeout: .milliseconds(1500)
                ) { _ in }
            }
            #expect(error?.localizedDescription == "Could not reach a runner to continue waiting for an execution slot.")
        }
        let attempts = Mutex(0)
        let lookups = Mutex(0)
        @Sendable func submit(failingWith failure: HostLinkError) async throws -> Int32 {
            try await RemoteOperationClient.run(
                ["build"], in: checkout, host: shown, outputDirectory: root.appending(path: "Output"),
                endpoint: { _ in
                    #expect(clientActivity.active == 1)
                    lookups.withLock { $0 += 1 }
                    if try await host.pool.status()?.waitingJobCount == 1 {
                        #expect(coordinatorActivity.active == 1)
                        let lookup = attempts.withLock { $0 += 1; return $0 }
                        if lookup == 2 { try await clock.sleep(for: .seconds(10)) }
                        throw failure
                    }
                    return endpoint
                }, dispatchRetryTimeout: .milliseconds(1500), beginActivity: clientActivity.begin
            ) { _ in }
        }
        @Sendable func advanceRetry() async throws {
            try await clock.waitForTimer(after: .seconds(1))
            clock.advance(by: .seconds(1))
        }
        try await host.pool.withSlot {
            try await HostLink.$clock.withValue(clock) {
                async let unreachable = #expect(throws: RemoteOperationFailure.self) {
                    try await submit(failingWith: .unreachable("The endpoint is unavailable."))
                }
                try await advanceRetry()
                try await clock.waitForTimer(after: .milliseconds(1500))
                try await advanceRetry()
                // The second discovery is still browsing when the original retry window closes.
                try await clock.waitForTimer(after: .seconds(10))
                clock.advance(by: .milliseconds(500))
                try await waitForObservation { coordinatorActivity.active == 0 && clientActivity.active == 0 }
                #expect(try await host.pool.status()?.waitingJobCount == 0)
                let error = await unreachable
                #expect(error?.localizedDescription == "Could not reach a runner to continue waiting for an execution slot.")
                #expect(attempts.withLock { $0 } == 2)
                #expect(lookups.withLock { $0 } == 3)
                #expect(clientActivity.started == 1 && clientActivity.active == 0)

                async let denied = #expect(throws: HostLinkError.localNetworkDenied) {
                    try await submit(failingWith: .localNetworkDenied)
                }
                try await advanceRetry()
                _ = await denied
                try await waitForObservation { coordinatorActivity.active == 0 }
                #expect(try await host.pool.status()?.waitingJobCount == 0)
            }
        }
        await host.management.shutDown()
    }

    @Test func aRunnerCanFinishAfterItsAcceptanceOutlivesTheHold() async throws {
        let pairing = HostPairing(id: UUID(), name: "Worker", key: Data(repeating: 1, count: 32))
        let mac = PairedMac(pairing: pairing, hostID: UUID())
        let (server, endpoint) = try await listener(key: pairing.symmetricKey, identity: pairing.id.uuidString) { request, reply, next in
            switch request {
            case .operation(.monitorSubmission):
                try await reply(.completed)
                while case .operation(.keepalive) = try await next() {}
            case .operation(.startIfAvailable):
                try await reply(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: "Worker")))
                guard case .operation(.filesEnd) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.operation(.finished()))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.cancel() }
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = try await hold.connect(submission.id, to: mac, at: endpoint)
        let job = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)),
                                  submission: submission, submissionHold: token)
        try await RemoteOperationClient.exchange(.startIfAvailable(job, allowRuntimeDownload: false), with: mac, at: endpoint,
                                                 hold: hold, admissionReply: { confirmed in
            if confirmed { hold.close() }
        }) { _, link in
            try await link.send(.operation(.filesEnd))
            guard case .operation(.finished) = try await link.receive() else { throw HostLinkError.unexpectedReply }
        }
    }

    enum SelectionResult: CaseIterable, Sendable { case busy, priorCoordinator, replyLost, replyStalled, dispatchLost, holdLost, dispatchInProgress }

    @Test(arguments: SelectionResult.allCases)
    func dispatchAndHoldFailuresDuringRunnerSelection(result expected: SelectionResult) async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        let mac = PairedMac(pairing: pairing, hostID: UUID())
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let selecting = AsyncStream<Void>.makeStream()
        let handshakes = Mutex(0)
        let retryWindow = Duration.seconds(2)
        let clock = ManualClock { clock, deadline in
            guard deadline == clock.now + retryWindow else { return }
            // Cancellation can run this handler before the caller of cancel() continues.
            if expected != .holdLost { clock.advance(by: retryWindow + .seconds(1)) }
            selecting.continuation.finish()
        }
        let (server, endpoint) = try await listener(key: pairing.symmetricKey, identity: pairing.id.uuidString) { request, reply, next in
            switch request {
            case .operation(.monitorSubmission):
                if expected == .busy {
                    let count = handshakes.withLock { count in
                        count += 1
                        return count
                    }
                    if count == 1 { throw CancellationError() }
                }
                try await reply(.completed)
                if expected == .holdLost {
                    for await _ in selecting.stream {}
                    try await reply(.refused("The hold expired."))
                } else {
                    // Like a coordinator, keep the hold for as long as the test takes.
                    while case .operation(.keepalive) = try await next() {}
                }
            case .operation(.dispatch):
                switch expected {
                case .replyLost: throw CancellationError()
                case .replyStalled:
                    clock.advance(by: retryWindow)
                    do { _ = try await HostLink.within(HostLink.requestTimeout, next) }
                    catch HostLinkError.timedOut {
                        Issue.record("The dispatch connection remained open past the retry deadline.")
                    }
                case .holdLost:
                    try await reply(.operation(.dispatching(repositoryID: 101)))
                    _ = try await next()
                case .busy, .priorCoordinator, .dispatchLost, .dispatchInProgress:
                    try await reply(.operation(.dispatching(repositoryID: expected == .priorCoordinator ? nil : 101)))
                    for await _ in selecting.stream {}
                    try Task.checkCancellation()
                    if expected == .dispatchLost { throw CancellationError() }
                    try await reply(.operation(expected == .dispatchInProgress ? .dispatchInProgress : .busy))
                }
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.cancel() }
        let selection = RepositoryEnvironmentSelection(commandLine: "owner/Project")
        let hold = RemoteOperationClient.SubmissionHold(repositoryEnvironment: selection)
        defer { hold.close() }
        try await HostLink.$clock.withValue(clock) {
            if expected == .busy {
                let failure = await #expect(throws: HostLinkError.self) {
                    try await hold.connect(submission.id, to: mac, at: endpoint, retryTimeout: retryWindow)
                }
                #expect(failure?.isConnectionFailure == true)
            }
            let token = try await hold.connect(submission.id, to: mac, at: endpoint, retryTimeout: retryWindow)
            let job = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                      submission: submission, submissionHold: token, githubRepository: selection.name,
                                      repositoryEnvironment: selection)
            try #require(hold.canRetryDispatch(for: retryWindow))
            try await clock.waitForTimer(after: retryWindow)
            let result = await #expect(throws: HostAvailability.self) {
                try await RemoteOperationClient.exchange(.dispatch(job, allowRuntimeDownload: false), with: mac, at: endpoint, hold: hold) { _, _ in }
            }
            if ![.priorCoordinator, .replyLost, .replyStalled].contains(expected) { #expect(hold.repositoryEnvironment?.id == 101) }
            switch expected {
            case .replyStalled:
                #expect(throws: RemoteOperationFailure.self) { try hold.check() }
            case .priorCoordinator, .replyLost:
                if expected == .priorCoordinator {
                    guard case .busy? = result else { throw HostLinkError.unexpectedReply }
                } else {
                    guard case .retryDispatch? = result else { throw HostLinkError.unexpectedReply }
                }
                try hold.prepareForConnection(retryTimeout: retryWindow)
                await hold.disconnectMonitor()
                #expect(throws: RemoteOperationFailure.self) {
                    try hold.prepareForConnection(retryTimeout: retryWindow)
                }
            case .holdLost:
                guard case .unavailable("The hold expired.")? = result else { throw HostLinkError.unexpectedReply }
            case .dispatchLost, .dispatchInProgress:
                try hold.check()
                guard case .retryDispatch? = result else { throw HostLinkError.unexpectedReply }
                // An acknowledged selection can take longer than the reconnect window.
                // A deferral due to ongoing startup must still share the original deadline.
                #expect(hold.canRetryDispatch(for: retryWindow) == (expected == .dispatchLost))
            case .busy:
                try hold.check()
                guard case .busy? = result else { throw HostLinkError.unexpectedReply }
                #expect(handshakes.withLock { $0 } == 2)
                // A long pause ends with a new coordinator and a fresh reconnect window.
                clock.advance(by: RemoteOperation.keepaliveTimeout)
                await hold.disconnectMonitor()
                try #require(hold.canRetryDispatch(for: retryWindow))
                let renewed = try await hold.connect(submission.id, to: mac, at: endpoint, retryTimeout: retryWindow)
                #expect(renewed != token && hold.canWaitForRepositoryContext)
                #expect(hold.repositoryEnvironment?.id == 101)
            }
        }
    }

    func admission(_ operation: RemoteOperation, on coordinator: PairedMac, at endpoint: NWEndpoint,
                   allowRuntimeDownload: Bool = false) async throws -> RemoteOperationEvent {
        try await HostLink.exchange(with: endpoint, key: coordinator.pairing.symmetricKey, identity: coordinator.id.uuidString) { link in
            let request: RemoteOperationRequest = operation.workflow == nil
                ? .dispatch(operation, allowRuntimeDownload: allowRuntimeDownload) : .workflow(operation, dispatch: true)
            try await link.send(.operation(request))
            let first = try await link.receive()
            if case .operation(.dispatchInProgress) = first { return .dispatchInProgress }
            guard case .operation(.dispatching) = first,
                  case .operation(let event) = try await link.receive() else { throw HostLinkError.unexpectedReply }
            return event
        }
    }

    func recordBuilds(_ operation: RemoteOperation, on host: HostSettingsModel, fasterRunner: UUID) {
        let now = Date.now
        for (mac, seconds) in [(host.management.hostID, 190.0), (fasterRunner, 72.0)] {
            host.operations.history.durations.record(.init(job: operation.durationKey, mac: mac,
                                                           startedAt: now.addingTimeInterval(-seconds), exitedAt: now))
        }
    }

    enum FastRunner: Sendable {
        case disconnected, missingRuntime, unavailable, dispatchInProgress, full
    }

    private func pairedRunner(_ worker: HostSettingsModel, for host: HostSettingsModel, state: FastRunner,
                              didRequest: @escaping @MainActor @Sendable () -> Void = {}) async throws -> (PairedMac, Task<Void, any Error>) {
        worker.hostState = .running
        let mac = try await pair(host.managedMacs, with: worker.management)
        let runner = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read): try await reply(await worker.answer(.read))
            case .operation(.monitorSubmission):
                try await reply(.completed)
                while case .operation(.keepalive) = try await next() {}
            case .operation(.startIfAvailable), .operation(.workflow(_, dispatch: false)):
                await didRequest()
                switch state {
                case .disconnected: throw CancellationError()
                case .missingRuntime: try await reply(.operation(.needsRuntimeDownload))
                case .unavailable: try await reply(.operation(.unavailable("Xcode unavailable")))
                case .dispatchInProgress: try await reply(.operation(.dispatchInProgress))
                case .full: try await reply(.operation(.busy))
                }
            default: throw HostLinkError.unexpectedReply
            }
        }
        await host.managedMacs.checkStatus(of: mac.id, at: runner.endpoint)
        return (mac, runner.task)
    }

    @Test(arguments: [false, true])
    func aShutdownDuringSelectionDefersTheHeldSubmission(workflow: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer {
            await worker.management.shutDown()
            await host.managedMacs.shutDown()
            await host.management.shutDown()
            await closeAuditLogs(host, worker)
        }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        let (_, runner) = try await pairedRunner(worker, for: host, state: .unavailable) { host.hostState = .stopping }
        defer { runner.cancel() }
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        var command = RemoteOperation.Command.xcode(.init(.build))
        if workflow {
            // This workflow needs no repository environment, even while the coordinator is starting.
            host.hostState = .waitingForStorage
            host.operations.storage = nil
            command = .workflow(.init(file: "ci.yml", event: "push", repository: "owner/app", sha: "a", ref: "main",
                                      base: "main", definition: "", localWorkflows: [:], routingLabels: []))
        }
        let job = RemoteOperation(repository: "App", name: "App", directory: "", command: command,
                                  submission: submission, submissionHold: token, githubRepository: "owner/app")
        guard case .dispatchInProgress = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("The coordinator rejected a submission during shutdown.")
            return
        }
        #expect(host.hostState == .stopping)
    }

    @Test(arguments: [FastRunner.disconnected, .missingRuntime, .unavailable, .dispatchInProgress])
    func dispatchTriesTheNextMacWhenTheFirstCannotStart(_ state: FastRunner) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(worker) }
        let requested = Mutex(false)
        let (mac, runner) = try await pairedRunner(worker, for: host, state: state) { requested.withLock { $0 = true } }
        defer { runner.cancel() }
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                        submission: .init(id: UUID(), requestedAt: .now))
        recordBuilds(operation, on: host, fasterRunner: mac.id)
        let result = try await admission(operation, on: shown, at: endpoint)
        #expect(requested.withLock { $0 })
        guard case .accepted(_, _, "Managed") = result else {
            Issue.record("Expected immediate admission, got \(result)")
            return
        }
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func downloadProbesPreserveAPausedSimulatorWaiter() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let (host, _, shown, endpoint, _) = try await HostLink.$clock.withValue(clock) {
            try await hostAndCheckout(at: root, operationKeepaliveTimeout: PairedMacs.statusInterval * 2)
        }
        defer {
            await host.management.shutDown()
            await closeAuditLogs(host)
        }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        host.setPaused(true)
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        // An absent runtime can be considered for a download but a paused Mac must not start it.
        let arguments = ["--simulator-runtime=com.apple.CoreSimulator.SimRuntime.iOS-99-0",
                         "--simulator-device-type=com.apple.CoreSimulator.SimDeviceType.iPhone-17"]
        let job = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test, arguments: arguments)),
                                  submission: submission, submissionHold: token)
        let storage = host.operations.storage
        host.operations.storage = nil
        guard case .unavailable = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("A Mac without job storage must not request a runtime download.")
            return
        }
        host.operations.storage = storage
        guard case .busy = try await admission(job, on: shown, at: endpoint, allowRuntimeDownload: true),
              case .busy = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("A paused Mac should not probe again for a runtime it can't download yet.")
            return
        }
        #expect(try await host.pool.status()?.waitingJobCount == 1)
        clock.advance(by: PairedMacs.statusInterval)
        guard case .needsRuntimeDownload = try await admission(job, on: shown, at: endpoint),
              case .busy = try await admission(job, on: shown, at: endpoint, allowRuntimeDownload: true) else {
            Issue.record("A device or runtime can disappear independently of saved runner settings.")
            return
        }
        host.setPaused(false)
        guard case .needsRuntimeDownload = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("The resumed Mac must check the destination again before admission.")
            return
        }
        #expect(try await host.pool.status()?.waitingJobCount == 1)
        host.setPaused(true)
        let xcode = try #require(try await RunnerEnvironment.selectedXcode(selection: nil, includeRuntimes: false))
        try await host.saveJobOptions(.init([.environment: [.init(name: "DEVELOPER_DIR", value: xcode.developerDirectory)]]))
        // Even with this default, the hosted build CLI needs to read the saved configuration.
        try Data("invalid".utf8).write(to: host.installation.hostRoot.appending(path: "developer-directory"))
        guard case .unavailable = try await admission(job, on: shown, at: endpoint) else {
            Issue.record("Changing the selected Xcode invalidates a paused runner's earlier destination check.")
            return
        }
        #expect(try await host.pool.status()?.waitingJobCount == 0)
    }

    @Test func dispatchRequestsARuntimeDownloadEvenWhenAnotherRunnerIsBusy() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        let missing = managedMac(named: "Missing", at: root.appending(path: "Missing"))
        let full = managedMac(named: "Full", at: root.appending(path: "Full"))
        defer { await closeAuditLogs(missing, full) }
        let (first, download) = try await pairedRunner(missing, for: host, state: .missingRuntime)
        defer { download.cancel() }
        let requested = Mutex(false)
        let (second, busy) = try await pairedRunner(full, for: host, state: .full) { requested.withLock { $0 = true } }
        defer { busy.cancel() }
        let now = Date.now
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: now)
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let arguments = ["--simulator-runtime=com.apple.CoreSimulator.SimRuntime.iOS-27-0",
                         "--simulator-device-type=com.apple.CoreSimulator.SimDeviceType.iPhone-17"]
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "",
                                        command: .xcode(.init(.test, arguments: arguments)), submission: submission, submissionHold: token)
        recordBuilds(operation, on: host, fasterRunner: second.id)
        host.operations.history.durations.record(.init(job: operation.durationKey, mac: first.id,
                                                       startedAt: now.addingTimeInterval(-50), exitedAt: now))
        let result = try await admission(operation, on: shown, at: endpoint)
        #expect(requested.withLock { $0 })
        guard case .needsRuntimeDownload = result else {
            Issue.record("Expected a runtime download, got \(result)")
            return
        }
        await missing.management.shutDown()
        await full.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    enum FastRunnerLoad: CaseIterable {
        case idle, full, sharing
    }

    @Test(arguments: FastRunnerLoad.allCases)
    func directRunsPreferTheFastestAvailableRunner(_ activity: FastRunnerLoad) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        let worker = managedMac(named: "Fast", at: root.appending(path: "Fast"))
        defer { await closeAuditLogs(host, worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        host.hostState = .running
        worker.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))

        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: .now)
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                        submission: submission, submissionHold: token)
        recordBuilds(operation, on: host, fasterRunner: paired.id)
        if activity == .sharing {
            let (intake, _) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
            defer { await intake.trace.timeline.flush() }
            let dispatch = host.github.dispatch
            dispatch.open(intake)
            _ = try await dispatch.offer(.init(mac: paired.id, number: 1), pinned: nil) { _ in }
            let build = RemoteOperation(repository: "Other", name: "Other", directory: "", command: .xcode(.init(.build)))
            let history = host.operations.history
            let id = history.begin(HostRun(operation: build, client: HostPairing(id: UUID(), name: "Client", key: Data())))
            history.record(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: "Fast")), for: id, runnerID: paired.id)
            defer { history.interrupt(id) }
            let result = try await admission(operation, on: shown, at: endpoint)
            guard case .accepted(_, _, "Managed") = result else {
                Issue.record("Expected the idle Mac while the faster one handles two jobs, got \(result)")
                return
            }
        } else if activity == .full {
            try await worker.pool.withSlot {
                let result = try await admission(operation, on: shown, at: endpoint)
                guard case .accepted(_, _, "Managed") = result else {
                    Issue.record("Expected immediate admission on the slower Mac, got \(result)")
                    return
                }
                try await waitUntil { try await worker.pool.status()?.waitingJobCount == 0 }
            }
        } else {
            let result = try await admission(operation, on: shown, at: endpoint)
            guard case .accepted(_, _, "Fast") = result else {
                Issue.record("Expected the faster runner first, got \(result)")
                return
            }
        }
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
        let query = AuditQuery(event: "submission.candidate", submissionID: submission.id.uuidString)
        guard case .audit(let page) = await host.answerAudit(.list(query)) else { throw HostLinkError.unexpectedReply }
        let selected = try #require(page.events.first { $0.reason == "selected" })
        #expect(selected.mac == (activity == .idle ? paired.id.uuidString : "coordinator"))
        let first = try #require(page.events.first { $0.details["rank"] == "0" })
        #expect(first.details["basis"] == "measured")
        #expect(first.details["activeOnMac"] == "0")
        #expect(first.details["weightedEstimate"] == first.details["estimate"])
        #expect(first.mac == (activity == .sharing ? "coordinator" : paired.id.uuidString))
        #expect(first.reason == (activity == .full ? "busy" : "selected"))
    }
}
