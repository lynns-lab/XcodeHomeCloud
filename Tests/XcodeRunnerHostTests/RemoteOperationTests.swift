@testable import CompilerCacheKit
import ComputeKit
import DistributionKit
import Foundation
import Darwin
import Network
import RunnerBuildKit
import SecretsManagerKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    @Test func aCoordinatorDispatchesAnUncommittedCheckoutToItsNextAvailableRunner() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 101, fullName: "Owner/Project", isPrivate: false)
        let coordinatorActivity = RunActivityCounter()
        let workerActivity = RunActivityCounter()
        let clientActivity = RunActivityCounter()
        let coordinatorClock = ManualClock()
        let (host, storage, shown, endpoint, directory) = try await HostLink.$clock.withValue(coordinatorClock) {
            try await hostAndCheckout(at: root, githubRepository: repository, activities: coordinatorActivity)
        }
        defer { await closeAuditLogs(host) }
        let logs = host.installation.logsDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let workerClock = ManualClock()
        let timeout = Duration.seconds(9)
        let worker = try HostLink.$clock.withValue(workerClock) {
            managedMac(named: "Runner", at: root.appending(path: "Runner"), operationTool: try operationTool(at: root),
                       operationKeepaliveTimeout: timeout, activities: workerActivity)
        }
        defer { await closeAuditLogs(worker) }
        let workerStorage = try worker.installation.initializeStorage()
        worker.storageDidBecomeAvailable(workerStorage)
        // This fixture has no advertised package or compiler service.
        worker.operations.sharedCompilerCache = nil
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))

        let checkout = try await Checkout.containing(directory.appending(path: "App/Empty"))
        let output = root.appending(path: "Output")
        #expect(coordinatorActivity.started == 0 && workerActivity.started == 0)
        // Rotate through both idle Macs and back to the coordinator.
        for (index, expected) in [storage, workerStorage, storage].enumerated() {
            let log = Output()
            _ = try await RemoteOperationClient.run(
                ["build", "--scheme=App"], in: checkout, host: shown,
                outputDirectory: root.appending(path: "Build-\(index)"), endpoint: { _ in endpoint }
            ) { log.append($0) }
            #expect(log.text.contains("runner storage: \(expected.directory.path(percentEncoded: false))"))
            try await waitUntil { try await host.pool.status()?.activeJobCount == 0 }
            try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
            try await waitForObservation { coordinatorActivity.active == 0 && workerActivity.active == 0 }
        }

        let received = Output()
        let progress = Output()
        let discoveryInterrupted = Mutex(false)
        let occupied = Task { try await worker.pool.withSlot { try await Task.sleep(for: .seconds(60)) } }
        defer { occupied.cancel() }
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 1 }
        try await host.pool.withSlot {
            let result = try await RemoteOperationClient.run(
                ["build", "--scheme=App"], in: checkout, host: shown, outputDirectory: output,
                endpoint: { _ in
                    if !occupied.isCancelled, progress.text.contains("Waiting for an eligible slot (") {
                        let interrupted = discoveryInterrupted.withLock { interrupted in
                            defer { interrupted = true }
                            return interrupted
                        }
                        if !interrupted { throw NWError.posix(.ENETDOWN) }
                        // Endpoint lookup can outlast an ordinary retry on both execution Macs.
                        coordinatorClock.advance(by: .seconds(6))
                        workerClock.advance(by: .seconds(6))
                        #expect(try await host.pool.status()?.waitingJobCount == 1)
                        #expect(try await worker.pool.status()?.waitingJobCount == 1)
                        #expect(clientActivity.active == 1 && coordinatorActivity.active == 1 && workerActivity.active == 1)
                        occupied.cancel()
                        _ = await occupied.result
                    }
                    return endpoint
                }, beginActivity: clientActivity.begin, resultStage: { _ in
                    #expect(clientActivity.active == 1 && coordinatorActivity.active == 1 && workerActivity.active == 1)
                }, progress: { progress.append(Data("\($0)\n".utf8)) }, output: { received.append($0) }
            )
            #expect(result == 3)
            #expect(clientActivity.started == 1 && clientActivity.active == 0)
            #expect(discoveryInterrupted.withLock { $0 })
            #expect(try await host.pool.status()?.waitingJobCount == 0)
            #expect(try await worker.pool.status()?.waitingJobCount == 0)
        }
        try await waitForObservation { coordinatorActivity.active == 0 && workerActivity.active == 0 }
        let submissions = coordinatorActivity.started
        let viewer = PairedMacs(store: MemorySecretStore(), name: "Viewer", role: .client, browses: false)
        let shared = try await pair(viewer, with: host.management)
        try await waitForObservation { host.management.ports[shared.id] != nil }
        await viewer.checkStatus(of: shared.id, at: try local(host.management.ports[shared.id]))
        guard case .runs(let report) = try await viewer.clientReply(.runs, from: shared) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(coordinatorActivity.started == submissions)
        #expect(report.runs.map(\.runner) == ["Runner", "Managed", "Runner", "Managed"])
        #expect(report.runs.map(\.runnerID) == [paired.id, nil, paired.id, nil])
        #expect(report.runs.allSatisfy {
            $0.client == "Client" && $0.state == .failed && $0.exitCode == 3 && $0.startedAt != nil && $0.finishedAt != nil
        })
        #expect(report.runs.first?.target == "App")
        #expect(report.runs.allSatisfy { $0.compilationCache == .init(hits: 243, cacheableTasks: 268) })
        #expect(await worker.operations.history.report().runs.isEmpty)
        let restored = await RunHistory(root: host.installation.hostRoot).report()
        #expect(restored.runs.map(\.id) == report.runs.map(\.id))
        #expect(restored.runs.map(\.runnerID) == report.runs.map(\.runnerID))
        #expect(restored.runs.first?.compilationCache?.hits == 243)
        #expect(!String(decoding: try JSONEncoder().encode(report), as: UTF8.self).contains("runner storage:"))
        await host.operations.timeline.flush()
        let timeline = try String(contentsOf: logs.appending(path: "github-job-timeline.jsonl"), encoding: .utf8)
        #expect(timeline.split(separator: "\n").contains {
            $0.contains("\"event\":\"admissionEnded\"") && $0.contains("\"reason\":\"dispatchedElsewhere\"")
        })
        let stages = progress.text.split(separator: "\n").filter { !$0.hasSuffix("s elapsed)") }
        #expect(stages == ["Connecting to Managed", "Looking for an eligible runner", "Waiting for an eligible slot", "Transferring checkout to Runner",
                           "Checkout sent. Waiting for Runner to start", "Running on Runner"])
        #expect(progress.text.contains("Waiting for an eligible slot ("))
        #expect(!received.text.contains("Running on Runner"))
        #expect(received.text.contains("runner storage: \(workerStorage.directory.path(percentEncoded: false))"))
        #expect(received.text.contains("files: ../changed ../committed ../link ../untracked "))
        #expect(received.text.contains("contents: changed"))
        #expect(received.text.contains("cache namespace: 101"))
        #expect(try String(contentsOf: output.appending(path: "Job/Results.xcresult/Info.plist"), encoding: .utf8) == "the results\n")
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }

        // The coordinator can reserve a slot, but its runner volume is no longer mounted.
        try FileManager.default.removeItem(at: storage.directory)
        let rerouted = Output()
        let nextStatus = try await RemoteOperationClient.run(
            .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: root.appending(path: "Rerouted"),
            automatic: true
        ) { rerouted.append($0) }
        #expect(nextStatus == 3)
        #expect(rerouted.text.contains("runner storage: \(workerStorage.directory.path(percentEncoded: false))"))

        try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
        host.setPaused(true)
        let testing = Output()
        let clientClock = ManualClock()
        let test = Task {
            try await HostLink.$clock.withValue(clientClock) {
                try await RemoteOperationClient.run(
                    ["test"], in: checkout, host: shown, outputDirectory: output, endpoint: { _ in endpoint },
                    beginActivity: clientActivity.begin
                ) { testing.append($0) }
            }
        }
        defer { test.cancel() }
        try await waitUntil { testing.text.contains("started\n") }
        guard case .runs(let live) = try await viewer.clientReply(.runs, from: shared) else {
            throw HostLinkError.unexpectedReply
        }
        let running = try #require(live.runs.first { $0.state == .running })
        #expect(running.runnerID == paired.id)
        // The CLI keeps a quiet job alive beyond the connection's silence deadline.
        try await clientClock.waitForTimer(after: RemoteOperation.keepaliveInterval)
        workerClock.advance(by: RemoteOperation.keepaliveInterval)
        clientClock.advance(by: RemoteOperation.keepaliveInterval)
        try await workerClock.waitForTimer(after: timeout)
        workerClock.advance(by: .seconds(6))
        #expect(try await worker.pool.status()?.activeJobCount == 1)
        #expect(clientActivity.active == 1 && coordinatorActivity.active == 1 && workerActivity.active == 1)
        test.cancel()
        await #expect(throws: (any Error).self) { try await test.value }
        #expect(clientActivity.started == 2 && clientActivity.active == 0)
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
        try await waitForObservation { coordinatorActivity.active == 0 && workerActivity.active == 0 }
        #expect(remoteFolders(in: workerStorage).isEmpty)

        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func aClientReportsAnInvalidResultBundle() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try Data().write(to: directory.appending(path: "bundle-with-alias"))
        let checkout = try await Checkout.containing(directory)
        let failure = await #expect(throws: RemoteOperationFailure.self) {
            try await RemoteOperationClient.run(
                .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: root.appending(path: "Output")
            ) { _ in }
        }
        let output = root.appending(path: "Output")
        let saved = try #require(FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil).first)
        let message = try #require(failure?.message)
        #expect(message.contains("Unexpected file type in the result bundle: InfoAlias."))
        #expect(message.contains("\(saved.lastPathComponent)/results.tar"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: saved.path(percentEncoded: false)) == ["results.tar"])

        try await host.pool.configure(maximumConcurrentJobs: 1)
        let source = directory.appending(path: "Package.swift")
        try Data().write(to: source)
        let client = try pairedClient(host: shown)
        let jobs = client.clientJobs
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        await notifications.select(.failures)
        let job = jobs.submit(RunPlan(source: source, scheme: "App"), to: shown,
                              installation: .init(homeDirectory: root), endpoint: { _ in endpoint })
        await job.task?.value
        let report = await host.operations.history.report()
        var previous = try #require(report.runs.first { $0.id == job.id })
        #expect(previous.state == .succeeded)
        let measurements = host.installation.hostRoot.appending(path: "JobDurations.json")
        let records = try JSONDecoder().decode([JobDurations.Sample].self, from: Data(contentsOf: measurements))
        // The first run used .start. Only the coordinator-selected build contributes a measurement.
        #expect(records.count == 1)
        #expect(records.first?.mac == host.management.hostID)
        #expect(records.first?.startedAt == previous.startedAt)
        previous.finishedAt = nil
        previous.state = .running
        previous.exitCode = nil
        let stale = RunBrowser.Item.mac(previous, job: job)
        #expect(stale.row.status == "Could not complete run")
        #expect(!RunBrowser.Filter.succeeded.includes(stale))
        #expect(RunBrowser.Filter.failed.includes(stale))
        #expect(RunBrowser.Item.pending(job).row.status == "Could not complete run")
        jobs.trimCompleted(for: shown.id, report: report)
        let issue = try #require(job.issue)
        #expect(issue.contains("InfoAlias"))
        #expect(center.posted.map(\.id) == [job.id])
        #expect(center.posted.first?.body == "Succeeded, but there was a problem with its results.")
        #expect(job.isUnopenedFailure && client.runMenu.icon == .failure)
        #expect(client.runMenu.failures.first?.status == "Could not complete run")
        let browser = RunBrowser()
        browser.showSubmission(.mac(job.id))
        browser.show(report, selectionAtRequest: browser.selection)
        browser.filter = .failed
        #expect(browser.history(in: [], jobs: jobs.jobs).visibleID == nil)
        browser.filter = .succeeded
        let history = browser.history(in: [], jobs: jobs.jobs)
        #expect(history.visibleID == .mac(job.id))
        let item = try #require(history.current)
        #expect(item.row.status == "Success")
        #expect(item.row.issue == issue && item.row.isUnopenedFailure)
        job.isDetailVisible = true
        #expect(client.runMenu.icon == .idle)
        #expect(item.row.status == "Success")
        #expect(item.row.issue == issue && !item.row.isUnopenedFailure)
        await host.management.shutDown()
    }

    @Test func aCheckoutRelativeXcodeDefersTheDestinationCheckUntilTransfer() async throws {
        func operation(_ selection: String...) -> XcodeInvocation {
            XcodeInvocation(.test, arguments: selection + ["--destination=id=\(UUID().uuidString)"])
        }
        let multiple = XcodeInvocation(.test, arguments: ["--destination=platform=macOS", "--", "-destination", "id=\(UUID().uuidString)"])
        await #expect(throws: RemoteOperationFailure.self) {
            try await multiple.checkDestination(savedXcode: nil, allowRuntimeDownload: false)
        }
        try await operation("--developer-directory", "").checkDestination(savedXcode: nil, allowRuntimeDownload: false)
        await #expect(throws: RemoteOperationFailure.self) {
            try await operation("--environment=DEVELOPER_DIR=").checkDestination(savedXcode: nil, allowRuntimeDownload: false)
        }
    }

    @Test func aRunnerWithoutXcodeAccessDeclinesMacOSTestsBeforeTransfer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, storage, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        defer { await host.management.shutDown() }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1))
        await host.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        let test = XcodeInvocation(.test, arguments: ["--destination=platform=macOS,arch=arm64"])
        func request(_ build: XcodeInvocation) -> RemoteOperation {
            RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(build))
        }
        let reason = try #require(host.macOSTestUnavailableReason(for: test))
        guard case .unavailable(reason) = try await admission(request(test), on: shown, at: endpoint) else {
            throw HostLinkError.unexpectedReply
        }
        guard case .refused(reason) = try await HostLink.send(.operation(.start(request(test))), to: endpoint,
            key: shown.pairing.symmetricKey, identity: shown.id.uuidString) else { throw HostLinkError.unexpectedReply }
        #expect(host.macOSTestUnavailableReason(for: .init(.test)) == reason)
        #expect(host.macOSTestUnavailableReason(for: .init(.test, arguments: ["--simulator-runtime=iOS"])) == nil)
        let simulator = "--destination=platform=iOS Simulator"
        #expect(host.macOSTestUnavailableReason(for: .init(.test, arguments: [simulator])) == nil)
        #expect(host.macOSTestUnavailableReason(for: .init(.test, arguments: [simulator, "--", "-destination", "platform=macOS"])) == reason)
        #expect(host.macOSTestUnavailableReason(for: .init(.buildForTesting)) == nil)
        guard case .accepted = try await admission(request(.init(.build)), on: shown, at: endpoint) else {
            throw HostLinkError.unexpectedReply
        }
        await host.refreshXcodeStorageAccess(in: storage) { _, _, _ in .exited(0) }
        #expect(host.macOSTestUnavailableReason(for: test) == nil)

        let worker = managedMac(named: "Fast", at: root.appending(path: "Fast"))
        defer { await closeAuditLogs(worker) }
        defer {
            await worker.management.shutDown()
            await host.managedMacs.shutDown()
        }
        let workerStorage = try worker.installation.initializeStorage()
        worker.storageDidBecomeAvailable(workerStorage)
        worker.hostState = .running
        try await worker.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1))
        await worker.refreshXcodeStorageAccess(in: workerStorage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))
        recordBuilds(request(test), on: host, fasterRunner: paired.id)
        for expected in ["Managed", "Fast"] {
            var operation = request(test)
            operation.submission = .init(id: UUID(), requestedAt: .now)
            guard case .accepted(_, _, expected) = try await admission(operation, on: shown, at: endpoint) else {
                throw HostLinkError.unexpectedReply
            }
            await worker.refreshXcodeStorageAccess(in: workerStorage) { _, _, _ in .exited(0) }
        }
    }

    @Test func aRunnerRefusesAnOperationWhileItIsPausedOrItsStorageIsMissing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        let checkout = try await Checkout.containing(directory)
        host.setPaused(true)
        await #expect(throws: HostLinkError.refused("Managed is paused and takes no new jobs.")) {
            try await RemoteOperationClient.run(
                .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: root.appending(path: "Output")
            ) { _ in }
        }
        host.setPaused(false)
        // As when the volume that holds the storage is not mounted.
        try FileManager.default.removeItem(at: storage.directory)

        await #expect(throws: HostLinkError.refused("\(HostPane.macName)'s storage is not available at \(storage.directory.path(percentEncoded: false)).")) {
            try await RemoteOperationClient.run(
                .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: root.appending(path: "Output")
            ) { _ in }
        }
        host.hostState = .running
        let slots = await host.readRunnerSlots()
        #expect(slots.state == "unavailable")
        #expect(slots.reason?.contains(storage.directory.path(percentEncoded: false)) == true)
        #expect(HostSettingsReport(host).runnerSlots == slots)
        #expect(HostSettingsReport(host).runnerUnavailableReason == slots.reason)
        #expect(serviceWindow(host).sidebarGroups.last?.rows.last?.status?.warning == slots.reason)
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await host.pool.withSlot {
            let failure = await #expect(throws: HostAvailability.self) {
                try await RemoteOperationClient.run(.xcode(.init(.test)), in: checkout, on: shown, at: endpoint,
                                                    outputDirectory: root.appending(path: "Output"), automatic: true) { _ in }
            }
            guard case .unavailable(let message) = failure else { Issue.record("Missing storage reported as busy"); return }
            #expect(message.contains(storage.directory.path(percentEncoded: false)))
        }
        #expect(!FileManager.default.fileExists(atPath: storage.directory.path(percentEncoded: false)))

        try FileManager.default.createDirectory(at: storage.directory, withIntermediateDirectories: true)
        _ = try host.installation.initializeStorage()
        let pool = host.pool
        try await pool.configureHosted(.init(maximumConcurrentJobs: 2, macOSJobs: 3, checkJobs: 1))
        try await pool.withSlot {
            var waiters: [HostExecutionPool.WaitingJob] = []
            for _ in 0..<12 { waiters.append(try await pool.enqueue(requestedAt: Date())) }
            defer { withExtendedLifetime(waiters) {} }

            let coordinator = try FileHandle(forUpdating: pool.directory.appending(path: "pool.lock"))
            defer { try? coordinator.close() }
            // A process that another test starts holds a copy of the lock that `enqueue` released until it runs its program.
            try await waitUntil { flock(coordinator.fileDescriptor, LOCK_EX | LOCK_NB) == 0 }

            await host.refreshPoolStatus()
            guard case .macs(let inventory) = try await HostLink.send(.macs(.listRunners), to: endpoint,
                key: shown.pairing.symmetricKey, identity: shown.id.uuidString) else {
                Issue.record("The coordinator did not return its runners.")
                return
            }
            let runner = try #require(inventory.runnerMacs.first)
            let slots = runner.slots
            #expect(slots.state == "available" && slots.available == 4 && slots.limit == 6)
            #expect(slots.active == 1 && slots.waiting == 12)
            #expect(slots.workloads?.map(\.limit) == [2, 3, 1])
            #expect(HostControl.Runners.summary(runner).contains("Simulator  1 of 2 in use · 12 waiting"))
            #expect(await MainActor.run { HostSettingsReport(host).runnerSlots } == slots)
        }
        await host.management.shutDown()
    }

    @Test func aRunnerStopsAnOperationWhenTheClientLeaves() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let activities = RunActivityCounter()
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root, activities: activities)
        defer { await closeAuditLogs(host) }
        let checkout = try await Checkout.containing(directory)
        let outputDirectory = root.appending(path: "Output")

        let received = Output()
        let test = Task {
            try await RemoteOperationClient.run(
                .xcode(.init(.test)), in: checkout, on: shown, at: endpoint, outputDirectory: outputDirectory
            ) { received.append($0) }
        }
        try await waitUntil { received.text.contains("started\n") }
        #expect(activities.active == 1)
        let updating = try await host.updateStatus()
        #expect(updating.pending["clientOperations"] == 1)
        #expect(updating.pending["cleanupRecords"] == 1)
        let updateID = UUID()
        #expect(try host.pauseForUpdate(updateID) == .acquired)
        try Data(("P" + updateID.uuidString).utf8).write(to: host.installation.updateHandoffLock)
        let handoff = open(host.installation.updateHandoffLock.path, O_RDWR | O_CLOEXEC)
        #expect(handoff >= 0)
        defer { close(handoff) }
        #expect(flock(handoff, LOCK_EX | LOCK_NB) == 0)
        let raced = try await host.updateStatus(confirming: updateID)
        #expect(!raced.ready)
        #expect(try host.installation.updateHandoffState() == .preparing(updateID))
        #expect(try !host.isUpdatingHost())
        #expect(activities.active == 1)
        try host.finishUpdate(updateID)
        #expect(flock(handoff, LOCK_UN) == 0)
        #expect(received.text.contains("folder: 0\n"))
        let runningFolders = remoteFolders(in: storage)
        let recovering = managedMac(at: root)
        defer { await closeAuditLogs(recovering) }
        recovering.storageDidBecomeAvailable(storage)
        await recovering.operations.recoverLeftovers()
        #expect(remoteFolders(in: storage) == runningFolders)

        // A second operation on the repository gets a folder of its own while the first one runs.
        let overlapping = Output()
        _ = try await RemoteOperationClient.run(
            .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: outputDirectory
        ) {
            #expect(activities.active == 2)
            overlapping.append($0)
        }
        #expect(overlapping.text.contains("folder: 1\n"))
        try await waitForObservation { activities.active == 1 }
        #expect(activities.started == 2)

        test.cancel()
        await #expect(throws: (any Error).self) { try await test.value }
        let stopped = root.appending(path: "Home/Library/Application Support/XcodeRunnerKit.noindex/stopped")
        try await waitUntil { FileManager.default.fileExists(atPath: stopped.path(percentEncoded: false)) }
        try await waitForObservation { activities.active == 0 }
        #expect(remoteFolders(in: storage).isEmpty)
        let drained = try await host.updateStatus()
        #expect(drained.pending["clientOperations"] == 0)
        #expect(drained.pending["clientCleanup"] == 0)
        #expect(drained.pending["cleanupRecords"] == 0)

        await host.management.shutDown()
    }

    @Test func aForwardedOperationSurvivesBriefSilenceAndStopsWhenKeepalivesExpire() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinatorActivity = RunActivityCounter()
        let workerActivity = RunActivityCounter()
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root, activities: coordinatorActivity)
        defer { await closeAuditLogs(host) }
        let clock = ManualClock()
        let timeout = Duration.seconds(8)
        let worker = try HostLink.$clock.withValue(clock) {
            managedMac(named: "Runner", at: root.appending(path: "Runner"), operationTool: try operationTool(at: root),
                       operationKeepaliveTimeout: timeout, activities: workerActivity)
        }
        defer { await closeAuditLogs(worker) }
        let storage = try worker.installation.initializeStorage()
        worker.storageDidBecomeAvailable(storage)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        host.setPaused(true)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))
        try Data().write(to: worker.installation.hostRoot.appending(path: "spawn-detached"))
        let logs = worker.installation.logsDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)

        let operation = RemoteOperation(repository: "test", name: "Project", directory: "", command: .xcode(.init(.test)))
        let started = Output()
        let detachedPID = worker.installation.hostRoot.appending(path: "detached-pid")
        try await RemoteOperationClient.exchange(.dispatch(operation, allowRuntimeDownload: false), with: shown, at: endpoint) { accepted, link in
            guard case .operation(.accepted(_, _, "Runner")) = accepted else { throw HostLinkError.unexpectedReply }
            #expect(coordinatorActivity.active == 1 && workerActivity.active == 1)
            // An empty tar archive is enough for the fixture tool.
            try await link.send(.operation(.files(Data(repeating: 0, count: 1024))))
            try await link.send(.operation(.filesEnd))
            while !started.text.contains("started\n") {
                guard case .operation(.output(let data, _)) = try await link.receive() else { throw HostLinkError.unexpectedReply }
                started.append(data)
            }
            try await waitUntil { FileManager.default.fileExists(atPath: detachedPID.path) }
            let consequence = await worker.management.stopManagementConsequence
            #expect(consequence.hasPrefix("1 run will stop."))
            let pid = try #require(Int32(String(contentsOf: detachedPID, encoding: .utf8)))
            #expect(getpgid(pid) == pid)
            try await clock.waitForTimer(after: timeout)
            clock.advance(by: .seconds(4))
            try await link.send(.operation(.keepalive))
            try await clock.waitForTimer(after: timeout)
            // Past the original deadline, but still within the interval renewed by the message.
            clock.advance(by: .seconds(5))
            #expect(try await worker.pool.status()?.activeJobCount == 1)

            // Leave the socket open but stop sending keepalives.
            clock.advance(by: .seconds(3))
            let failure = try await HostLink.within(.seconds(12), link.receive)
            guard case .refused("Lost contact with the paired Mac.") = failure else {
                throw HostLinkError.unexpectedReply
            }
            try await HostLink.within(.seconds(5)) {
                try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
                try await waitUntil { kill(pid, 0) == -1 && errno == ESRCH }
            }
        }
        try await waitForObservation { coordinatorActivity.active == 0 && workerActivity.active == 0 }
        #expect(remoteFolders(in: storage).isEmpty)
        #expect(!worker.management.stopManagementConsequence.contains("will stop"))
        await worker.operations.timeline.flush()
        let timeline = try String(contentsOf: logs.appending(path: "github-job-timeline.jsonl"), encoding: .utf8)
        #expect(timeline.contains("\"reason\":\"keepaliveExpired\""))
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test(arguments: [false, true])
    func aCommandWithIncompleteResultsStopsTheRemainingChild(invalidResults: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        for name in ["spawn-detached", "exit-with-detached"] {
            try Data().write(to: host.installation.hostRoot.appending(path: name))
        }
        if invalidResults {
            try Data().write(to: host.installation.hostRoot.appending(path: "invalid-detached-result"))
        }
        let operation = RemoteOperation(repository: "test", name: "Project", directory: "", command: .xcode(.init(.test)))
        let detachedPID = host.installation.hostRoot.appending(path: "detached-pid")
        let pid = try await RemoteOperationClient.exchange(.dispatch(operation, allowRuntimeDownload: false), with: shown, at: endpoint) { _, link in
            try await link.send(.operation(.files(Data(repeating: 0, count: 1024))))
            try await link.send(.operation(.filesEnd))
            while true {
                switch try await link.receive() {
                case .operation(.output): continue
                case .operation(.exited(3, _, _)):
                    let pid = try #require(Int32(String(contentsOf: detachedPID, encoding: .utf8)))
                    if invalidResults {
                        guard case .refused(let reason) = try await link.receive(), reason.contains("Invalid.xcresult") else {
                            throw HostLinkError.unexpectedReply
                        }
                    } else {
                        #expect(getpgid(pid) == pid)
                        // Close the connection while the runner still expects to send and acknowledge results.
                    }
                    return pid
                default: throw HostLinkError.unexpectedReply
                }
            }
        }
        try await HostLink.within(.seconds(5)) {
            try await waitUntil { try await host.pool.status()?.activeJobCount == 0 }
            try await waitUntil { kill(pid, 0) == -1 && errno == ESRCH }
        }
        await host.management.shutDown()
    }

    @Test func refusingAnInvalidCheckoutReleasesTheSlotWithoutAnAcknowledgement() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let operation = RemoteOperation(repository: "test", name: "Project", directory: "", command: .xcode(.init(.build)))
        try await RemoteOperationClient.exchange(.dispatch(operation, allowRuntimeDownload: false), with: shown, at: endpoint) { accepted, link in
            guard case .operation(.accepted) = accepted else { throw HostLinkError.unexpectedReply }
            try await link.send(.operation(.files(Data("Not a tar archive.".utf8))))
            try await link.send(.operation(.filesEnd))
            guard case .refused(let reason) = try await link.receive(), reason.contains("could not unpack the checkout") else {
                throw HostLinkError.unexpectedReply
            }
            try await HostLink.within(.seconds(5)) {
                try await waitUntil { try await host.pool.status()?.activeJobCount == 0 }
            }
        }
        await host.management.shutDown()
    }
}
