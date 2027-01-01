import ArtifactStoreKit
import ComputeKit
import CryptoKit
@testable import DistributionKit
import Darwin
import Foundation
import Network
import SecretsManagerKit
import Security
import Subprocess
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
@testable import XcodeRunnerHostApp
@testable import XcodeRunnerCLI

final class MemoryReleaseCloud: SynchronizedSecrets {
    private let items = Mutex<[UUID: (UUID, Data)]>([:])
    let installation = Mutex(UUID())
    func installationID() -> UUID { installation.withLock { $0 } }
    func accounts() -> [UUID] { items.withLock { Array($0.keys) } }
    func read(_ id: UUID) -> Data? { items.withLock { $0[id]?.1 } }
    func save(_ data: Data, id: UUID, revision: UUID, replacing previous: UUID?) throws {
        try items.withLock {
            guard $0[id]?.0 == previous else { throw CocoaError(.fileWriteFileExists) }
            $0[id] = (revision, data)
        }
    }
    func remove(_ id: UUID, revision: UUID) throws {
        try items.withLock {
            guard $0[id]?.0 == revision else { throw CocoaError(.fileNoSuchFile) }
            $0[id] = nil
        }
    }
}

@MainActor @Suite(.timeLimit(.minutes(2)))
struct DistributionTests {
    @Test(arguments: [false, true], [false, true])
    func cancelledPreparationWaitsForCleanupAndCancellationDelivery(finishesBeforeDelivery: Bool, deliveryFails: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = HostPairingTests().managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try host.management.prepareLocalSubmission()
        let client = host.management.hostID
        let started = AsyncStream<Void>.makeStream()
        let finished = AsyncStream<Void>.makeStream()
        let cleanup = AsyncStream<Void>.makeStream()
        let sending = AsyncStream<Void>.makeStream()
        let deliver = AsyncStream<Void>.makeStream()
        let cleanupTask = Task { var permit = cleanup.stream.makeAsyncIterator(); _ = await permit.next() }
        let deliveryTask = Task { var permit = deliver.stream.makeAsyncIterator(); _ = await permit.next() }
        defer {
            cleanupTask.cancel(); deliveryTask.cancel()
            started.continuation.finish(); finished.continuation.finish(); cleanup.continuation.finish()
            sending.continuation.finish(); deliver.continuation.finish()
        }
        var attempts = 0
        let keys = KeyJobs { _, _, _ in
            attempts += 1
            started.continuation.yield()
            await cleanupTask.value
            finished.continuation.yield()
            return .distribution(.init(environments: [], runs: []))
        }
        let id = UUID()
        try await keys.reply(id, request: .distribution(.prepare(17)), client: client, on: host) { response in
            guard case .pendingKeyRequest(id) = response else { throw HostLinkError.unexpectedReply }
        }
        var began = started.stream.makeAsyncIterator()
        _ = await began.next(isolation: MainActor.shared)
        let cancellation = Task {
            try await keys.cancelPreparation(id, client: client, on: host) { response in
                guard case .pendingKeyRequest(id) = response else { throw HostLinkError.unexpectedReply }
                sending.continuation.yield()
                await deliveryTask.value
                if deliveryFails { throw HostLinkError.timedOut }
            }
        }
        defer {
            cancellation.cancel()
            cleanup.continuation.yield(); deliver.continuation.yield()
            _ = await cancellation.result
        }
        var sent = sending.stream.makeAsyncIterator()
        _ = await sent.next(isolation: MainActor.shared)
        var completed = finished.stream.makeAsyncIterator()
        if finishesBeforeDelivery {
            cleanup.continuation.yield()
            _ = await completed.next(isolation: MainActor.shared)
        }
        #expect(keys.pendingRequestCount == 1)
        deliver.continuation.yield()
        if deliveryFails {
            await #expect(throws: HostLinkError.timedOut) { try await cancellation.value }
        } else { try await cancellation.value }
        if !finishesBeforeDelivery {
            #expect(keys.pendingRequestCount == 1)
            cleanup.continuation.yield()
            _ = await completed.next(isolation: MainActor.shared)
        }
        #expect(keys.pendingRequestCount == (deliveryFails ? 1 : 0))
        try await keys.cancelPreparation(id, client: client, on: host) { response in
            guard case .distribution = response else { throw HostLinkError.unexpectedReply }
        }
        #expect(keys.pendingRequestCount == 0)
        try await keys.reply(id, request: .distribution(.prepare(17)), client: client, on: host) { response in
            guard case .distribution = response else { throw HostLinkError.unexpectedReply }
        }
        #expect(attempts == 1)
    }

    @Test func completedKeyRepliesStayProtectedUntilDeliveryOrExpiry() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = HostPairingTests().managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try host.management.prepareLocalSubmission()
        let client = host.management.hostID
        let prepared = AsyncStream<Void>.makeStream()
        var results = prepared.stream.makeAsyncIterator()
        let keys = KeyJobs { _, _, _ in
            prepared.continuation.yield()
            return .distribution(.init(environments: [], runs: []))
        }
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            let id = UUID()
            try await keys.reply(id, request: .distribution(.list), client: client, on: host) { response in
                guard case .pendingKeyRequest(id) = response else { throw HostLinkError.unexpectedReply }
            }
            _ = await results.next(isolation: MainActor.shared)
            #expect(keys.pendingRequestCount == 1)
            await #expect(throws: HostLinkError.timedOut) {
                try await keys.reply(id, request: nil, client: client, on: host) { response in
                    guard case .distribution = response else { throw HostLinkError.unexpectedReply }
                    throw HostLinkError.timedOut
                }
            }
            #expect(keys.pendingRequestCount == 1)
            try await keys.reply(id, request: nil, client: client, on: host) { response in
                guard case .distribution = response else { throw HostLinkError.unexpectedReply }
            }
            #expect(keys.pendingRequestCount == 0)
            let abandoned = UUID()
            try await keys.reply(abandoned, request: .distribution(.list), client: client, on: host) { _ in }
            _ = await results.next(isolation: MainActor.shared)
            #expect(keys.pendingRequestCount == 1)
            clock.advance(by: .seconds(901))
            #expect(keys.pendingRequestCount == 0)
        }
    }

    @Test(arguments: [false, true])
    func localUpdateWaitsForWindowRequestsWithoutClientJobs(keyRequest: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = HostPairingTests().managedMac(at: root)
        defer { await closeAuditLogs(local) }
        local.storageDidBecomeAvailable(try local.installation.initializeStorage())
        local.hostState = .running
        try await local.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        let entered = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let (mac, endpoint, listener) = try await distributionListener { request, reply, _ in
            switch request {
            case .keyRequest(let id, .some): try await reply(.pendingKeyRequest(id))
            case .keyRequest(_, nil), .distribution(.cancel):
                entered.continuation.yield()
                var permit = finish.stream.makeAsyncIterator()
                _ = await permit.next()
                if keyRequest { try await reply(.releaseKeys(.init())) }
                else { try await reply(.distribution(.init(environments: [], runs: []))) }
            case .runs: try await reply(.runs(.init(runs: [])))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { listener.cancel(); _ = await listener.result }
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([mac]))
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        local.management.attachClient(client)
        defer { await client.shutDown() }
        await client.checkStatus(of: mac.id, at: endpoint)
        let clock = ManualClock()
        let request = Task {
            try await HostLink.$clock.withValue(clock) {
                if keyRequest { _ = try await client.keyReply(.keys(.test(UUID(), UUID(), grant: nil)), on: mac) }
                else { _ = try await client.distribution(.cancel(UUID()), on: mac) }
            }
        }
        defer { request.cancel(); finish.continuation.yield(); _ = await request.result }
        if keyRequest {
            try await clock.waitForTimer(after: .seconds(1))
            #expect(local.management.outboundSubmissionsForUpdate == 1)
            #expect(try local.pauseForUpdate(UUID()) == .waiting)
            clock.advance(by: .seconds(1))
        }
        var entry = entered.stream.makeAsyncIterator()
        _ = await entry.next()
        #expect(client.clientJobs.activeJobs.isEmpty)
        #expect(local.management.outboundSubmissionsForUpdate == 1)
        #expect(try await local.updateStatus().readiness == .waitingForExecution)
        #expect(try local.pauseForUpdate(UUID()) == .waiting)
        finish.continuation.yield()
        try await request.value
        #expect(local.management.outboundSubmissionsForUpdate == 0)
        let id = UUID()
        #expect(try local.pauseForUpdate(id) == .acquired)
        try Data(("P" + id.uuidString).utf8).write(to: local.installation.updateHandoffLock)
        let handoff = try FileHandle(forUpdating: local.installation.updateHandoffLock)
        defer { try? handoff.close() }
        #expect(flock(handoff.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        #expect(try await local.updateStatus(confirming: id).ready)
        await #expect(throws: HostSettingsError.self) { _ = try await client.distribution(.cancel(UUID()), on: mac) }
        guard case .runs = try await client.clientReply(.runs, from: mac) else { throw HostLinkError.unexpectedReply }
    }

    private final class Host: DistributionHost {
        let activities = RunActivityCounter()
        var beginActivity: RunActivity.Begin { activities.begin }
        var isRunning = true
        var paired: Set<UUID> = []
        var excluded: UUID?
        var visible = true
        var commit = "commit"
        var holdCommit = false
        var admission: (() throws -> Void)?
        var observeCommit: (() -> Void)?
        func requireDistributionAdmission() throws { try admission?() }
        func requireAdmin(_ client: UUID) throws {}
        func approvedMacs(_ proposed: [UUID: Data]) throws -> [UUID: Data] { proposed }
        func mayRequest(_ env: SigningEnvironment, from client: UUID) -> Bool { paired.contains(client) && client != excluded }
        func authorizesClient(_ id: UUID) -> Bool { paired.contains(id) }
        func hasPrivateRepository(_ id: Int) -> Bool { visible && id == 17 }
        func canDistribute(_ environment: SigningEnvironment) -> Bool { hasPrivateRepository(environment.id) }
        func releaseCommit(_ environment: SigningEnvironment) async throws -> String {
            observeCommit?()
            try await waitUntil { !holdCommit }
            return commit
        }
    }

    private final class Service: DistributionService {
        enum Pause { case waiting, building, preparing, sending, checking }
        var pause: Pause?
        var paused = false

        private func wait(at step: Pause) async throws {
            guard pause == step else { return }
            paused = true
            defer { paused = false }
            do { try await waitUntil { pause != step } }
            catch { throw ArchiveFailure(error, warnings: ["Cleanup deferred."]) }
        }

        var builds = 0
        var uploads = 0
        var status: TestFlightStatus?
        var disconnect = false
        var denyTransfer = false
        var refuse = false
        var observeProgress: (() -> Void)?
        var archive: ((ArchivePlan, URL, @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String)?
        var onRead: (() -> Void)?
        func latest(_ environment: SigningEnvironment, client: UUID) async throws -> Int {
            onRead?()
            return 2
        }
        func build(_ plan: ArchivePlan, to file: URL,
                   progress: @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String {
            builds += 1
            if let archive { return try await archive(plan, file, progress) }
            try progress(.waiting(["Studio is offline."]))
            observeProgress?()
            try await wait(at: .waiting)
            try progress(.building("Private Mac"))
            observeProgress?()
            try await wait(at: .building)
            try Data(plan.commit.utf8).write(to: file, options: .withoutOverwriting)
            return try await ArtifactStore.digest(file)
        }

        func upload(_ plan: ArchivePlan, file: URL, digest: String, client: UUID, willSend: BeginTransfer) async throws {
            if refuse { throw HostSettingsError("No certificate") }
            try await wait(at: .preparing)
            try await willSend {
                if self.denyTransfer { throw HostSettingsError("Job stopped") }
            }
            uploads += 1
            try await wait(at: .sending)
            if disconnect { throw HostLinkError.timedOut }
        }

        var checked: [[UUID]] = []
        func statuses(_ plans: [ArchivePlan], client: UUID?) async throws -> [UUID: Result<TestFlightStatus?, any Error>] {
            checked.append(plans.map(\.id))
            try await wait(at: .checking)
            return Dictionary(uniqueKeysWithValues: plans.map { ($0.id, .success(status)) })
        }
    }

    private func environment() -> SigningEnvironment {
        SigningEnvironment(id: 17, repository: "owner/Project", project: "Project.xcodeproj", scheme: "Project",
                           version: "1.0", bundleID: "app.test", teamID: "TESTTEAM01", appID: "1234",
                           fingerprint: String(repeating: "E", count: 40), keyID: "TESTKEY", issuerID: UUID().uuidString,
                           profiles: ["app.test": "profile"])
    }

    private func run() -> DistributionRun {
        let plan = ArchivePlan(environment: environment(), commit: String(repeating: "a", count: 40), number: 3, delivery: .archive)
        return DistributionRun(plan: plan, operatorID: UUID())
    }

    @Test func cleanupWarningDoesNotHideAnArchiveFailure() {
        var failed = run()
        failed.stage = .buildFailed
        failed.cleanupWarning = "Could not remove the archive."
        var archived = run()
        archived.stage = .archived
        archived.cleanupWarning = failed.cleanupWarning
        var unconfirmed = run()
        unconfirmed.stage = .unknown
        var compliance = run()
        compliance.stage = .compliance
        let browser = RunBrowser()
        let report = RunReport(runs: [], distributions: [failed, archived, unconfirmed, compliance])
        browser.show(report, selectionAtRequest: browser.selection)
        browser.filter = .failed
        #expect(browser.history(in: []).rows.map(\.id) == [.distribution(failed.id)])
        browser.filter = .attention
        #expect(browser.history(in: []).rows.count == 4)
        browser.filter = .succeeded
        #expect(browser.history(in: []).rows.map(\.id) == [.distribution(archived.id)])
    }

    @Test(arguments: [DistributionRun.Stage.interrupted, .failed])
    func cancellingAnArchiveOrUploadKeepsItsDetailsOpenOutsideTheActiveFilter(stage: DistributionRun.Stage) throws {
        let browser = RunBrowser()
        var archive = run()
        if stage == .failed {
            archive.plan.delivery = .standard
            archive.stage = .preparing
            archive.digest = "digest"
        }
        browser.filter = .active
        browser.selection = .submitted(.distribution(archive.id))
        browser.show(RunReport(runs: [], distributions: [archive]), selectionAtRequest: browser.selection)
        let active = browser.history(in: [])
        #expect(active.visibleID == .distribution(archive.id))
        browser.selection = active.selection

        archive.stage = stage
        archive.cancelled = true
        browser.show(RunReport(runs: [], distributions: [archive]), selectionAtRequest: browser.selection)
        let history = browser.history(in: [])
        #expect(history.rows.isEmpty)
        let current = try #require(history.current)
        #expect(current.id == .distribution(archive.id))
        let status = stage == .interrupted ? "Archive cancelled" : "Upload cancelled"
        #expect(current.row.status == status)
        #expect(current.matches(status))
        #expect(RunBrowser.Filter.allCases.filter { $0.includes(current) } == [.all])

        archive.cancelled = nil
        #expect(RunBrowser.Filter.failed.includes(.distribution(archive)))
    }

    @Test func quittingStopsArchivesAndUploadsButAppleKeepsProcessing() {
        var archive = run()
        for stage: DistributionRun.Stage in [.building, .preparing, .sending, .processing, .archived, .unknown] {
            archive.stage = stage
            var work = InterruptedWork()
            work.include(archive)
            switch stage {
            case .building: #expect(work.message() == "1 archive will stop.")
            case .preparing, .sending: #expect(work.message() == "1 TestFlight upload will stop.")
            default: #expect(work.message() == nil)
            }
        }
    }

    @Test func removingRunnersWithTheSameNameWarnsAboutWorkWithoutARunnerID() {
        let first = ListedMac(id: UUID(), name: "Mini")
        let second = ListedMac(id: UUID(), name: "Mini")
        var archive = run()
        archive.runner = first.name
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        var legacy = HostRun(operation: operation, client: client)
        legacy.state = .running
        legacy.runner = first.name
        var assigned = HostRun(operation: operation, client: client)
        assigned.state = .running
        assigned.runner = first.name
        assigned.runnerID = first.id
        let report = RunReport(runs: [legacy, assigned], distributions: [archive])
        #expect(report.work(on: first).message(on: first.name, uncertain: true) ==
            "2 runs on Mini may stop. 1 archive on Mini may stop.")
        #expect(report.work(on: second).message(on: second.name, uncertain: true) ==
            "1 run on Mini may stop. 1 archive on Mini may stop.")
        #expect(report.work(on: ListedMac(id: UUID(), name: "Studio")).message() == nil)
    }

    @Test func removingACoordinatorWarnsUntilTheTestFlightUploadStarts() async throws {
        var report = RunReport(runs: [])
        let (host, endpoint, listener) = try await distributionListener { request, reply, _ in
            guard case .runs = request else { throw HostLinkError.unexpectedReply }
            try await reply(.runs(report))
        }
        defer { listener.cancel() }
        var archive = DistributionRun(plan: run().plan, operatorID: host.id)
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([host]))
        let client = PairedMacs(store: store, name: "Laptop", role: .client, browses: false)
        await client.checkStatus(of: host.id, at: endpoint)
        func impact(_ run: DistributionRun) async -> String? {
            report.distributions = [run]
            return await client.removalImpact(of: host.listed)
        }

        let warning = "1 TestFlight upload may stop."
        archive.runner = host.name
        #expect(await impact(archive) == nil)
        let runner = ListedMac(id: UUID(), name: host.name)
        let relay = client.macsManaged(by: host.id)
        #expect(await relay.removalImpact(of: runner) == "1 archive on Studio may stop.")
        archive.plan.delivery = .standard
        #expect(await impact(archive) == warning)
        archive.stage = .preparing
        #expect(await impact(archive) == warning)
        archive.stage = .sending
        #expect(await impact(archive) == nil)

        var other = run()
        other.plan.delivery = .internalOnly
        #expect(await impact(other) == nil)
        // This Mac can request an upload of another Mac's archive, even on the first attempt.
        other.stage = .preparing
        #expect(await impact(other) == warning)
        other.attempts = 1
        #expect(await impact(other) == warning)
        await client.shutDown()
    }

    @Test func archiveShowsWaitReasonsAndRunnerBeforeCompletion() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let coordinator = DistributionManager(root: root, service: service)
        var snapshots: [DistributionRun] = []
        service.observeProgress = { snapshots += coordinator.ledger.runs }
        try await coordinator.execute(run()) { _ in }
        service.observeProgress = nil
        #expect(snapshots.map(\.status) == ["Waiting for a runner", "Archiving"])
        #expect(snapshots.first?.waitingReasons == ["Studio is offline."])
        #expect(snapshots.last?.waitingReasons == nil)
        #expect(snapshots.last?.runner == "Private Mac")
        #expect(snapshots.last?.digest == nil)
        #expect(coordinator.ledger.runs.first?.status == "Archived")

        let waiting = RunBrowser.Item.distribution(try #require(snapshots.first))
        #expect(RunBrowser.Filter.allCases.filter { $0.includes(waiting) } == [.all, .active])
        #expect(waiting.row.status == "Waiting for a runner")
        #expect(waiting.matches("Waiting for a runner"))
        let building = RunBrowser.Item.distribution(try #require(snapshots.last))
        #expect(building.row.context == "Private Mac")
        #expect(building.matches("Private Mac"))
        #expect(!building.matches("Waiting for a runner"))
    }

    @Test func restartingInterruptsWaitingArchivesAndKeepsFinishedArchivesAvailable() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var waiting = run()
        waiting.waitingReasons = []
        var archived = run()
        archived.stage = .archived
        archived.digest = "digest"
        var preparing = run()
        preparing.stage = .preparing
        preparing.attempts = 2
        preparing.recover()
        #expect(preparing.stage == .failed && preparing.attempts == 3)
        let ledger = DistributionLedger(environments: [waiting.plan.environment], runs: [waiting, archived])
        try JSONEncoder().encode(ledger).write(to: root.appending(path: "Distribution.json"))
        var changes: [DistributionEvent] = []
        let restored = DistributionManager(root: root, service: Service(), audit: { changes.append($0) })
        #expect(changes.count == 1 && changes.first?.outcome == "interrupted")
        #expect(changes.first?.runID == waiting.id)
        _ = DistributionManager(root: root, service: Service(), audit: { changes.append($0) })
        #expect(changes.count == 1)
        #expect(restored.issue == nil)
        #expect(restored.ledger.runs.map(\.status) == ["Archive interrupted", "Archived"])
        #expect(restored.ledger.runs.first?.waitingReasons == nil)
        #expect(restored.ledger.runs.last?.canUpload == true)
    }

    @Test(arguments: [Service.Pause.waiting, .building, .preparing, .sending])
    private func onlyVisibleArchivesCanBeCancelledBeforeTransfer(_ pause: Service.Pause) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = DistributionLedger(environments: [environment()])
        try JSONEncoder().encode(ledger).write(to: root.appending(path: "Distribution.json"))
        let service = Service()
        service.pause = pause
        let coordinator = DistributionManager(root: root, service: service)
        let host = Host()
        let client = UUID()
        let other = UUID()
        host.paired = [client, other]
        let offer = try await coordinator.answer(.prepare(17), from: client, settings: host)
        #expect(host.activities.started == 0)
        var plan = try #require(offer.plan)
        plan.delivery = .standard
        let started = try await coordinator.answer(.start(plan), from: client, settings: host)
        #expect(started.runs.first?.isWaiting == true)
        try await waitUntil { service.paused }
        #expect(coordinator.pendingUploadClient == (pause == .sending ? nil : client))
        #expect(host.activities.active == 1)
        let request = DistributionRequest.cancel(plan.id)
        await #expect(throws: HostSettingsError.self) { try await coordinator.answer(request, from: UUID(), settings: host) }
        host.visible = false
        await #expect(throws: HostSettingsError.self) { try await coordinator.answer(request, from: client, settings: host) }
        host.visible = true
        if pause == .sending {
            await #expect(throws: HostSettingsError.self) { try await coordinator.answer(request, from: client, settings: host) }
            service.pause = nil
            try await waitUntil { coordinator.ledger.runs.first?.stage == .processing }
            #expect(service.uploads == 1)
            #expect(host.activities.started == 1 && host.activities.active == 0)
            return
        }
        host.excluded = other
        await #expect(throws: HostSettingsError.self) { try await coordinator.answer(request, from: other, settings: host) }
        host.excluded = nil
        let reply = try await coordinator.answer(request, from: other, settings: host)
        let cancelled = try #require(reply.runs.first)
        #expect(cancelled.status == (pause == .preparing ? "Upload cancelled" : "Archive cancelled"))
        #expect(cancelled.message?.contains("cancelled") == true)
        #expect(!cancelled.canCancel && !cancelled.stage.inProgress)
        #expect(cancelled.canUpload == (pause == .preparing))
        #expect(cancelled.cleanupWarning == "Cleanup deferred.")
        #expect(RunBrowser.Filter.allCases.filter { $0.includes(.distribution(cancelled)) } == [.all, .attention])
        #expect(service.uploads == 0)
        #expect(host.activities.started == 1 && host.activities.active == 0)
        let restored = DistributionManager(root: root, service: service)
        #expect(restored.ledger.runs.first?.status == cancelled.status)
        service.pause = nil
        let next = try await coordinator.answer(.prepare(17), from: client, settings: host)
        let proposal = try #require(next.plan)
        _ = try await coordinator.answer(.start(proposal), from: client, settings: host)
        try await waitUntil { coordinator.ledger.runs.first?.stage == .archived }
        #expect(coordinator.ledger.runs.first?.id == proposal.id)
        #expect(host.activities.started == 2 && host.activities.active == 0)
        if pause == .preparing {
            service.pause = .preparing
            _ = try await coordinator.answer(.upload(proposal.id, .standard), from: other, settings: host)
            try await waitUntil { service.paused }
            #expect(coordinator.pendingUploadClient == other)
            #expect(host.activities.started == 3 && host.activities.active == 1)
            await coordinator.shutdown()
            #expect(coordinator.pendingUploadClient == nil)
            #expect(host.activities.active == 0)
        }
    }

    @Test func archivePlansExpireWhenSigningChangesOrPreparationFails() async throws {
        var proposal = run().plan
        var hold = false
        var failed = false
        let (mac, endpoint, listener) = try await distributionListener { request, reply, _ in
            let request: DistributionRequest = switch request {
            case .distribution(let action), .keyRequest(_, .distribution(let action)): action
            default: throw HostLinkError.unexpectedReply
            }
            var report = DistributionReport(environments: [proposal.environment], runs: [])
            switch request {
            case .list: break
            case .prepare:
                try await waitUntil { !hold }
                if failed { return try await reply(.refused("Could not prepare")) }
                report.plan = proposal
            case .remove: report.environments = []
            default: throw HostLinkError.unexpectedReply
            }
            try await reply(.distribution(report))
        }
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([mac]))
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        defer { listener.cancel(); await client.shutDown() }
        await client.checkStatus(of: mac.id, at: endpoint)
        let model = ArchiveModel(coordinator: .remote(client, mac))
        model.repository = proposal.environment.id
        try await waitUntil { model.environment != nil && !model.fetching }
        #expect(!model.isPrepared)
        model.refresh()
        try await waitUntil { model.isPrepared }
        #expect(model.plan == proposal)

        proposal.environment.revision = UUID()
        proposal.environment.branch = "release"
        hold = true
        model.refresh()
        try await waitUntil { model.environment == proposal.environment }
        #expect(model.plan == nil && !model.isPrepared)
        hold = false
        try await waitUntil { model.isPrepared }
        #expect(model.plan == proposal)

        failed = true
        model.refresh()
        try await waitUntil { model.issue != nil }
        #expect(model.plan == nil && !model.isPrepared)
        failed = false
        model.refresh()
        try await waitUntil { model.isPrepared }
        let environment = proposal.environment
        try await model.changeSigning(.remove(environment.id, environment.revision), for: environment.id)
        #expect(model.environment == nil && model.plan == nil && !model.isPrepared)
    }

    @Test func theLocalArchiveOperatorSurvivesRelaunchWithoutAClientPairing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecretStore()
        func settings() -> HostSettingsModel {
            HostSettingsModel(installation: HostInstallation(homeDirectory: root),
                management: HostManagement(store: store, name: "Coordinator", advertises: false),
                managedMacs: PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false),
                installedXcodes: { [] })
        }
        let original = settings()
        defer { await closeAuditLogs(original) }
        let coordinator = CoordinatorSource.local(original)
        _ = try await coordinator.distribution(.list)
        let reopened = settings()
        defer { await closeAuditLogs(reopened) }
        #expect(reopened.management.clients.isEmpty)
        #expect(reopened.authorizesClient(coordinator.submitterID))
        #expect(!reopened.authorizesClient(UUID()))
    }

    @Test func archiveCountsOnceWhileTheCoordinatorChecksTheStartRequest() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = DistributionLedger(environments: [environment()])
        try JSONEncoder().encode(ledger).write(to: root.appending(path: "Distribution.json"))
        let service = Service()
        service.pause = .waiting
        let settings = HostSettingsModel(installation: HostInstallation(homeDirectory: root), installedXcodes: { [] })
        defer { await closeAuditLogs(settings) }
        settings.distribution = DistributionManager(root: root, service: service)
        let coordinator = settings.distribution
        let host = Host()
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let other = HostPairing(id: UUID(), name: "Other", key: Data())
        host.paired = [client.id, other.id]
        let jobs = ClientJobs()
        let offer = try await coordinator.answer(.prepare(17), from: client.id, settings: host)
        var plan = try #require(offer.plan)
        plan.delivery = .standard
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == nil)

        host.holdCommit = true
        let start = Task { try await coordinator.answer(.start(plan), from: client.id, settings: host) }
        let retry = Task { try await coordinator.answer(.start(plan), from: client.id, settings: host) }
        try await waitForObservation { host.activities.active == 2 }
        #expect(try settings.pauseForUpdate(UUID()) == .waiting)
        #expect(!settings.isPaused)
        let quitting = "1 archive will stop. Quitting stops runner services and VMs on this Mac."
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == quitting)
        #expect(settings.management.removalConsequence(of: client).hasPrefix("1 archive will stop. Laptop"))
        #expect(settings.management.removalConsequence(of: other).hasPrefix("Other can no longer connect"))
        retry.cancel()
        await #expect(throws: CancellationError.self) { try await retry.value }
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == quitting)
        host.holdCommit = false
        _ = try await start.value
        try await waitUntil { service.paused }
        #expect(try settings.pauseForUpdate(UUID()) == .waiting)
        #expect(!settings.isPaused)
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == quitting)
        #expect(settings.management.removalConsequence(of: client).hasPrefix("1 TestFlight upload will stop. Laptop"))
        await coordinator.shutdown()
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == nil)
    }

    @Test func archiveKeepsTheClientAwakeUntilTheReplyAndTheCoordinatorUntilShutdown() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = DistributionLedger(environments: [environment()])
        try JSONEncoder().encode(ledger).write(to: root.appending(path: "Distribution.json"))
        let service = Service()
        let coordinator = DistributionManager(root: root, service: service)
        let scheduler = HostPairingTests().managedMac(at: root)
        defer { await closeAuditLogs(scheduler) }
        scheduler.distribution = coordinator
        let (started, collecting) = AsyncStream<Void>.makeStream()
        let (transfer, finish) = AsyncStream<Void>.makeStream()
        defer {
            finish.finish()
            service.archive = nil
        }
        service.archive = { _, _, progress in
            try progress(.building("Private Mac"))
            #expect(scheduler.jobsPerMac == [scheduler.management.hostID: 1])
            try progress(.collecting)
            collecting.yield(())
            for await _ in transfer {}
            throw CancellationError()
        }
        let host = Host()
        let id = UUID()
        host.paired = [id]
        let activities = RunActivityCounter()
        let (mac, endpoint, listener) = try await distributionListener { request, reply, _ in
            let request: DistributionRequest = switch request {
            case .distribution(let action), .keyRequest(_, .distribution(let action)): action
            default: throw HostLinkError.unexpectedReply
            }
            if case .start = request { #expect(activities.active == 1) }
            let answer: HostLinkReply
            do { answer = .distribution(try await coordinator.answer(request, from: id, settings: host)) }
            catch { answer = .refused(error.localizedDescription) }
            try await reply(answer)
        }
        defer { listener.cancel() }
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([mac]))
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        await client.checkStatus(of: mac.id, at: endpoint)
        let offer = try await client.distribution(.prepare(17), on: mac, beginActivity: activities.begin)
        let plan = try #require(offer.plan)
        #expect(activities.started == 0 && host.activities.started == 0)

        service.onRead = { host.commit = "changed" }
        await #expect(throws: HostSettingsError.self) {
            try await client.distribution(.start(plan), on: mac, beginActivity: activities.begin)
        }
        #expect(activities.started == 1 && activities.active == 0)
        #expect(host.activities.started == 1 && host.activities.active == 0)
        service.onRead = nil
        host.commit = plan.commit
        _ = try await client.distribution(.start(plan), on: mac, beginActivity: activities.begin)
        let settings = try #require(client.settings(of: mac.id))
        #expect(settings.lastRuns.distributions?.map(\.id) == [plan.id])
        var results = started.makeAsyncIterator()
        try #require(await results.next() != nil)
        _ = try await client.distribution(.list, on: mac, beginActivity: activities.begin)
        #expect(settings.lastRuns.distributions?.first?.runner == "Private Mac")
        #expect(activities.started == 2 && activities.active == 0)
        #expect(host.activities.started == 2 && host.activities.active == 1)
        #expect(scheduler.jobsPerMac.isEmpty)
        await coordinator.shutdown()
        #expect(scheduler.jobsPerMac.isEmpty)
        #expect(host.activities.active == 0)
        _ = try await client.distribution(.list, on: mac, beginActivity: activities.begin)
        #expect(settings.lastRuns.distributions?.isEmpty == true)
        let restored = DistributionManager(root: root, service: service)
        #expect(restored.ledger.runs.first?.status == "Archive interrupted")
        await client.shutDown()
    }

    @Test(arguments: [false, true])
    func aRunnerCountsAnArchiveUntilItRepliesWithTheDigest(pausesWholeMac: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let contextPipe = root.appending(path: "context")
        let releasePipe = root.appending(path: "release")
        try #require(mkfifo(contextPipe.path, S_IRUSR | S_IWUSR) == 0)
        try #require(mkfifo(releasePipe.path, S_IRUSR | S_IWUSR) == 0)
        let descriptor = open(contextPipe.path, O_RDWR | O_NONBLOCK)
        try #require(descriptor >= 0)
        let contextInput = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let (contextOutput, contextContinuation) = AsyncStream<Data>.makeStream()
        contextInput.readabilityHandler = { contextContinuation.yield($0.availableData) }
        defer {
            contextInput.readabilityHandler = nil
            contextContinuation.finish()
            try? contextInput.close()
        }
        let activities = RunActivityCounter()
        var confirmation: String?
        let (runner, source, mac, endpoint, listener) = try await archiveRunner(at: root, activities: activities, script: """
        printf '%s\\n' "$XCODE_RUNNER_REMOTE_OPERATION_LEASE" > "\(contextPipe.path)"
        IFS= read -r released < "\(releasePipe.path)"
        app=App.xcarchive/Products/Applications/Project.app
        mkdir -p "$app"
        cat > "$app/Info.plist" <<'EOF'
        {
            CFBundleIdentifier = "app.test";
            CFBundleShortVersionString = "1.0";
            CFBundleVersion = "3";
            DTPlatformName = "iphoneos";
        }
        EOF
        """) { runner in
            confirmation = runner.quitConsequence(githubJobs: 0, clientJobs: ClientJobs())
            #expect(runner.management.stopManagementConsequence.hasPrefix("1 archive will stop."))
            do {
                #expect(try runner.updateNeedsExecution())
                #expect(try runner.pauseForUpdate(UUID()) == .waiting)
                #expect(try runner.installation.updatePauseID() == nil)
            } catch { Issue.record(error) }
        }
        defer {
            listener.cancel()
            _ = await listener.result
            await closeAuditLogs(runner)
        }
        try await runner.pool.configureHosted(.init(vmCount: 1, shareSimulatorSlots: true))
        var guest = try await runner.pool.reserveVM(1, forJob: false)
        try #require(guest != nil)
        var collecting = false
        let archive = Task {
            try await LocalDistributionService.remote(ArchiveJob(run().plan), source: source, to: root.appending(path: "result"),
                                                       mac: mac, endpoint: endpoint) { progress in
                if case .collecting = progress {
                    #expect(!collecting)
                    collecting = true
                    return
                }
                // An already accepted archive keeps its execution lease when its queue pauses.
                #expect(guest != nil)
                if pausesWholeMac { runner.setPaused(true) }
                else { runner.setWorkloadPaused(true, workload: .simulator) }
                guest = nil
            }
        }
        defer { archive.cancel(); _ = await archive.result }
        var line = Data()
        for await chunk in contextOutput {
            line.append(chunk)
            if line.contains(10) { break }
        }
        try #require(line.last == 10)
        let context = HostExecutionContext.operation(lease: URL(filePath: String(decoding: line.dropLast(), as: UTF8.self)))
        #expect(throws: (any Error).self) {
            try XcodeRunnerCLI.Host.Update.requireIndependentCaller(environment: context.environment, installation: HostInstallation(homeDirectory: root.appending(path: "Other")))
        }
        let release = try FileHandle(forWritingTo: releasePipe)
        try release.write(contentsOf: Data("release\n".utf8))
        try release.close()
        _ = try await archive.value
        #expect(collecting)
        try XcodeRunnerCLI.Host.Update.requireIndependentCaller(environment: context.environment, installation: runner.installation)
        #expect(guest == nil)
        #expect(confirmation == "1 archive will stop. Quitting stops runner services and VMs on this Mac.")
        try await waitForObservation { activities.active == 0 }
        #expect(runner.quitConsequence(githubJobs: 0, clientJobs: ClientJobs()) == nil)
        #expect(try !runner.updateNeedsExecution())
        let updateID = UUID()
        #expect(try runner.pauseForUpdate(updateID) == .acquired)
        try runner.finishUpdate(updateID)
        #expect(runner.installation.savedPaused == pausesWholeMac)
        #expect(runner.pausedWorkloads == (pausesWholeMac ? [] : [.simulator]))
        #expect(try runner.installation.updatePauseID() == nil)
    }

    @Test(arguments: [(false, false), (true, false), (true, true)])
    func archiveSchedulingWaitsForJobDefaultsDuringHostHandoff(restartBeforeRetry: Bool, staysOffline: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let helpers = HostPairingTests()
        let installation = HostInstallation(homeDirectory: root.appending(path: "Coordinator/Home"))
        let repository = GitHubRepository(id: 17, fullName: "owner/Project", isPrivate: true, visibility: "private")
        try GitHubHostConfiguration(repositories: [repository]).save(to: installation.hostRoot.appending(path: "github-host.json"))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(clientID: "app", account: .init(id: 1, login: "owner"),
            accessToken: "token", refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil)))
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: String(decoding: try JSONEncoder().encode(["repositories": [repository]]), as: UTF8.self))
        ])
        let client = await transport.client
        let github = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store))
        await github.restore()
        let coordinator = helpers.managedMac(named: "Coordinator", at: root.appending(path: "Coordinator"), github: { _ in github })
        let worker = helpers.managedMac(named: "Worker", at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        defer {
            await coordinator.managedMacs.shutDown()
            await coordinator.management.shutDown()
            await worker.management.shutDown()
        }
        coordinator.storageDidBecomeAvailable(try installation.initializeStorage())
        coordinator.hostState = .running
        try await coordinator.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        worker.hostState = .running
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let mac = try await helpers.pair(coordinator.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await coordinator.managedMacs.checkStatus(of: mac.id, at: try local(worker.management.managementPort))
        try await coordinator.saveJobOptions(.init([.environment: [.init(name: "LANG", value: "fr")]]))
        let id = UUID()
        try Data(("A" + id.uuidString).utf8).write(to: worker.installation.updateHandoffLock)
        let hold = try FileHandle(forUpdating: worker.installation.updateHandoffLock)
        defer { try? hold.close() }
        #expect(flock(hold.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let clock = ManualClock()
        let (waiting, signal) = AsyncStream<Void>.makeStream()
        let scheduled = Task {
            defer { signal.finish() }
            return try await HostLink.$clock.withValue(clock) {
                try await LocalDistributionService(settings: coordinator).schedule(run().plan,
                    tar: root.appending(path: "Source.tar.gz"), file: root.appending(path: "Result.zip")) { progress in
                    if case .waiting = progress { signal.yield(()) }
                    else { Issue.record("An archive started while its job defaults were held by an update") }
                }
            }
        }
        defer { scheduled.cancel() }
        var events = waiting.makeAsyncIterator()
        try #require(await events.next() != nil)
        if restartBeforeRetry {
            await worker.management.shutDown()
            try await clock.waitForTimer(after: .seconds(3))
            clock.advance(by: .seconds(3))
            #expect(await events.next() != nil, "An archive already queued at a busy worker must keep waiting while its listener restarts")
            if staysOffline {
                try await clock.waitForTimer(after: .seconds(3))
                clock.advance(by: RemoteOperation.keepaliveTimeout)
                await #expect(throws: HostSettingsError.self) { _ = try await scheduled.value }
                return
            }
        }
        scheduled.cancel()
        await #expect(throws: CancellationError.self) { _ = try await scheduled.value }
    }

    private func archiveRunner(at root: URL, activities: RunActivityCounter = RunActivityCounter(), script: String,
                               beforeFinish: @escaping @MainActor @Sendable (HostSettingsModel) -> Void = { _ in }) async throws
        -> (HostSettingsModel, URL, PairedMac, NWEndpoint, Task<Void, any Error>) {
        let installation = HostInstallation(homeDirectory: root)
        let runner = HostSettingsModel(installation: installation,
            management: HostManagement(store: MemorySecretStore(), name: "Studio", advertises: false),
            managedMacs: PairedMacs(store: MemorySecretStore(), name: "Studio", role: .coordinator, browses: false),
            installedXcodes: { [] }, beginActivity: activities.begin)
        runner.storageDidBecomeAvailable(try installation.initializeStorage())
        runner.hostState = .running
        try await runner.pool.configure(maximumConcurrentJobs: 1)
        let source = root.appending(path: "Source.tar.gz")
        try FileManager.default.createDirectory(at: root.appending(path: "Project/Project.xcodeproj"), withIntermediateDirectories: true)
        try await runFixtureTool("/usr/bin/tar", ["-czf", source.path, "-C", root.path, "Project"])
        let tool = root.appending(path: "xcodebuild")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let (mac, endpoint, listener) = try await distributionListener { request, reply, next in
            guard case .buildArchive(let job) = request else { throw HostLinkError.unexpectedReply }
            try await runner.acceptArchive(job, xcodebuild: tool.path, next: next) { response in
                #expect(activities.active == 1)
                if case .archiveEvent(.finished) = response { await beforeFinish(runner) }
                try await reply(response)
            }
        }
        return (runner, source, mac, endpoint, listener)
    }

    private func distributionListener(
        handle: @escaping @MainActor @Sendable (
            HostLinkRequest, _ reply: @escaping @Sendable (HostLinkReply) async throws -> Void,
            _ next: @escaping @Sendable () async throws -> HostLinkRequest
        ) async throws -> Void
    ) async throws -> (PairedMac, NWEndpoint, Task<Void, any Error>) {
        let pairing = HostPairing(id: UUID(), name: "Studio", key: Data(repeating: 1, count: 32))
        let mac = PairedMac(pairing: pairing, hostID: UUID())
        let key = try pairing.symmetricKey
        let (ports, port) = AsyncStream<NWEndpoint.Port>.makeStream()
        let listener = Task {
            try await HostLink.listen(key: key, identity: mac.id.uuidString, advertising: nil,
                                      ready: { port.yield($0) }, connected: { _ in }) { request, reply, next in
                try await handle(request, reply, next)
            }
        }
        var iterator = ports.makeAsyncIterator()
        let endpoint = try local(await iterator.next())
        return (mac, endpoint, listener)
    }

    @Test(arguments: [true, false])
    func remoteCancellationAndDisconnectStopTheBuildAndReleaseTheSlot(disconnect: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pids = root.appending(path: "pids")
        let activities = RunActivityCounter()
        let (runner, source, mac, endpoint, listener) = try await archiveRunner(at: root, activities: activities, script: """
        sleep 90 &
        echo "$$ $!" > '\(pids.path)'
        wait
        """)
        defer {
            listener.cancel()
            _ = await listener.result
            await closeAuditLogs(runner)
        }
        let key = try mac.pairing.symmetricKey
        let job = ArchiveJob(run().plan)
        #expect(activities.started == 0)
        var ended = false
        let build = Task {
            defer { ended = true }
            if disconnect {
                try await HostLink.exchange(with: endpoint, key: key, identity: mac.id.uuidString, forOperation: true) { link in
                    try await link.send(.buildArchive(job))
                    guard case .archiveEvent(.accepted) = try await link.receive() else { throw HostLinkError.unexpectedReply }
                    try await link.send(.archiveChunk(Data(contentsOf: source)))
                    try await link.send(.archiveChunk(Data()))
                    if case .archiveEvent(.finished(_, let failure)) = try await link.receive(), let failure { throw failure }
                }
            } else {
                _ = try await LocalDistributionService.remote(job, source: source, to: root.appending(path: "result"),
                                                              mac: mac, endpoint: endpoint) { _ in }
            }
        }
        defer { build.cancel() }
        try await waitUntil { ended || (try? String(contentsOf: pids, encoding: .utf8))?.contains(" ") == true }
        if ended { try await build.value }
        let processes = try String(contentsOf: pids, encoding: .utf8).split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        try #require(processes.count == 2)
        #expect(try await runner.pool.status()?.activeJobCount == 1)
        #expect(runner.management.stopManagementConsequence.hasPrefix("1 archive will stop."))
        #expect(activities.active == 1)
        build.cancel()
        if case .failure(let error) = await build.result {
            if !disconnect {
                let failure = try #require(error as? ArchiveFailure)
                #expect(failure.cleanupWarning == nil)
            }
        } else { Issue.record("The cancelled archive succeeded") }
        try await waitUntil { processes.allSatisfy { kill($0, 0) == -1 && errno == ESRCH } }
        // The runner releases its slot before it finishes sending the archive or the failure.
        try await waitForObservation { activities.active == 0 }
        #expect(try await runner.pool.status()?.activeJobCount == 0)
        #expect(activities.started == 1)
        #expect(!runner.management.stopManagementConsequence.contains("will stop"))
        let next = try await runner.archiveSlot()
        try await next.reservation.withDescriptor { descriptor in
            #expect(fcntl(descriptor, F_GETFD) == (FD_CLOEXEC | FD_CLOFORK))
        }
    }

    @Test func remoteCancellationTimesOutWhenTheRunnerStopsReadingTheCheckout() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Source.tar.gz")
        let file = try ArtifactStore.output(source)
        try file.truncate(atOffset: 64 * 1024 * 1024)
        try file.close()
        var receivedChunk = false
        var ended: ContinuousClock.Instant?
        let (mac, endpoint, listener) = try await distributionListener { request, reply, next in
            guard case .buildArchive = request else { throw HostLinkError.unexpectedReply }
            try await reply(.archiveEvent(.accepted))
            guard case .archiveChunk(let data) = try await next(), !data.isEmpty else { throw HostLinkError.unexpectedReply }
            receivedChunk = true
            // Keep the connection open without reading until the coordinator ends the transfer.
            try await waitUntil { ended != nil }
        }
        defer { listener.cancel() }
        let timeout = Duration.milliseconds(200)
        let build = Task {
            defer { ended = .now }
            return try await LocalDistributionService.remote(ArchiveJob(run().plan), source: source, to: root.appending(path: "result"),
                                                              mac: mac, endpoint: endpoint, cancellationTimeout: timeout) { _ in }
        }
        defer { build.cancel() }
        try await waitUntil { receivedChunk || ended != nil }
        try #require(receivedChunk)
        let start = ContinuousClock.now
        build.cancel()
        // Let the suite time limit interrupt the wait if the coordinator never stops the send.
        try await waitUntil { ended != nil }
        do {
            _ = try await build.value
            Issue.record("The cancelled archive succeeded")
        } catch let failure as ArchiveFailure {
            let elapsed = try #require(ended) - start
            #expect(elapsed >= timeout)
            #expect(failure.cleanupWarning == "Could not confirm that Studio stopped the archive. The Mac did not answer.")
        }
    }

    @Test func closingArchiveOutputCancelsThePendingRead() async throws {
        let pending = AsyncStream<Void>.makeStream()
        defer { pending.continuation.finish() }
        var started = false
        var cancelled = false
        var output: ArchiveOutputModel? = ArchiveOutputModel {
            started = true
            for await _ in pending.stream {}
            cancelled = Task.isCancelled
            return "Output"
        }
        weak let released = output
        try await waitUntil { started }
        output = nil
        try #require(released == nil)
        try await waitUntil { cancelled }
    }

    @Test func failedStepOutputSurvivesRemoteCleanupAndIsOnlyFetchedOnDemand() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appending(path: "workspace")
        let runnerActivity = RunActivityCounter()
        let (runner, source, mac, endpoint, listener) = try await archiveRunner(at: root, activities: runnerActivity, script: """
        pwd > '\(workspace.path)'
        echo "First line"
        printf 'TOKEN=%070000d\\n' 0
        echo 'Authorization: Bearer hiddenToken'
        echo '{"Authorization": "Basic hiddenValue"}'
        echo 'tool -H "Authorization: Basic hiddenValue"'
        echo 'tool --authorization hiddenValue'
        echo 'API_KEY=hiddenValue'
        echo 'PASSWORD=hiddenPassword'
        echo 'AWS_SECRET_ACCESS_KEY=hiddenSecret'
        echo 'AWS_ACCESS_KEY_ID=hiddenKey'
        echo 'GITHUB_TOKEN: hiddenToken'
        echo '"clientSecret": "hiddenSecret"'
        printf '%s\\n' 'API_KEY\\=hiddenValue' 'PASSWORD\\:hiddenPassword'
        echo 'tool --token=hiddenToken'
        echo 'tool --token hiddenToken'
        echo 'tool "--token" "hiddenToken"'
        echo "tool '--token-file' 'hiddenFile'"
        echo 'tool --aws-secret-access-key hiddenSecret'
        echo 'tool --auth-token hiddenToken'
        echo 'tool --password hiddenPassword'
        echo '-password hiddenPassword'
        echo 'tool --api-key hiddenKey'
        echo 'tool --client-secret hiddenSecret'
        echo 'https://user:hiddenPassword@example.org'
        echo '-----BEGIN PRIVATE KEY-----'
        echo 'hiddenKey'
        echo '-----END PRIVATE KEY-----'
        echo 'Building Project'
        echo 'tool -p argument'
        echo 'Project.swift:12: error: missing argument' >&2
        echo 'error: authorization failed' >&2
        echo "error: unexpected token '}'" >&2
        echo "expected ':' after token" >&2
        echo "cannot find 'secretKey' in scope" >&2
        echo '/Sources/TokenStore.swift:12:5: error: missing return' >&2
        exit 65
        """)
        defer {
            listener.cancel()
            _ = await listener.result
            await closeAuditLogs(runner)
        }
        let ledger = DistributionLedger(environments: [environment()])
        let file = root.appending(path: "Distribution.json")
        try JSONEncoder().encode(ledger).write(to: file)
        let host = Host()
        let client = UUID()
        host.paired = [client]
        let service = Service()
        service.archive = { plan, result, progress in
            try await LocalDistributionService.remote(ArchiveJob(plan), source: source, to: result, mac: mac, endpoint: endpoint) { event in
                #expect(host.activities.active == 1 && runnerActivity.active == 1)
                try progress(event)
            }
        }
        let coordinator = DistributionManager(root: root, service: service)
        let offer = try await coordinator.answer(.prepare(17), from: client, settings: host)
        let plan = try #require(offer.plan)
        _ = try await coordinator.answer(.start(plan), from: client, settings: host)
        try await waitUntil { coordinator.ledger.runs.first?.stage == .buildFailed }
        #expect(host.activities.started == 1 && host.activities.active == 0)
        try await waitForObservation { runnerActivity.active == 0 }
        #expect(runnerActivity.started == 1)
        let path = try String(contentsOf: workspace, encoding: .utf8).trimmingCharacters(in: .newlines)
        #expect(!FileManager.default.fileExists(atPath: path))
        let restored = DistributionManager(root: root, service: service)
        let list = try await restored.answer(.list, from: client, settings: host)
        let failed = try #require(list.runs.first)
        #expect(failed.stage == .buildFailed && failed.message?.contains("Archive failed") == true)
        #expect(failed.output?.step == "Archive" && failed.output?.truncated == true)
        #expect(failed.output?.text == nil)
        let history = RunReport(runs: [], distributions: restored.history(settings: host))
        for data in try [JSONEncoder().encode(list), JSONEncoder().encode(history)] {
            #expect(!String(decoding: data, as: UTF8.self).contains("missing argument"))
        }
        let reply = try await restored.answer(.output(failed.id), from: client, settings: host)
        let output = try #require(reply.output)
        #expect(try restored.output(for: failed.id, settings: host) == output)
        #expect(output.contains("Building Project") && output.contains("Project.swift:12: error: missing argument"))
        #expect(output.contains("tool -p argument"))
        #expect(output.contains("error: authorization failed"))
        #expect(output.contains("error: unexpected token '}'") && output.contains("expected ':' after token"))
        #expect(output.contains("cannot find 'secretKey' in scope"))
        #expect(output.contains("/Sources/TokenStore.swift:12:5: error: missing return"))
        #expect(!output.contains("First line") && !output.contains("hidden") && !output.contains("0000"))
        #expect(output.utf8.count <= 64 * 1024)
        await #expect(throws: HostSettingsError.self) { try await restored.answer(.output(failed.id), from: UUID(), settings: host) }
        host.visible = false
        #expect(throws: HostSettingsError.self) { try restored.output(for: failed.id, settings: host) }
        host.visible = true
        var saved = restored.ledger
        var recent = run()
        recent.stage = .archived
        saved.runs.insert(contentsOf: Array(repeating: recent, count: 200), at: 0)
        #expect(saved.history(for: [17]).last?.id == failed.id)
        saved = restored.ledger
        saved.runs[0].created = .distantPast
        try JSONEncoder().encode(saved).write(to: file)
        let expired = DistributionManager(root: root, service: service)
        #expect(throws: HostSettingsError.self) { try expired.output(for: failed.id, settings: host) }
        await expired.maintain()
        let removed = DistributionManager(root: root, service: service)
        #expect(removed.ledger.runs.first?.removed == true)
        #expect(removed.ledger.runs.first?.output == nil)
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("missing argument"))
    }

    @Test(arguments: [true, false])
    func truncatedTokenWithoutAnotherLineHasNoOutput(trailingNewline: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (runner, source, mac, endpoint, listener) = try await archiveRunner(at: root, script: """
        printf 'TOKEN=%070000d\(trailingNewline ? "\\n" : "")' 0
        exit 65
        """)
        defer {
            listener.cancel()
            _ = await listener.result
            await closeAuditLogs(runner)
        }
        do {
            _ = try await LocalDistributionService.remote(ArchiveJob(run().plan), source: source, to: root.appending(path: "result"),
                                                          mac: mac, endpoint: endpoint) { _ in }
            Issue.record("The failing archive succeeded")
        } catch let failure as ArchiveFailure {
            #expect(failure.message.contains("Archive failed"))
            #expect(failure.output == nil)
        }
    }

    @Test func failureOutputIsLimitedToUnsignedArchiveCommands() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "invalid")
        try Data("invalid".utf8).write(to: source)
        let lease = try FileHandle(forReadingFrom: source)
        defer { try? lease.close() }
        let tools = ArchiveTools(root: root, developer: nil, lease: lease.fileDescriptor)
        let plan = run().plan
        do {
            try await tools.archive(ArchiveJob(plan), source: source, zip: root.appending(path: "Archive.zip"), slot: lease.fileDescriptor)
            Issue.record("Invalid checkout accepted")
        } catch let failure as ArchiveFailure {
            let output = try #require(failure.output)
            #expect(output.step == "Open checkout")
            #expect(output.text?.isEmpty == false)
            #expect(!output.truncated)
        }
        await #expect(throws: HostSettingsError.self) { try await tools.prepareUpload(plan, zip: source) { Issue.record("Invalid archive reached signing.") } }
    }

    @Test func runnerRequestContainsNoSigningCredentialsOrProfiles() throws {
        var example = run()
        let env = example.plan.environment
        try env.validate()
        let job = ArchiveJob(example.plan)
        let request = try JSONEncoder().encode(HostLinkRequest.buildArchive(job))
        let text = String(decoding: request, as: UTF8.self)
        #expect(!text.contains(env.fingerprint))
        #expect(!text.contains(env.keyID))
        #expect(!text.contains("profile"))
        let root = FileManager.default.temporaryDirectory
        let args = try ArchiveTools.buildArguments(job, source: root, root: root)
        #expect(args.contains("CODE_SIGNING_ALLOWED=NO"))
        #expect(args.contains("-hideShellScriptEnvironment"))
        #expect(args.contains("CURRENT_PROJECT_VERSION=3"))
        #expect(throws: HostSettingsError.self) { _ = try ArchiveTools.exportOptions(example.plan) }
        example.plan.delivery = .internalOnly
        let data = try ArchiveTools.exportOptions(example.plan)
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["testFlightInternalTestingOnly"] as? Bool == true)
        #expect(plist["manageAppVersionAndBuildNumber"] as? Bool == false)
        #expect(plist["signingCertificate"] as? String == env.fingerprint)
        #expect(plist["destination"] as? String == "export")
    }

    @Test func checkoutRequiresCurrentPrivateIdentityAndExactBranch() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repositories/17", body: #"{"id":17,"full_name":"owner/Project","private":false,"visibility":"public"}"#),
            .init(path: "/repositories/17", body: #"{"id":17,"full_name":"owner/Project","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/17/branches/main", body: #"{"name":"main","commit":{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}"#)
        ])
        let githubClient = await transport.client
        let env = environment()
        await #expect(throws: HostSettingsError.self) { _ = try await githubClient.releaseCommit(env, accessToken: "token") }
        let sha = try await githubClient.releaseCommit(env, accessToken: "token")
        #expect(sha == run().plan.commit)
        #expect(await transport.requests.count == 3)
    }

    @Test func retryUsesTheOriginalArchiveAndChecksUnknownDelivery() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let settings = DistributionLedger(environments: [environment()])
        try JSONEncoder().encode(settings).write(to: root.appending(path: "Distribution.json"))
        let settingsHost = HostSettingsModel(installation: HostInstallation(homeDirectory: root),
            management: HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false),
            managedMacs: PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false), installedXcodes: { [] })
        defer { await closeAuditLogs(settingsHost) }
        let coordinator = DistributionManager(root: root, service: service, audit: settingsHost.recordDistribution)
        let host = Host()
        let client = UUID()
        let uploader = UUID()
        host.paired = [client, uploader]
        let offer = try await coordinator.answer(.prepare(17), from: client, settings: host)
        let plan = try #require(offer.plan)
        _ = try await coordinator.answer(.start(plan), from: client, settings: host)
        try await waitUntil { coordinator.ledger.runs.first?.stage == .archived }
        let archive = try #require(coordinator.ledger.runs.first)
        #expect(archive.canUpload && archive.stage == .archived)
        #expect(host.activities.started == 1 && host.activities.active == 0)
        #expect(archive.runner == "Private Mac")
        #expect(service.uploads == 0)
        #expect(try coordinator.ledger.nextNumber(for: plan.environment, latest: 2) == 4)
        service.refuse = true
        let upload = DistributionRequest.upload(archive.id, .standard)
        _ = try await coordinator.answer(upload, from: uploader, settings: host)
        try await waitUntil { coordinator.ledger.runs.first?.stage == .failed }
        let retry = try #require(coordinator.ledger.runs.first)
        #expect(retry.canUpload && retry.stage == .failed)
        #expect(host.activities.started == 2 && host.activities.active == 0)
        service.refuse = false
        service.disconnect = true
        service.pause = .sending
        _ = try await coordinator.answer(upload, from: uploader, settings: host)
        try await waitUntil { service.paused }
        #expect(host.activities.started == 3 && host.activities.active == 1)
        service.pause = .checking
        try await waitUntil { coordinator.ledger.runs.first?.stage == .unknown && service.paused }
        #expect(host.activities.active == 0)
        service.pause = nil
        try await waitUntil { !service.paused }
        let restored = DistributionManager(root: root, service: service, audit: settingsHost.recordDistribution)
        let unknown = try #require(restored.ledger.runs.first)
        #expect(!unknown.canUpload && unknown.stage == .unknown)
        await #expect(throws: HostSettingsError.self) { try await restored.answer(upload, from: client, settings: host) }
        let filter = AuditQuery(category: "distribution", operationID: archive.id.uuidString)
        guard case .audit(let pending) = await settingsHost.answerAudit(.list(filter)) else { throw HostLinkError.unexpectedReply }
        let trace = AuditTrace(events: pending.events.reversed(), gaps: pending.coverage.gaps)
        #expect(trace.attempts.count == 2 && trace.summary.outcome == "unknown")
        #expect(trace.events.contains { $0.event == "distribution.runnerSelected" && $0.actor == client.uuidString })
        #expect(trace.events.contains { $0.reason == "beforeTransfer" && $0.actor == uploader.uuidString })
        #expect(trace.events.contains { $0.reason == "transferUnconfirmed" && $0.details["attempt"] == "2" })
        func read(administrator: Bool, distributions: Set<String>) async throws -> AuditPage {
            let access = settingsHost.auditEvent("audit.read", category: "audit")
            return try await settingsHost.audit.answer(.list(filter), administrator: administrator, access: access, distributions: distributions) { true }
        }
        let hidden = try await read(administrator: true, distributions: [])
        #expect(hidden.events.isEmpty)
        let visible = try await read(administrator: false, distributions: ["17"])
        #expect(visible.events.count == pending.events.count)
        #expect(!String(decoding: try JSONEncoder().encode(visible), as: UTF8.self).contains("No certificate"))
        service.status = .init(id: "build", processing: "VALID", beta: "MISSING_EXPORT_COMPLIANCE")
        await restored.check(unknown)
        #expect(restored.ledger.runs.first?.stage == .compliance)
        service.status = .init(id: "build", processing: "VALID", beta: "READY_FOR_BETA_TESTING")
        let file = root.appending(path: "Distribution.json")
        let original = root.appending(path: "Saved.json")
        try FileManager.default.moveItem(at: file, to: original)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await restored.maintain()
        try await waitUntil { restored.issue != nil }
        guard case .audit(let failed) = await settingsHost.answerAudit(.list(filter)) else { throw HostLinkError.unexpectedReply }
        #expect(failed.events.first?.event == "distribution.saveProgress" && failed.events.first?.actor == "system")
        #expect(restored.ledger.runs.first?.stage == .compliance)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: original, to: file)
        await restored.maintain()
        try await waitUntil { restored.ledger.runs.first?.stage == .ready }
        #expect(restored.issue == nil)
        #expect(restored.ledger.runs.first?.stage == .ready)
        #expect(service.builds == 1 && service.uploads == 1)
        guard case .audit(let resolved) = await settingsHost.answerAudit(.list(filter)) else { throw HostLinkError.unexpectedReply }
        #expect(resolved.events.first?.actor == "system")
        #expect(resolved.events.first?.details["appleBuildID"] == "build")
        #expect(AuditTrace(events: resolved.events.reversed(), gaps: []).summary.outcome == "succeeded")
        #expect(host.activities.started == 3 && host.activities.active == 0)
    }

    @Test func retainedArchivesStayAvailableOutsideRecentHistory() throws {
        var archive = run()
        archive.stage = .archived
        archive.digest = "digest"
        var recent = run()
        recent.stage = .ready
        var ledger = DistributionLedger(runs: Array(repeating: recent, count: 200) + [archive])
        #expect(ledger.history(for: [17]).last?.id == archive.id)
        #expect(ledger.history(for: [17], now: archive.expires).count == 200)
        #expect(ledger.history(for: [18]).isEmpty)
        for stage: DistributionRun.Stage in [.preparing, .sending, .processing, .ready] {
            ledger.runs[200].stage = stage
            #expect(ledger.history(for: [17]).last?.id == archive.id)
        }
    }

    @Test func maintenanceRemovesOnlyExpiredArchivesAndRecoversAfterDeletion() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let coordinator = DistributionManager(root: root, service: service)
        let recent = run()
        var expired = run()
        expired.created = Date.distantPast
        try await coordinator.execute(recent) { _ in }
        try await coordinator.execute(expired) { _ in }
        let file = root.appending(path: "Distribution.json")
        let beforeCleanup = try Data(contentsOf: file)
        await coordinator.maintain()
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: expired.id.uuidString + ".zip").path))
        #expect(try Data(contentsOf: root.appending(path: recent.id.uuidString + ".zip")) == Data(recent.plan.commit.utf8))

        // Resume after a crash between deleting the archive and saving the ledger.
        try beforeCleanup.write(to: file, options: .atomic)
        let restored = DistributionManager(root: root, service: service)
        await restored.maintain()
        let saved = try JSONDecoder().decode(DistributionLedger.self, from: Data(contentsOf: file))
        #expect(saved.runs.filter(\.removed).map(\.id) == [expired.id])
        #expect(saved.runs.filter(\.canUpload).map(\.id) == [recent.id])
    }

    @Test func archiveExpiryRetriesWhenJobStorageReturns() async throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let storage = try installation.initializeStorage(at: root.appending(path: "Jobs"))
        let ledger = installation.hostRoot.appending(path: "Distribution")
        let manager = DistributionManager(root: ledger, service: Service(), archiveStorage: { storage })
        var expired = run()
        expired.created = Date.distantPast
        try await manager.execute(expired) { _ in }
        let zip = storage.directory.appending(path: "Archives.noindex").appending(path: expired.id.uuidString + ".zip")
        #expect(try Data(contentsOf: zip) == Data(expired.plan.commit.utf8))
        let offline = root.appending(path: "Offline")
        try files.moveItem(at: storage.directory, to: offline)
        await manager.maintain()
        #expect(manager.ledger.runs.first?.removed == false)
        #expect(manager.ledger.runs.first?.cleanupWarning != nil)
        #expect(!files.fileExists(atPath: storage.directory.path))
        // The empty mount point can outlive the disk.
        try files.createDirectory(at: storage.directory, withIntermediateDirectories: false)
        await manager.maintain()
        #expect(manager.ledger.runs.first?.removed == false)
        #expect(!files.fileExists(atPath: zip.deletingLastPathComponent().path))
        try files.removeItem(at: storage.directory)
        try files.moveItem(at: offline, to: storage.directory)
        await manager.maintain()
        #expect(manager.ledger.runs.first?.removed == true)
        #expect(!files.fileExists(atPath: zip.path))
    }

    @Test func integerBuildNumbersAdvancePastDottedBuilds() throws {
        let latest = try AppStoreConnect.buildNumberFloor("42.3.1")
        var env = environment()
        let ledger = DistributionLedger()
        #expect(try ledger.nextNumber(for: env, latest: latest) == 43)
        env.buildNumber = 44
        #expect(try ledger.nextNumber(for: env, latest: latest) == 44)
        env.buildNumber = 42
        #expect(throws: HostSettingsError.self) { _ = try ledger.nextNumber(for: env, latest: latest) }
    }

    @Test func changedArchiveCannotBeUploaded() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let coordinator = DistributionManager(root: root, service: service)
        let initial = run()
        try await coordinator.execute(initial) { _ in }
        try Data("replaced".utf8).write(to: root.appending(path: initial.id.uuidString + ".zip"))
        var item = try #require(coordinator.ledger.runs.first)
        item.stage = .preparing
        item.plan.delivery = .standard
        try await coordinator.execute(item) { _ in }
        #expect(service.uploads == 0)
        #expect(coordinator.ledger.runs.first?.message?.contains("changed") == true)
    }

    @Test func releasePermissionIsCheckedAfterSigningAndBeforeTransfer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let coordinator = DistributionManager(root: root, service: service)
        var initial = run()
        initial.plan.delivery = .standard
        var checks = 0
        try await coordinator.execute(initial) { _ in
            checks += 1
            if checks == 3 {
                let restored = DistributionManager(root: root, service: service)
                #expect(restored.ledger.runs.first?.canUpload == true)
                throw HostSettingsError("Unpaired during export")
            }
        }
        #expect(coordinator.ledger.runs.first?.stage == .failed)
        #expect(coordinator.ledger.runs.first?.message == "Unpaired during export")
        #expect(service.uploads == 0)
        var retry = try #require(coordinator.ledger.runs.first)
        retry.stage = .preparing
        service.denyTransfer = true
        try await coordinator.execute(retry) { _ in }
        #expect(coordinator.ledger.runs.first?.canUpload == true)
        #expect(coordinator.ledger.runs.first?.message == "Job stopped")
        #expect(service.uploads == 0)
    }

    @Test func anArchiveKeepsItsVersionAfterSettingsChange() throws {
        let item = run()
        var next = item.plan.environment
        next.revision = UUID()
        next.version = "2.0"
        next.retentionDays = 2
        next.keyID = "ROTATED"
        let resumed = try item.resumed(with: next, forUpload: true)
        #expect(resumed.environment.keyID == "ROTATED")
        #expect(resumed.version == item.plan.version)
        next.branch = "different"
        #expect(throws: HostSettingsError.self) { _ = try item.resumed(with: next, forUpload: true) }
        #expect(try item.resumed(with: next, forUpload: false).version == item.plan.version)
        next.appID = "4321"
        #expect(throws: HostSettingsError.self) { _ = try item.resumed(with: next, forUpload: false) }
    }

    @Test func interruptionAfterExportDoesNotAutomaticallyRepeatTheUpload() {
        var item = run()
        item.stage = .sending
        item.recover()
        #expect(item.stage == .unknown && !item.canUpload)
        #expect(TestFlightStatus(id: "1", processing: "VALID", beta: nil).stage == .processing)
    }

    @Test func legacyTestFlightKeysMergeOnlyWithMatchingMaterialAndStartWithoutGrants() async throws {
        let env = environment()
        let repo = GitHubRepository(id: env.id, fullName: env.repository, isPrivate: true, visibility: "private")
        let pem = Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
        let issuer = try #require(UUID(uuidString: env.issuerID))
        let legacy = MemorySecretStore()
        let primary = MemorySecretStore()
        let local = MemorySecretStore()
        let cloud = MemoryReleaseCloud()
        let keys = ReleaseKeychain(store: primary, localStore: local, cloud: cloud, distributionIdentities: { [env.fingerprint] })
        let original = try JSONEncoder().encode(StoreCredentials(app: env.appID, key: env.keyID, issuer: issuer, pem: pem))
        try legacy.write(original)
        let api = ReleaseKeyRequest.Material.notarization(keyID: env.keyID, issuerID: issuer, pem: pem)
        let record = try await keys.answer(.add(name: "Public release", material: api)) { [repo] }
        _ = try await keys.configureCloud(.enable, coordinator: "Coordinator") { nil }
        let migrated = try await keys.migrate(env, data: legacy.read())
        #expect(migrated.apiKey == record.saved)
        #expect(migrated.profiles == env.profiles)
        #expect(try await keys.migrate(env, data: legacy.read()) == migrated)
        #expect(local.writeCount == 1)
        #expect(legacy.read() == original)
        let report = try await keys.answer(.list) { [repo] }
        #expect(report.keys.count == 2)
        #expect(report.keys.allSatisfy { $0.permissions.isEmpty })
        await #expect(throws: HostSettingsError.self) { try await keys.access(migrated, upload: false, repository: repo, actor: 7) }
        let conflict = StoreCredentials(app: env.appID, key: env.keyID, issuer: issuer, pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        try legacy.write(JSONEncoder().encode(conflict))
        await #expect(throws: HostSettingsError.self) { try await keys.migrate(env, data: legacy.read()) }
        #expect(local.writeCount == 1)
        let failed = MemorySecretStore()
        failed.failWrites(with: CocoaError(.fileWriteNoPermission))
        let broken = ReleaseKeychain(store: MemorySecretStore(), localStore: failed, distributionIdentities: { [env.fingerprint] })
        await #expect(throws: CocoaError.self) { try await broken.migrate(env, data: legacy.read()) }
        #expect(try JSONDecoder().decode(StoreCredentials.self, from: #require(legacy.read())).pem == conflict.pem)
    }

    @Test func testFlightAccessAuditFollowsCommittedChanges() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = environment()
        let keys = ReleaseKeychain(store: MemorySecretStore(), localStore: MemorySecretStore(),
                                   distributionIdentities: { [original.fingerprint] })
        let credentials = StoreCredentials(app: original.appID, key: original.keyID, issuer: try #require(UUID(uuidString: original.issuerID)),
                                           pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        var entry = try await keys.migrate(original, data: JSONEncoder().encode(credentials))
        let file = root.appending(path: "Distribution.json")
        try JSONEncoder().encode(DistributionLedger(environments: [entry])).write(to: file)
        var events = [DistributionEvent]()
        let app = DistributionManager(root: root, service: Service(), keys: keys, audit: { events.append($0) })
        let paired = UUID(), admin = UUID()
        let host = Host()
        host.paired = [admin]
        entry.allowedMacs = [paired: Data(repeating: 7, count: 32)]
        host.admission = { throw HostSettingsError("The coordinator is being updated.") }
        await #expect(throws: HostSettingsError.self) {
            try await app.apply(entry, update: SigningUpdate(), settings: host, client: admin)
        }
        #expect(app.activeRequestCount == 0)
        host.admission = nil
        host.observeCommit = { #expect(app.activeRequestCount == 1) }
        try await app.apply(entry, update: SigningUpdate(), settings: host, client: admin)
        await #expect(throws: HostSettingsError.self) {
            try await app.apply(entry, update: SigningUpdate(), settings: host, client: admin)
        }
        host.admission = { throw HostSettingsError("The coordinator is being updated.") }
        #expect(throws: HostSettingsError.self) {
            try app.remove(#require(app.ledger.environments.first), settings: host, client: admin)
        }
        host.admission = nil
        try app.remove(#require(app.ledger.environments.first), settings: host, client: admin)
        let access = events.filter(\.restricted)
        #expect(access.map(\.action) == ["grantTestFlight", "revokeTestFlight"])
        let saved = try #require(events.first { $0.action == "saveEnvironment" && $0.outcome == "succeeded" }?.operationID)
        let removed = try #require(events.first { $0.action == "removeEnvironment" }?.operationID)
        #expect(saved != removed)
        #expect(access.compactMap(\.operationID) == [saved, removed])
        #expect(access.allSatisfy { $0.client == admin && $0.repository == original.id && $0.details == ["clientID": paired.uuidString] })
    }

    @Test func migratedHistorySurvivesRestartAndOnlyPendingBuildsShareAReadJob() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var first = run()
        first.stage = .sending
        first.plan.delivery = .internalOnly
        var other = first
        other.plan.id = UUID()
        other.stage = .processing
        var archive = first
        archive.plan.id = UUID()
        archive.stage = .archived
        archive.digest = "saved"
        let env = first.plan.environment
        let old = DistributionLedger(environments: [env], runs: [first, other, archive])
        try JSONEncoder().encode(old).write(to: root.appending(path: "Distribution.json"))
        let legacy = MemorySecretStore()
        let credentials = StoreCredentials(app: env.appID, key: env.keyID, issuer: try #require(UUID(uuidString: env.issuerID)),
                                           pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        let bytes = try JSONEncoder().encode(credentials)
        try legacy.write(bytes)
        let local = MemorySecretStore()
        let keys = ReleaseKeychain(store: MemorySecretStore(), localStore: local, distributionIdentities: { [env.fingerprint] })
        let service = Service()
        let coordinator = DistributionManager(root: root, service: service, keys: keys, legacyStore: { _ in legacy })
        await coordinator.migrateKeys()
        #expect(legacy.read() == nil)
        let current = try #require(coordinator.ledger.environments.first)
        #expect(current.apiKey != nil && current.distributionIdentity != nil)
        let reopened = DistributionManager(root: root, service: service, keys: keys, legacyStore: { _ in legacy })
        service.pause = .checking
        await reopened.maintain()
        try await waitUntil { service.paused }
        await reopened.maintain()
        service.pause = nil
        try await waitUntil { !service.paused }
        #expect(reopened.ledger.environments == [current])
        #expect(reopened.ledger.runs.map(\.stage) == [.unknown, .processing, .archived])
        #expect(reopened.ledger.runs.first?.plan.delivery == .internalOnly)
        #expect(reopened.ledger.runs.last?.canUpload == true)
        #expect(local.writeCount == 1)
        #expect(service.checked == [[first.id, other.id]])
        #expect(reopened.ledger.runs.first?.checkedAt != nil)

        // Simulate a restart after committing the new references but before cleanup.
        var pending = reopened.ledger
        pending.migratedCredentials = [env.id: Data(SHA256.hash(data: bytes))]
        let file = root.appending(path: "Distribution.json")
        try JSONEncoder().encode(pending).write(to: file)
        try legacy.write(Data("replacement".utf8))
        let interrupted = DistributionManager(root: root, service: service, keys: keys, legacyStore: { _ in legacy })
        await interrupted.migrateKeys()
        #expect(legacy.read() == Data("replacement".utf8))
        #expect(interrupted.setupWarning != nil)
        let host = Host()
        host.visible = false
        #expect(interrupted.issue(visibleTo: host) == nil)
        try legacy.write(bytes)
        let original = try #require(local.read())
        local.remove()
        await interrupted.migrateKeys()
        #expect(legacy.read() == bytes)
        try local.write(original)
        await interrupted.migrateKeys()
        #expect(legacy.read() == nil)
        #expect(interrupted.setupWarning == nil)
    }

    @Test func testFlightRequiresTheSameJobForBothKeysAndRechecksRevocation() async throws {
        let env = environment()
        let repo = GitHubRepository(id: env.id, fullName: env.repository, isPrivate: true, visibility: "private")
        let local = MemorySecretStore()
        let keys = ReleaseKeychain(store: MemorySecretStore(), localStore: local, cloud: MemoryReleaseCloud(), distributionIdentities: { [env.fingerprint] })
        var update = SigningUpdate()
        update.apiKey = Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
        let target = try await keys.register(env, update: update)
        let enabled = try await keys.configureCloud(.enable, coordinator: "Coordinator") { nil }
        #expect(enabled.keys.isEmpty)
        func allow(_ operation: KeyGrant.Operation, branch: String = "main", actor: Int = 42) async throws {
            let report = try await keys.answer(.list) { [repo] }
            let id = operation == .export ? target.distributionIdentity : target.apiKey
            let key = try #require(report.keys.first { $0.id == id })
            var grant = KeyGrant(operation, repository: repo, target: target)
            grant.branch = branch
            _ = try await keys.answer(.grant(key.id, key.revision, grant, login: "user"),
                                      resolve: { SigningUser(id: actor, login: $0, type: "User") }) { [repo] }
        }
        try await allow(.read, branch: "previous-default")
        try await allow(.read)
        let read = try await keys.access(target, upload: false, repository: repo, actor: 42, workflowBranch: "main")
        #expect(read.grant.branch == "main")
        #expect(read.keys.count == 1)
        let readSession = try await keys.store(for: target, access: read) {}
        #expect(throws: HostSettingsError.self) { try readSession.requireUpload(for: target) }
        await #expect(throws: HostSettingsError.self) { try await keys.value(for: read) }
        try await allow(.upload)
        try await allow(.export, branch: "other")
        try await allow(.export, actor: 7)
        await #expect(throws: HostSettingsError.self) { try await keys.access(target, upload: true, repository: repo, actor: 42) }
        try await allow(.export)
        let allowed = try await keys.access(target, upload: true, repository: repo, actor: 42)
        #expect(allowed.keys.count == 2)
        var upload = allowed.grant
        var export = try #require(allowed.keys.last?.permissions.last)
        upload.workflow = "caf\u{e9}.yml"
        export.workflow = "cafe\u{301}.yml"
        #expect(!upload.sameJob(as: export))
        await #expect(throws: CancellationError.self) {
            try await keys.store(for: target, access: allowed) { throw CancellationError() }
        }
        let api = try #require(allowed.keys.first)
        _ = try await keys.answer(.revoke(api.id, api.revision, allowed.grant.id)) { [repo] }
        await #expect(throws: HostSettingsError.self) { try await keys.store(for: target, access: allowed) {} }
        _ = try await keys.access(target, upload: false, repository: repo, actor: 42)
    }

    @Test func developmentSigningFollowsPrivateRepositoryGrantsWithoutSharingKeyMaterial() async throws {
        let repository = GitHubRepository(id: 1, fullName: "org/app", isPrivate: true, visibility: "private")
        let moved = GitHubRepository(id: 1, fullName: "other/app", isPrivate: true, visibility: "private")
        let publicRepo = GitHubRepository(id: 1, fullName: "org/app", isPrivate: false, visibility: "public")
        let store = MemorySecretStore()
        let keys = ReleaseKeychain(store: MemorySecretStore(), localStore: store, cloud: MemoryReleaseCloud())
        let (key, material) = try await keys.addDevelopmentFixture()
        let stored = try PropertyListEncoder().encode(material)
        #expect(try await keys.developmentGrant(for: repository.id, named: repository.fullName) == nil)
        await #expect(throws: HostSettingsError.self) {
            try await keys.answer(.grant(key.id, key.revision, KeyGrant(.development, repository: publicRepo), login: "")) { [publicRepo] }
        }
        let grant = KeyGrant(.development, repository: repository)
        let report = try await keys.answer(.grant(key.id, key.revision, grant, login: "")) { [repository] }
        let granted = try #require(report.keys.first)
        #expect(grant.auditFields["workflow"] == nil && grant.auditFields["branch"] == nil && grant.auditFields["environment"] == nil)
        let offered = try #require(try await keys.developmentGrant(for: repository.id, named: repository.fullName))
        #expect(try await keys.developmentRepository(repository.id, grant: offered) == repository)
        #expect(try await keys.developmentSigning(for: repository, grant: offered) == material)
        #expect(try await keys.developmentSigning(for: moved, grant: offered) == nil)
        #expect(try await keys.developmentSigning(for: publicRepo, grant: offered) == nil)
        #expect(try await keys.addingSecrets(to: RepositoryValues(), for: repository).secrets.isEmpty)
        #expect(!String(decoding: try JSONEncoder().encode(report), as: UTF8.self).contains(stored.base64EncodedString()))
        let next = try JSONDecoder().decode(DeveloperIdentity.self, from: Data(#"{"id":"two","name":"Test","teamID":"TEAM"}"#.utf8))
        var rotated = granted
        rotated.kind = .development(DevelopmentIdentity(certificate: next, profiles: material.identity.profiles))
        try await keys.saveLocal([.init(key: rotated, privateKey: nil)])
        #expect(try await keys.developmentSigning(for: repository, grant: offered) == nil)
        try await keys.saveLocal([.init(key: granted, privateKey: stored)])
        _ = try await keys.answer(.revoke(granted.id, granted.revision, grant.id)) { [repository] }
        #expect(try await keys.developmentSigning(for: repository, grant: offered) == nil)
    }

    private func developmentRegistry(local: MemorySecretStore, transport: @escaping ProvisioningClient.Transport) async throws
        -> (ReleaseKeychain, DevelopmentProvisioning.APIKey) {
        let keys = ReleaseKeychain(store: MemorySecretStore(), localStore: local, cloud: MemoryReleaseCloud(),
                                   identities: { [] }, transfer: { _ in throw CancellationError() }, install: { _, _ in },
                                   provisioningTransport: transport)
        let material = ReleaseKeyRequest.Material.notarization(keyID: "SERVICE", issuerID: UUID(),
                                                               pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        let report = try await keys.answer(.add(name: "Apple Services", material: material)) { [] }
        return try (keys, #require(report.keys.compactMap(DevelopmentProvisioning.APIKey.init).first))
    }

    @Test func developmentEnrollmentResumesItsSigningRequestAfterALostResponse() async throws {
        let local = MemorySecretStore()
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let requests = Mutex<[String]>([])
        let certificate = Mutex<Data?>(nil)
        let prefix = Mutex("TEAM")
        let (keys, api) = try await developmentRegistry(local: local) { request in
            let url = try #require(request.url)
            #expect(url.host == "api.appstoreconnect.apple.com")
            #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)
            let body: String
            switch (request.httpMethod, url.lastPathComponent) {
            case ("GET", "devices"):
                body = #"{"data":[{"id":"runner","attributes":{"name":"Office","udid":"private-udid"}}]}"#
            case ("GET", "bundleIds"):
                body = #"{"data":[{"id":"all","attributes":{"identifier":"*","seedId":"\#(prefix.withLock { $0 })"}}]}"#
            case ("GET", "certificates"):
                if let issued = certificate.withLock({ $0 }) {
                    body = #"{"data":[{"id":"issued","attributes":{"certificateContent":"\#(issued.base64EncodedString())"}}]}"#
                } else { body = #"{"data":[]}"# }
            case ("GET", "profiles"): body = #"{"data":[]}"#
            case ("POST", "certificates"):
                let data = try #require(request.httpBody)
                let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
                let attributes = try #require(json["data"]?["attributes"] as? [String: String])
                #expect(attributes["certificateType"] == "DEVELOPMENT")
                let csr = try #require(attributes["csrContent"])
                requests.withLock { $0.append(csr) }
                throw URLError(.networkConnectionLost)
            default: throw URLError(.badURL)
            }
            return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let devices = try await keys.answer(.developmentMacs(api)) { [] }
        let macs = try #require(devices.developmentMacs)
        #expect(macs.map(\.name) == ["Office"])
        #expect(!String(decoding: try JSONEncoder().encode(devices), as: UTF8.self).contains("private-udid"))
        var draft = ReleaseKeyEditorDraft()
        draft.name = "Tests"
        draft.source = .automaticDevelopment
        draft.team = "TEAM"
        draft.bundles = "app.test\napp.test.extension"
        draft.provisioningAPI = api
        draft.macs = macs
        let auditID = Mutex<UUID?>(nil)
        let first = try await keys.answer(draft.request(), committed: { _, _, id in auditID.withLock { $0 = id } }) { [] }
        let key = try #require(first.keys.first { $0.name == "Tests" })
        #expect(auditID.withLock { $0 } == key.id)
        #expect(key.provisioningIssue?.contains("certificates") == true)
        #expect(key.permissions.isEmpty)
        let entry = try #require(try await keys.localKeys().first)
        let secret = try #require(entry.pendingDevelopmentKey?.data)
        #expect(!String(decoding: try JSONEncoder().encode(first), as: UTF8.self).contains(secret.base64EncodedString()))
        let csr = try #require(requests.withLock { $0.first })
        try csr.write(to: root.appending(path: "request.pem"), atomically: true, encoding: .utf8)
        try await runFixtureTool("/usr/bin/openssl", ["req", "-in", "request.pem", "-verify", "-noout"], in: root)
        try await runFixtureTool("/usr/bin/openssl", ["genrsa", "-out", "issuer.pem", "2048"], in: root)
        try await runFixtureTool("/usr/bin/openssl", ["req", "-new", "-x509", "-key", "issuer.pem", "-subj", "/CN=Fixture",
                                                     "-days", "1", "-out", "issuer.crt"], in: root)
        try await runFixtureTool("/usr/bin/openssl", ["x509", "-req", "-in", "request.pem", "-CA", "issuer.crt", "-CAkey", "issuer.pem",
                                                     "-set_serial", "1", "-days", "365", "-outform", "DER", "-out", "issued.cer"], in: root)
        let leaf = try Data(contentsOf: root.appending(path: "issued.cer"))
        certificate.withLock { $0 = leaf }
        let restored = try DevelopmentProvisioning.SigningRequest(resuming: secret)
        #expect(restored.matches(leaf))
        async let firstImport = ReleaseIdentity.development(certificate: leaf, privateKey: secret, in: root)
        async let secondImport = ReleaseIdentity.development(certificate: leaf, privateKey: secret, in: root)
        let (archive, concurrent) = try await (firstImport, secondImport)
        #expect(!concurrent.data.isEmpty)
        var items: CFArray?
        let options: [CFString: Any] = [kSecImportExportPassphrase: archive.password, kSecImportToMemoryOnly: true]
        #expect(SecPKCS12Import(archive.data as CFData, options as CFDictionary, &items) == errSecSuccess)
        #expect(try FileManager.default.contentsOfDirectory(atPath: DevelopmentIdentity.registrationFolder(in: root).path).isEmpty)
        var edit = ReleaseKeyEditorDraft(key: key)
        edit.team = "CORRECTED"
        prefix.withLock { $0 = "CORRECTED" }
        let retry = try await keys.answer(edit.request()) { [] }
        let updated = try #require(retry.keys.first { $0.id == key.id })
        #expect(updated.provisioning?.team == "CORRECTED")
        // Reuse the matching private key, but never stage the fixture's untrusted certificate for a runner.
        #expect(requests.withLock { $0.count } == 1)
        #expect(updated.provisioningIssue?.contains("does not match") == true)
        #expect(try await keys.localKeys().first?.privateKey == nil)
        try await runFixtureTool("/usr/bin/openssl", ["x509", "-req", "-in", "request.pem", "-CA", "issuer.crt", "-CAkey", "issuer.pem",
                                                     "-set_serial", "2", "-days", "1", "-outform", "DER", "-out", "expiring.cer"], in: root)
        let expiring = try Data(contentsOf: root.appending(path: "expiring.cer"))
        certificate.withLock { $0 = expiring }
        let waiting = try await keys.answer(ReleaseKeyEditorDraft(key: updated).request()) { [] }
        let fresh = try #require(try await keys.localKeys().first?.pendingDevelopmentKey)
        #expect(requests.withLock { $0.count } == 2)
        #expect(fresh.data != secret)

        let otherIssuer = UUID()
        let apiKey = ReleaseKeyRequest.Material.notarization(keyID: "OTHER", issuerID: otherIssuer,
                                                             pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        let added = try await keys.answer(.add(name: "Other Team", material: apiKey)) { [] }
        var changed = ReleaseKeyEditorDraft(key: try #require(waiting.keys.first { $0.id == key.id }))
        changed.provisioningAPI = try #require(added.keys.compactMap(DevelopmentProvisioning.APIKey.init).first { $0.issuer == otherIssuer })
        changed.team = "OTHER"
        certificate.withLock { $0 = nil }
        let unverified = try await keys.answer(changed.request()) { [] }
        let checking = try #require(unverified.keys.first { $0.id == key.id })
        #expect(checking.provisioningIssue?.contains("Apple Developer team") == true)
        #expect(requests.withLock { $0.count } == 2)
        prefix.withLock { $0 = "OTHER" }
        _ = try await keys.answer(ReleaseKeyEditorDraft(key: checking).request()) { [] }
        let switched = try #require(try await keys.localKeys().first?.pendingDevelopmentKey)
        #expect(switched.issuer == otherIssuer)
        #expect(switched.data != fresh.data)
    }

    @Test func automaticDevelopmentChecksTheWholeProfileSetAndKeepsAValidIdentityOnOutage() async throws {
        let local = MemorySecretStore()
        let calls = Mutex(0)
        let (keys, api) = try await developmentRegistry(local: local) { request in
            let attempt = calls.withLock { $0 += 1; return $0 }
            let url = try #require(request.url)
            if (3...5).contains(attempt) {
                #expect(url.lastPathComponent == "devices")
                return (Data(#"{"data":[]}"#.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            return (Data("private Apple response".utf8), try #require(HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)))
        }
        let repo = GitHubRepository(id: 1, fullName: "owner/app", isPrivate: true, visibility: "private")
        let (registered, imported) = try await keys.addDevelopmentFixture()
        let now = Date()
        let nextMonth = now.addingTimeInterval(DevelopmentProvisioning.renewalInterval)
        let expiry = nextMonth.addingTimeInterval(3600)
        let certificate = try JSONDecoder().decode(DeveloperIdentity.self, from: Data(
            #"{"id":"one","name":"Development","teamID":"TEAM","expiration":\#(expiry.timeIntervalSinceReferenceDate)}"#.utf8))
        var key = registered
        key.provisioning = DevelopmentProvisioning(api: api, team: "TEAM", bundles: ["app.one", "app.two"],
                                                   macs: [.init(id: "runner", name: "Office", udid: "included")])
        key.grants = [KeyGrant(.development, repository: repo)]
        let host = DevelopmentIdentity.Profile(id: UUID(), bundle: "app.one", expires: .distantFuture)
        let initial = DevelopmentIdentity(certificate: certificate, profiles: [host])
        key.kind = .development(initial)
        #expect(!key.needsDevelopmentRenewal(at: now))
        #expect(key.needsDevelopmentRenewal(at: now.addingTimeInterval(3600)))
        let extensionProfile = DevelopmentIdentity.Profile(id: UUID(), bundle: "app.two", expires: nextMonth)
        let identity = DevelopmentIdentity(certificate: certificate, profiles: [host, extensionProfile])
        key.kind = .development(identity)
        #expect(key.needsDevelopmentRenewal(at: now))
        #expect(!key.hasUsableDevelopmentSigning(at: nextMonth))
        let stored = DevelopmentSigning(identity: identity, archive: imported.archive, profiles: imported.profiles)
        try await keys.saveLocal([.init(key: key, privateKey: try PropertyListEncoder().encode(stored))])
        for source in [ReleaseKeyEditorDraft.Source.developmentHere, .development] {
            var edit = ReleaseKeyEditorDraft(key: key)
            edit.source = source
            guard case .edit(_, _, _, .development(nil, let profiles)) = try edit.request() else {
                Issue.record("Turning off renewal should reuse the saved signing identity.")
                continue
            }
            #expect(profiles.isEmpty)
        }
        let grant = try #require(try await keys.developmentGrant(for: repo.id, named: repo.fullName))
        await #expect(throws: HostSettingsError.self) {
            try await keys.developmentSigning(for: repo, grant: grant, device: DevelopmentProvisioning.Mac.fingerprint("other"))
        }
        #expect(calls.withLock { $0 } == 0)
        #expect(try await keys.developmentSigning(for: repo, grant: grant, device: DevelopmentProvisioning.Mac.fingerprint("INCLUDED")) == stored)
        #expect(calls.withLock { $0 } == 1)
        let record = try #require(try await keys.localKeys().first)
        #expect(record.key.provisioningIssue?.contains("HTTP 403") == true)
        #expect(record.key.provisioningIssue?.contains("private Apple response") == false)
        await #expect(throws: GitHubError.self) {
            try await keys.developmentSigning(for: repo, grant: grant, device: DevelopmentProvisioning.Mac.fingerprint("INCLUDED")) {
                throw GitHubError.authenticationChanged
            }
        }
        // Editing the targets reveals a disabled Mac. A later outage must not restore the old profile.
        let current = try #require(record.key.provisioning)
        let picker = try await keys.answer(.developmentMacs(api)) { [repo] }
        #expect(picker.developmentMacs == [])
        #expect(try await keys.localKeys().first?.key.inactiveDevelopment == .profiles([host.id, extensionProfile.id]))
        try await keys.saveLocal([record])
        let policy = DevelopmentProvisioning(api: api, team: current.team, bundles: current.bundles + ["app.new"], macs: current.macs)
        await #expect(throws: HostSettingsError.self) {
            try await keys.answer(.edit(id: key.id, revision: record.key.revision, name: key.name,
                                        replacement: .automaticDevelopment(policy))) { [repo] }
        }
        let disabled = try #require(try await keys.localKeys().first?.key)
        #expect(disabled.provisioningIssue?.contains("no longer registered") == true)
        #expect(disabled.provisioning == current)
        #expect(disabled.inactiveDevelopment == .profiles([host.id, extensionProfile.id]))
        do {
            _ = try await keys.developmentSigning(for: repo, grant: grant, device: DevelopmentProvisioning.Mac.fingerprint("INCLUDED"))
            Issue.record("Signed with a disabled Mac.")
        } catch {
            #expect(error.localizedDescription.contains("no longer registered"))
        }
        await #expect(throws: HostSettingsError.self) {
            try await keys.developmentSigning(for: repo, grant: grant, device: DevelopmentProvisioning.Mac.fingerprint("INCLUDED"))
        }
        var expired = record
        let past = DevelopmentIdentity(certificate: certificate, profiles: [.init(id: UUID(), bundle: "*", expires: .distantPast)])
        expired.key.kind = .development(past)
        expired.privateKey = try PropertyListEncoder().encode(
            DevelopmentSigning(identity: past, archive: imported.archive, profiles: imported.profiles)
        )
        try await keys.saveLocal([expired])
        do {
            _ = try await keys.developmentSigning(for: repo, grant: grant, device: DevelopmentProvisioning.Mac.fingerprint("INCLUDED"))
            Issue.record("Issued an expired profile after renewal failed.")
        } catch {
            #expect(error.localizedDescription.contains("HTTP 403"))
        }
        let approval = try #require(key.permissions.first)
        let live = try #require(try await keys.localKeys().first?.key)
        _ = try await keys.answer(.revoke(live.id, live.revision, approval.id)) { [repo] }
        #expect(try await keys.developmentSigning(for: repo, grant: grant, device: DevelopmentProvisioning.Mac.fingerprint("INCLUDED")) == nil)
        #expect(calls.withLock { $0 } == 7)
    }

    @Test func anUnusableTeamKeyLeavesTheImportedIdentityAndItsGrantsIntact() async throws {
        let local = MemorySecretStore()
        let (keys, api) = try await developmentRegistry(local: local) { request in
            let url = try #require(request.url)
            #expect(request.httpMethod == "GET")
            return (Data(), try #require(HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)))
        }
        let repo = GitHubRepository(id: 1, fullName: "owner/app", isPrivate: true, visibility: "private")
        let (key, material) = try await keys.addDevelopmentFixture()
        let report = try await keys.answer(.grant(key.id, key.revision, KeyGrant(.development, repository: repo), login: "")) { [repo] }
        let saved = try #require(report.keys.first { $0.id == key.id })
        let offer = try #require(try await keys.developmentGrant(for: repo.id, named: repo.fullName))
        var editor = ReleaseKeyEditorDraft(key: saved)
        editor.source = .automaticDevelopment
        editor.provisioningAPI = api
        editor.bundles = "app.test"
        editor.macs = [.init(id: "runner", name: "Office", udid: "included")]
        let request = try editor.request()
        let before = local.read()
        await #expect(throws: HostSettingsError.self) { try await keys.answer(request) { [repo] } }
        #expect(local.read() == before)
        #expect(try await keys.developmentSigning(for: repo, grant: offer) == material)
    }

    enum SavedCertificate: CaseIterable {
        case active, deviceAlreadyDisabled, deviceDisabledBeforeImport, deviceDisabledDuringImport, reenabledAfterWaiting
        case revoked, revokedDuringProfileOutage, unknownTeam
    }

    @Test(arguments: SavedCertificate.allCases)
    func switchingToAutomaticSigningKeepsOnlyActiveSigningAssets(state: SavedCertificate) async throws {
        let attempts = Mutex<[String]>([])
        let deviceChecks = Mutex(0)
        let issuing = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        defer { finish.continuation.finish() }
        let (keys, api) = try await developmentRegistry(local: MemorySecretStore()) { request in
            let url = try #require(request.url)
            let body: String
            var status = 200
            switch (request.httpMethod, url.lastPathComponent) {
            case ("GET", "devices"):
                let index = deviceChecks.withLock { $0 += 1; return $0 }
                let disabled = state == .deviceAlreadyDisabled || (state == .reenabledAfterWaiting && index == 2) ||
                    ((state == .deviceDisabledDuringImport || state == .deviceDisabledBeforeImport) && attempts.withLock { !$0.isEmpty })
                let unaffected = #"{"id":"other","attributes":{"name":"Other","udid":"other"}}"#
                let runner = #"{"id":"runner","attributes":{"name":"Office","udid":"included"}}"#
                body = disabled ? #"{"data":[\#(unaffected)]}"# : #"{"data":[\#(unaffected),\#(runner)]}"#
            case ("GET", "bundleIds"):
                let prefix = state == .unknownTeam ? "OTHER" : "TEAM"
                body = #"{"data":[{"id":"app","attributes":{"identifier":"app.test","seedId":"\#(prefix)"}}]}"#
            case ("GET", "certificates"):
                if state == .reenabledAfterWaiting, deviceChecks.withLock({ $0 }) == 1 {
                    issuing.continuation.yield(())
                    for await _ in finish.stream {}
                    throw URLError(.notConnectedToInternet)
                }
                if state == .deviceDisabledBeforeImport {
                    attempts.withLock { $0.append("lookup") }
                    issuing.continuation.yield(())
                    for await _ in finish.stream {}
                    #expect(!Task.isCancelled)
                }
                body = [.active, .deviceDisabledDuringImport, .deviceDisabledBeforeImport, .deviceAlreadyDisabled, .reenabledAfterWaiting].contains(state)
                    ? #"{"data":[{"id":"current","attributes":{"certificateContent":"AQID"}}]}"# : #"{"data":[]}"#
            case ("GET", "profiles"):
                if state == .revokedDuringProfileOutage { throw URLError(.notConnectedToInternet) }
                body = #"{"data":[]}"#
            case ("POST", let resource):
                attempts.withLock { $0.append(resource) }
                if state == .deviceDisabledDuringImport {
                    issuing.continuation.yield(())
                    for await _ in finish.stream {}
                }
                status = 409
                body = "{}"
            default: throw URLError(.badURL)
            }
            return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
        }
        let repo = GitHubRepository(id: 1, fullName: "owner/app", isPrivate: true, visibility: "private")
        let (registered, imported) = try await keys.addDevelopmentFixture()
        var key = registered
        let fingerprint = DeveloperIdentity.fingerprint(of: Data([1, 2, 3]))
        let certificate = try JSONDecoder().decode(DeveloperIdentity.self, from: Data(
            #"{"id":"\#(fingerprint)","name":"Development","teamID":"TEAM","expiration":\#(Date.distantFuture.timeIntervalSinceReferenceDate)}"#.utf8))
        // A static import can hold separate profiles for multiple Macs.
        let identity = DevelopmentIdentity(certificate: certificate, profiles: [
            .init(id: UUID(), bundle: "*", expires: .distantFuture),
            .init(id: UUID(), bundle: "*", expires: .distantPast),
            .init(id: UUID(), bundle: "*", expires: .distantFuture),
        ])
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try await runFixtureTool("/usr/bin/openssl", ["req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                                                     "-subj", "/CN=Fixture", "-keyout", "profile.key", "-out", "profile.crt"], in: root)
        var files: [Data] = []
        for (index, profile) in identity.profiles.enumerated() {
            let values: [String: Any] = [
                "UUID": profile.id.uuidString, "ExpirationDate": profile.expires, "TeamIdentifier": ["TEAM"],
                "Entitlements": ["com.apple.application-identifier": "TEAM.*"], "DeveloperCertificates": [Data([1, 2, 3])],
                "ProvisionedDevices": index == 2 ? ["included", "disabled"] : ["included"], "IsXcodeManaged": index != 1,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
            try data.write(to: root.appending(path: "profile.plist"))
            try await runFixtureTool("/usr/bin/openssl", ["smime", "-sign", "-in", "profile.plist", "-signer", "profile.crt",
                                                         "-inkey", "profile.key", "-outform", "DER", "-out", "signed.cms", "-nodetach", "-binary"], in: root)
            files.append(try Data(contentsOf: root.appending(path: "signed.cms")))
        }
        let material = DevelopmentSigning(identity: identity, archive: imported.archive, profiles: files)
        key.kind = .development(identity)
        key.grants = [KeyGrant(.development, repository: repo)]
        try await keys.saveLocal([.init(key: key, privateKey: try PropertyListEncoder().encode(material))])
        let grant = try #require(try await keys.developmentGrant(for: repo.id, named: repo.fullName))
        let policy = DevelopmentProvisioning(api: api, team: "TEAM", bundles: ["app.test"],
                                             macs: [.init(id: "runner", name: "Office", udid: "included")])
        var earlier: Task<Void, any Error>?
        if state == .reenabledAfterWaiting {
            var prior = ReleaseKey(id: UUID(), revision: UUID(), name: "Pending", kind: .development(nil), localOnly: true)
            prior.provisioning = DevelopmentProvisioning(api: api, team: "TEAM", bundles: ["app.other"],
                                                        macs: [.init(id: "other", name: "Other", udid: "other")])
            let entry = ReleaseKeychain.Entry(key: prior)
            try await keys.saveLocal(keys.localKeys() + [entry])
            earlier = Task { try await keys.renewDevelopment(entry) }
            var requests = issuing.stream.makeAsyncIterator()
            _ = await requests.next(isolation: MainActor.shared)
        }
        let edit = ReleaseKeyRequest.edit(id: key.id, revision: key.revision, name: key.name, replacement: .automaticDevelopment(policy))
        let changing = Task { try await keys.answer(edit) { [repo] } }
        if let earlier {
            try await waitUntil { await keys.renewals.count == 2 }
            finish.continuation.finish()
            try await earlier.value
        }
        if state == .deviceDisabledDuringImport || state == .deviceDisabledBeforeImport {
            var requests = issuing.stream.makeAsyncIterator()
            _ = await requests.next(isolation: MainActor.shared)
            _ = try await keys.answer(.developmentMacs(api)) { [repo] }
            finish.continuation.finish()
        }
        let result = try await changing.value
        let saved = try #require(result.keys.first { $0.id == key.id })
        #expect(saved.provisioning == nil)
        let expected = switch state {
        case .active, .revoked: "HTTP 409"
        case .deviceAlreadyDisabled, .deviceDisabledBeforeImport, .reenabledAfterWaiting: "no longer registered"
        case .deviceDisabledDuringImport: "changed during renewal"
        case .revokedDuringProfileOutage: "Could not reach"
        case .unknownTeam: "Apple Developer team"
        }
        #expect(saved.provisioningIssue?.contains(expected) == true)
        #expect(saved.permissions == key.permissions)
        if state == .active || state == .unknownTeam {
            #expect(attempts.withLock { $0 } == (state == .active ? ["profiles"] : []))
            let usable = try #require(try await keys.developmentSigning(for: repo, grant: grant))
            if state == .active {
                #expect(usable.profiles == [files[0]])
                #expect(usable.identity.profiles == [identity.profiles[0]])
            } else {
                #expect(usable == material)
            }
        } else {
            let attempted: [String] = switch state {
            case .deviceDisabledBeforeImport: ["lookup"]
            case .deviceDisabledDuringImport: ["profiles"]
            case .revoked: ["certificates"]
            default: []
            }
            #expect(attempts.withLock { $0 } == attempted)
            await #expect(throws: HostSettingsError.self) {
                try await keys.developmentSigning(for: repo, grant: grant)
            }
        }
    }

    @Test func concurrentRenewalDoesNotRestoreARevokedPermission() async throws {
        let started = AsyncStream<Void>.makeStream()
        let joined = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        defer { finish.continuation.finish() }
        let calls = Mutex(0)
        let (keys, api) = try await developmentRegistry(local: MemorySecretStore()) { request in
            calls.withLock { $0 += 1 }
            started.continuation.yield(())
            for await _ in finish.stream {}
            throw URLError(.notConnectedToInternet)
        }
        let repo = GitHubRepository(id: 1, fullName: "owner/app", isPrivate: true, visibility: "private")
        let permission = KeyGrant(.development, repository: repo)
        let (registered, imported) = try await keys.addDevelopmentFixture()
        var key = registered
        key.provisioning = DevelopmentProvisioning(api: api, team: "TEAM", bundles: ["app.test"],
                                                   macs: [.init(id: "runner", name: "Office", udid: "included")])
        key.grants = [permission]
        try await keys.saveLocal([.init(key: key, privateKey: try PropertyListEncoder().encode(imported))])
        let offer = try #require(try await keys.developmentGrant(for: repo.id, named: repo.fullName))
        let first = Task { try await keys.developmentSigning(for: repo, grant: offer, device: DevelopmentProvisioning.Mac.fingerprint("included")) }
        var requests = started.stream.makeAsyncIterator()
        _ = await requests.next(isolation: MainActor.shared)
        let second = Task { try await keys.joinRenewal(for: repo, grant: offer, started: joined.continuation) }
        var secondRequest = joined.stream.makeAsyncIterator()
        _ = await secondRequest.next(isolation: MainActor.shared)
        _ = try await keys.answer(.revoke(key.id, key.revision, permission.id)) { [repo] }
        finish.continuation.finish()
        #expect(try await first.value == nil)
        #expect(try await second.value == nil)
        #expect(calls.withLock { $0 } == 1)
        #expect(try await keys.developmentGrant(for: repo.id, named: repo.fullName) == nil)
    }

    @Test(arguments: [true, false])
    func deviceListChangesInvalidateAnInFlightRenewalAndStaleEdit(disabledDuringEdit: Bool) async throws {
        let started = AsyncStream<Void>.makeStream()
        let finishEdit = AsyncStream<Void>.makeStream()
        let finishRenewal = AsyncStream<Void>.makeStream()
        defer { finishEdit.continuation.finish(); finishRenewal.continuation.finish() }
        let calls = Mutex(0)
        let (keys, api) = try await developmentRegistry(local: MemorySecretStore()) { request in
            let url = try #require(request.url)
            let enabled = #"{"data":[{"id":"runner","attributes":{"name":"Office","udid":"included"}}]}"#
            let body: String
            switch url.lastPathComponent {
            case "devices":
                let count = calls.withLock { $0 += 1; return $0 }
                if count == 1 {
                    started.continuation.yield(())
                    for await _ in finishEdit.stream {}
                }
                body = count == 2 || (count == 1 && !disabledDuringEdit) ? enabled : #"{"data":[]}"#
            case "certificates":
                started.continuation.yield(())
                for await _ in finishRenewal.stream {}
                #expect(Task.isCancelled)
                throw CancellationError()
            default: throw URLError(.badURL)
            }
            return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let repo = GitHubRepository(id: 1, fullName: "owner/app", isPrivate: true, visibility: "private")
        let (registered, material) = try await keys.addDevelopmentFixture()
        var key = registered
        let mac = DevelopmentProvisioning.Mac(id: "runner", name: "Office", udid: "included")
        let current = DevelopmentProvisioning(api: api, team: "TEAM", bundles: ["app.test"], macs: [mac])
        key.provisioning = current
        key.grants = [KeyGrant(.development, repository: repo)]
        try await keys.saveLocal([.init(key: key, privateKey: try PropertyListEncoder().encode(material))])
        let grant = try #require(try await keys.developmentGrant(for: repo.id, named: repo.fullName))
        let change = DevelopmentProvisioning(api: api, team: "TEAM", bundles: ["app.test", "app.extension"], macs: [mac])
        let request = ReleaseKeyRequest.edit(id: key.id, revision: key.revision, name: key.name, replacement: .automaticDevelopment(change))
        var requests = started.stream.makeAsyncIterator()
        let edit = Task { try await keys.answer(request) { [repo] } }
        _ = await requests.next(isolation: MainActor.shared)
        let test = Task { try await keys.developmentSigning(for: repo, grant: grant, device: mac.hardware) }
        _ = await requests.next(isolation: MainActor.shared)
        finishEdit.continuation.finish()
        await #expect(throws: HostSettingsError.self) { try await edit.value }
        if !disabledDuringEdit { _ = try await keys.answer(.developmentMacs(api)) { [repo] } }
        finishRenewal.continuation.finish()
        await #expect(throws: HostSettingsError.self) { try await test.value }
        let saved = try #require(try await keys.localKeys().first)
        #expect(saved.key.provisioning == current)
        #expect(saved.pendingProvisioning == nil)
        #expect(saved.key.inactiveDevelopment == .profiles(Set(material.identity.profiles.map(\.id))))
    }

    @Test func differentEnrollmentsForOneIssuerApplyInventoryInOrder() async throws {
        let ready = AsyncStream<Void>.makeStream()
        let joined = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let requests = Mutex<[String]>([])
        let (keys, api) = try await developmentRegistry(local: MemorySecretStore()) { request in
            let url = try #require(request.url)
            let index = requests.withLock { $0.append(url.lastPathComponent); return $0.count }
            let body: String
            switch url.lastPathComponent {
            case "devices": body = #"{"data":[{"id":"runner","attributes":{"name":"Office","udid":"included"}}]}"#
            case "certificates": body = #"{"data":[]}"#
            case "bundleIds":
                if index == 3 {
                    ready.continuation.yield(())
                    for await _ in release.stream {}
                }
                throw URLError(.notConnectedToInternet)
            default: throw URLError(.badURL)
            }
            return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let (template, material) = try await keys.addDevelopmentFixture()
        let app = GitHubRepository(id: 1, fullName: "owner/app", isPrivate: true, visibility: "private")
        let other = GitHubRepository(id: 2, fullName: "owner/other", isPrivate: true, visibility: "private")
        let mac = DevelopmentProvisioning.Mac(id: "runner", name: "Office", udid: "included")
        let entries = try [app, other].map { repo in
            var key = ReleaseKey(id: UUID(), revision: UUID(), name: repo.fullName, kind: template.kind, localOnly: true)
            key.provisioning = DevelopmentProvisioning(api: api, team: "TEAM", bundles: ["app.\(repo.id)"], macs: [mac])
            key.grants = [KeyGrant(.development, repository: repo)]
            return try ReleaseKeychain.Entry(key: key, privateKey: PropertyListEncoder().encode(material))
        }
        try await keys.saveLocal(entries)
        let first = try #require(try await keys.developmentGrant(for: app.id, named: app.fullName))
        let second = try #require(try await keys.developmentGrant(for: other.id, named: other.fullName))
        let one = Task { try await keys.developmentSigning(for: app, grant: first, device: mac.hardware) }
        var started = ready.stream.makeAsyncIterator()
        _ = await started.next(isolation: MainActor.shared)
        #expect(try await keys.localKeys().map(\.key.inactiveDevelopment) == [.certificate, .certificate])
        let two = Task { try await keys.joinRenewal(for: other, grant: second, started: joined.continuation) }
        var waiting = joined.stream.makeAsyncIterator()
        _ = await waiting.next(isolation: MainActor.shared)
        #expect(requests.withLock { $0 } == ["devices", "certificates", "bundleIds"])
        release.continuation.finish()
        await #expect(throws: HostSettingsError.self) { try await one.value }
        await #expect(throws: HostSettingsError.self) { try await two.value }
        #expect(requests.withLock { $0 } == ["devices", "certificates", "bundleIds", "devices", "certificates", "bundleIds"])
    }

    @Test func provisioningUsesRegisteredAppIDsAndOnlyTheChosenMacs() async throws {
        let api = try #require(DevelopmentProvisioning.APIKey(
            ReleaseKey(id: UUID(), revision: UUID(), name: "Apple", kind: .notarization(keyID: "SERVICE", issuerID: UUID()))))
        let policy = DevelopmentProvisioning(api: api, team: "TEAM", bundles: ["app.a", "app.test.extension"],
                                             macs: [.init(id: "runner", name: "Office", udid: "included")])
        let client = ProvisioningClient(transport: { request in
            let url = try #require(request.url)
            let body: String
            var status = 200
            switch (request.httpMethod, url.lastPathComponent) {
            case ("GET", "devices"):
                if url.query == "cursor=next" {
                    body = #"{"data":[{"id":"runner","attributes":{"name":"Office","udid":"included"}}]}"#
                } else {
                    body = #"{"data":[{"id":"other","attributes":{"name":"Laptop","udid":"unrelated"}}],"links":{"next":"https://api.appstoreconnect.apple.com/v1/devices?cursor=next"}}"#
                }
            case ("GET", "bundleIds"):
                body = #"{"data":[{"id":"wild","attributes":{"identifier":"app.*","seedId":"TEAM"}},{"id":"explicit","attributes":{"identifier":"app.a"}},{"id":"bundle","attributes":{"identifier":"app.test.*"}}]}"#
            case ("GET", "certificates"), ("GET", "profiles"): body = #"{"data":[]}"#
            case ("POST", "profiles"):
                let raw = try #require(request.httpBody)
                let json = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: [String: Any]])
                let attributes = try #require(json["data"]?["attributes"] as? [String: String])
                #expect(attributes["profileType"] == "MAC_APP_DEVELOPMENT")
                let links = try #require(json["data"]?["relationships"] as? [String: [String: Any]])
                #expect(links["bundleId"]?["data"] as? [String: String] == ["type": "bundleIds", "id": "explicit"])
                #expect(links["devices"]?["data"] as? [[String: String]] == [["type": "devices", "id": "runner"]])
                #expect(links["certificates"]?["data"] as? [[String: String]] == [["type": "certificates", "id": "cert"]])
                status = 201
                body = #"{"data":{"id":"created","attributes":{"profileContent":"AQID"}}}"#
            default: throw URLError(.badURL)
            }
            return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
        }, token: { "test" })
        let resources = try await policy.resolve(using: client, enabled: client.devices(), observe: { _ in },
                                                 verifyImport: { _ in Issue.record("No imported profiles") },
                                                 invalidateImport: { _ in Issue.record("No imported identity") })
        let host = try #require(resources.apps["app.a"])
        #expect(resources.apps["app.test.extension"]?.id == "bundle")
        let bytes = try await client.issueProfile(appID: host.id, certificate: "cert", devices: resources.devices.map(\.id))
        #expect(bytes == Data([1, 2, 3]))
    }

    @Test func macDevelopmentProfilesMatchTheSigningCertificateAndSurviveOverlappingTests() async throws {
        let certificate = Data([1, 2, 3])
        let profile = DevelopmentSigning.Profile(uuid: UUID().uuidString, teams: ["TEAM"], expires: .distantFuture,
            entitlements: .init(application: "TEAM.*"), certificates: [certificate], devices: ["runner"])
        #expect(try profile.summary(for: certificate, team: "TEAM").bundle == "*")
        #expect(profile.includes("RUNNER", at: .now))
        #expect(!profile.includes("other", at: .now))
        #expect(!profile.includes("runner", at: profile.expires))
        #expect(throws: HostSettingsError.self) { try profile.summary(for: Data([4]), team: "TEAM") }
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = DevelopmentSigning.Files(HostInstallation(homeDirectory: home))
        let folder = files.profiles
        let data = Data("fixture".utf8)
        let ready = AsyncStream<URL>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let first = Task {
            defer { ready.continuation.finish() }
            try await files.withProfiles([data]) {
                let paths = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                ready.continuation.yield(try #require(paths.first))
                var permit = finish.stream.makeAsyncIterator()
                _ = await permit.next()
            }
        }
        defer { first.cancel() }
        var paths = ready.stream.makeAsyncIterator()
        let original = try #require(await paths.next(isolation: MainActor.shared))
        await #expect(throws: CancellationError.self) {
            try await files.withProfiles([data, Data("extension".utf8)]) {
                #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
                finish.continuation.finish()
                try await first.value
                #expect(try Data(contentsOf: original) == data)
                throw CancellationError()
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.directory.path).isEmpty)
    }

    @Test func adminStartupSkipsActiveImportsAndRemovesAbandonedKeychains() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try DevelopmentIdentity.recoverRegistrations(temporaryDirectory: root)
        let folder = DevelopmentIdentity.registrationFolder(in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appending(component: UUID().uuidString + ".keychain-db")
        var temporary: SecKeychain?
        try #require(SecKeychainCreate(path.path, 4, "test", false, nil, &temporary) == errSecSuccess)
        let keychain = try #require(temporary)
        defer { if FileManager.default.fileExists(atPath: path.path) { SecKeychainDelete(keychain) } }
        do {
            let lock = open(folder.path, O_DIRECTORY | O_RDONLY)
            try #require(lock >= 0)
            defer { close(lock) }
            try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
            try DevelopmentIdentity.recoverRegistrations(temporaryDirectory: root)
            #expect(FileManager.default.fileExists(atPath: path.path))
        }
        try DevelopmentIdentity.recoverRegistrations(temporaryDirectory: root)
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }

    @Test func runnerRestartRemovesOnlyItsOwnDevelopmentSigningFiles() async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = DevelopmentSigning.Files(HostInstallation(homeDirectory: home))
        try await files.recover()
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: files.profiles, withIntermediateDirectories: true)
        let profile = "XcodeHomeCloud-\(UUID().uuidString).provisionprofile"
        let unmanaged = "XcodeHomeCloud-\(UUID().uuidString).provisionprofile"
        try Data().write(to: files.directory.appending(component: profile))
        try Data().write(to: files.profiles.appending(component: profile))
        try Data().write(to: files.profiles.appending(component: unmanaged))
        let path = files.directory.appending(component: UUID().uuidString + ".keychain-db")
        var temporary: SecKeychain?
        try #require(SecKeychainCreate(path.path, 4, "test", false, nil, &temporary) == errSecSuccess)
        let keychain = try #require(temporary)
        defer { if FileManager.default.fileExists(atPath: path.path) { SecKeychainDelete(keychain) } }
        try ReleaseIdentity.includeInSearchList(keychain)
        try await files.recover()
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.profiles.path) == [unmanaged])
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.directory.path).isEmpty)
        let listing = try await Subprocess.run(.path("/usr/bin/security"), arguments: ["list-keychains", "-d", "user"],
                                               output: .string(limit: 65536))
        #expect(!listing.standardOutput.contains(path.lastPathComponent))
    }

    @Test func disconnectedSigningCleanupRetriesOnlyTheInterruptedJobsFiles() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = HostPairingTests().managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let files = host.developmentSigningFiles
        let data = Data("fixture".utf8)
        do {
            try await files.withProfiles([data]) {
                let name = try #require(FileManager.default.contentsOfDirectory(atPath: files.profiles.path).first)
                let blocked = files.profiles.appending(component: name)
                try FileManager.default.removeItem(at: blocked)
                try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
                throw CancellationError()
            }
            Issue.record("Profile cleanup should have failed.")
        } catch let error as DevelopmentSigning.CleanupFailure {
            host.recordSigningCleanup(error)
        }
        await host.retrySigningCleanup()
        #expect(HostSettingsReport(host).storageError?.contains("Retrying") == true)
        #expect(throws: HostAvailability.self) { try host.jobStorage(for: .macOS, command: .xcode(.init(.test))) }
        let name = try #require(FileManager.default.contentsOfDirectory(atPath: files.profiles.path).first)
        try FileManager.default.removeItem(at: files.profiles.appending(component: name))
        try await files.withProfiles([data]) {
            await host.retrySigningCleanup()
            let stillActive = try FileManager.default.contentsOfDirectory(atPath: files.profiles.path)
            #expect(stillActive.count == 1 && !stillActive.contains(name))
        }
        #expect(host.developmentSigningCleanupError == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.directory.path).isEmpty)
    }

    @Test func startupWaitsForSigningCleanupAndRetriesWhenTheFileIsAvailable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = HostPairingTests().managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let files = host.developmentSigningFiles
        let name = "XcodeHomeCloud-\(UUID().uuidString).provisionprofile"
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        let marker = files.directory.appending(component: name)
        try Data().write(to: marker)
        let blocked = files.profiles.appending(component: name)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        async let recovery: Void = host.recoverDevelopmentSigningFiles()
        try await waitUntil { host.hostState == .waitingForStorage }
        #expect(host.storageError?.contains(name) == true)
        #expect(host.operations.storage == nil && !host.github.storageIsReady)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: blocked)
        try await recovery
        #expect(host.storageError == nil && host.hostState == .preparingStorage)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func sharedSecretReportsAreWriteOnlyAndPrivateRunsRequireExplicitAccess() async throws {
        let repo = GitHubRepository(id: 1, fullName: "org/app", isPrivate: true, visibility: "private")
        let publicRepo = GitHubRepository(id: 2, fullName: "org/tool", isPrivate: false, visibility: "public")
        let cloud = MemoryReleaseCloud()
        let keys = ReleaseKeychain(store: MemorySecretStore(), localStore: MemorySecretStore(), cloud: cloud)
        let report = try await keys.answer(.add(name: "CI", material: .shared("private-test-value"))) { [repo] }
        let key = try #require(report.keys.first)
        #expect(!String(decoding: try JSONEncoder().encode(report), as: UTF8.self).contains("private-test-value"))
        #expect(try await keys.addingSecrets(to: RepositoryValues(), for: repo).secrets.isEmpty)
        var grant = KeyGrant(.privateRun, repository: publicRepo)
        grant.alias = "DEPLOY_TOKEN"
        await #expect(throws: HostSettingsError.self) {
            try await keys.answer(.grant(key.id, key.revision, grant, login: "")) { [publicRepo] }
        }
        var local = KeyGrant(.privateRun, repository: repo)
        local.alias = "DEPLOY_TOKEN"
        let environment = RepositoryEnvironment(store: MemorySecretStore())
        var authorized = true
        await #expect(throws: HostSettingsError.self) {
            try await keys.repositoryEntries(.init(repository: repo, kind: .secret, action: .set("deploy_token", "value", replacing: false))) {
                guard authorized else { throw HostSettingsError("Repository deselected") }
                authorized = false
                return environment
            }
        }
        #expect(try environment.executionValues().secrets.isEmpty)
        for kind in [RepositoryKeyKind.secret, .variable] {
            _ = try await keys.repositoryEntries(.init(repository: repo, kind: kind, action: .set("deploy_token", "value", replacing: false))) { environment }
            await #expect(throws: HostSettingsError.self) {
                try await keys.answer(.grant(key.id, key.revision, local, login: ""), environment: environment) { [repo] }
            }
            _ = try await keys.repositoryEntries(.init(repository: repo, kind: kind, action: .remove("DEPLOY_TOKEN"))) { environment }
        }
        _ = try await keys.answer(.grant(key.id, key.revision, local, login: ""), environment: environment) { [repo] }
        for kind in [RepositoryKeyKind.secret, .variable] {
            await #expect(throws: HostSettingsError.self) {
                try await keys.repositoryEntries(.init(repository: repo, kind: kind, action: .set("deploy_token", "value", replacing: false))) { environment }
            }
        }
        #expect(try await keys.addingSecrets(to: RepositoryValues(), for: repo).secrets["DEPLOY_TOKEN"] == "private-test-value")
        #expect(try await keys.shared(repo, alias: "DEPLOY_TOKEN").isEmpty)
        _ = try await keys.configureCloud(.enable, coordinator: "First") { nil }
        cloud.installation.withLock { $0 = UUID() }
        await #expect(throws: HostSettingsError.self) { try await keys.addingSecrets(to: RepositoryValues(), for: repo) }
        #expect(try await keys.addingSecrets(to: RepositoryValues(), for: publicRepo).secrets.isEmpty)
    }

    @Test func releaseKeysShareOneRegistrationAndPreserveGrantsAcrossRotation() async throws {
        let store = MemorySecretStore()
        let registry = ReleaseKeychain(store: store)
        let app = GitHubRepository(id: 1, fullName: "owner/App", isPrivate: false, visibility: "public")
        let cli = GitHubRepository(id: 2, fullName: "owner/CLI", isPrivate: true, visibility: "private")
        let moved = GitHubRepository(id: 1, fullName: "other/App", isPrivate: false, visibility: "public")
        let issuer = UUID()
        let pem = Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
        let original = ReleaseKeyRequest.Material.notarization(keyID: "FIRST", issuerID: issuer, pem: pem)
        func apply(_ request: ReleaseKeyRequest) async throws -> ReleaseKey {
            let report = try await registry.answer(request, authorize: { [app, cli] })
            return try #require(report.keys.first)
        }
        let added = try await apply(.add(name: "Notary", material: original))
        #expect(added.repositories.isEmpty)
        await #expect(throws: HostSettingsError.self) { try await apply(.add(name: "Copy", material: original)) }
        await #expect(throws: HostSettingsError.self) {
            try await apply(.access(id: added.id, revision: added.revision, repository: moved, allow: true))
        }
        let first = try await apply(.access(id: added.id, revision: added.revision, repository: app, allow: true))
        let both = try await apply(.access(id: added.id, revision: first.revision, repository: cli, allow: true))
        var edit = ReleaseKeyEditorDraft(key: both)
        edit.selectAPIKey(Data(P256.Signing.PrivateKey().pemRepresentation.utf8), filename: "replacement.p8")
        #expect(throws: HostSettingsError.self) { try edit.request() }
        edit.keyID = "NEXT"
        let rotated = try await apply(edit.request())
        #expect(rotated.id == added.id)
        #expect(rotated.kind == .notarization(keyID: "NEXT", issuerID: issuer))
        #expect(rotated.allows(app) && rotated.allows(cli) && !rotated.allows(moved))
        await #expect(throws: HostSettingsError.self) { try await apply(.remove(id: both.id, revision: both.revision)) }
        let reopened = ReleaseKeychain(store: store)
        let result = try await reopened.answer(.access(id: rotated.id, revision: rotated.revision, repository: app, allow: false),
                                               authorize: { [cli] })
        let active = try #require(result.keys.first)
        #expect(active.repositories == [cli])
        let removed = try await reopened.answer(.remove(id: active.id, revision: active.revision), authorize: { [cli] })
        #expect(removed.keys.isEmpty && store.read() == nil)
    }

    @Test func repositoryDistributionRegistersAndGrantsTogetherAndCompletesPartialAccess() async throws {
        let store = MemorySecretStore()
        let repo = GitHubRepository(id: 1, fullName: "owner/App", isPrivate: false, visibility: "public")
        let user = SigningUser(id: 7, login: "owner", type: "User")
        let certificate = try JSONDecoder().decode(DeveloperIdentity.self, from: Data(
            #"{"id":"a","name":"Developer ID","selector":"a","teamID":"TEAM","expiration":100}"#.utf8))
        let keys = ReleaseKeychain(store: store, cloud: MemoryReleaseCloud(), identities: { [certificate] },
            transfer: { ReleaseIdentity(data: Data($0.utf8), password: "fixture") },
            install: { _, _ in Issue.record("Already installed.") })
        let api = ReleaseKeyRequest.Material.notarization(keyID: "TEST", issuerID: UUID(),
            pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        let fresh = DistributionAccess(repository: repo, account: user, destination: .release(
            identity: .register(name: "Developer ID", material: .installed(fingerprint: "a")),
            api: .register(name: "API", material: api)))
        let request = try JSONDecoder().decode(ReleaseKeyRequest.self, from: JSONEncoder().encode(ReleaseKeyRequest.allowDistribution(fresh)))
        await #expect(throws: HostSettingsError.self) {
            try await keys.answer(request, resolve: { _ in user }) { [] }
        }
        await #expect(throws: HostSettingsError.self) {
            try await keys.answer(request, resolve: { SigningUser(id: 9, login: $0, type: "User") }) { [repo] }
        }
        #expect(store.read() == nil)
        let report = try await keys.answer(request, resolve: { _ in user }) { [repo] }
        let identity = try #require(report.keys.first { $0.name == "Developer ID" })
        let notary = try #require(report.keys.first { $0.name == "API" })
        let grant = try #require(identity.permissions.first)
        #expect(try await keys.signingKey(for: repo, team: "TEAM").signing?.users == [user])
        func complete(_ identity: ReleaseKey) async throws -> ReleaseKeyReport {
            let access = DistributionAccess(repository: repo, account: user, destination: .release(
                identity: .existing(id: identity.id, revision: identity.revision),
                api: .existing(id: notary.id, revision: notary.revision)))
            return try await keys.answer(.allowDistribution(access), resolve: { _ in user }) { [repo] }
        }
        let partial = try await keys.answer(.revoke(identity.id, identity.revision, grant.id)) { [repo] }
        await #expect(throws: HostSettingsError.self) { try await complete(identity) }
        await #expect(throws: HostSettingsError.self) { try await keys.signingKey(for: repo, team: "TEAM") }
        let current = try #require(partial.keys.first { $0.id == identity.id })
        let updated = try await complete(current)
        #expect(updated.keys.contains(notary))
        let restored = try #require(updated.keys.first { $0.id == identity.id })
        #expect(restored.permissions.count == 1)
        #expect(try await complete(restored).keys == updated.keys)
        #expect(try await keys.signingKey(for: repo, team: "TEAM").signing?.users == [user])
        let disabled = try await keys.answer(.automatic(id: notary.id, revision: notary.revision, team: nil)) { [repo] }
        let unpaired = try #require(disabled.keys.first { $0.id == notary.id })
        #expect(unpaired.signing == nil)
        #expect(unpaired.releasePermissions(with: restored, team: "TEAM").map(\.repository) == [repo])
        #expect(unpaired.releasePermissions(with: current, team: "TEAM").isEmpty)
        let restore = DistributionAccess(repository: repo, account: user, destination: .release(
            identity: .existing(id: restored.id, revision: restored.revision),
            api: .existing(id: unpaired.id, revision: unpaired.revision)))
        let resumed = try await keys.answer(.allowDistribution(restore), resolve: { _ in user }) { [repo] }
        #expect(resumed.keys.contains(restored))
        #expect(resumed.keys.filter { restore.references($0.id) }.count == 2)
        let events = resumed.keys.flatMap { $0.restoredPermissionDetails(previous: disabled.keys) }
        #expect(events.count == 1)
        #expect(events.first?["repositoryID"] == "1" && events.first?["userID"] == "7")
        #expect(events.first?["api"] == notary.id.uuidString && events.first?["identity"] == restored.id.uuidString)
    }

    @Test func repositoryTestFlightGrantsUseTheReviewedAppAndDefaultBranch() async throws {
        let env = environment()
        let repo = GitHubRepository(id: env.id, fullName: env.repository, isPrivate: true, visibility: "private")
        let user = SigningUser(id: 42, login: "owner", type: "User")
        let keys = ReleaseKeychain(store: MemorySecretStore(), localStore: MemorySecretStore(),
                                   cloud: MemoryReleaseCloud(), distributionIdentities: { [env.fingerprint] })
        var update = SigningUpdate()
        update.apiKey = Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
        let target = try await keys.register(env, update: update)
        let initial = try await keys.answer(.list) { [repo] }
        let signing = try #require(initial.keys.first { $0.id == target.distributionIdentity })
        var custom = KeyGrant(.export, repository: repo, target: target)
        custom.workflow = "ios.yaml"
        custom.environment = "ios-distribution"
        custom.branch = "stable"
        let report = try await keys.answer(.grant(signing.id, signing.revision, custom, login: user.login),
                                           resolve: { _ in user }) { [repo] }
        let identity = try #require(report.keys.first { $0.id == target.distributionIdentity })
        let api = try #require(report.keys.first { $0.id == target.apiKey })
        #expect(api.matches(target) && identity.matches(target))
        var replaced = target
        replaced.fingerprint = "other"
        replaced.keyID = "OTHER"
        #expect(!api.matches(replaced) && !identity.matches(replaced))
        let access = DistributionAccess(repository: repo, account: user, destination: .testFlight(
            target, branch: "stable", identityRevision: identity.revision, apiRevision: api.revision))
        var conflicting = api
        var upload = KeyGrant(.upload, repository: repo, target: target)
        upload.branch = "stable"
        upload.user = user
        conflicting.grants = [upload]
        #expect(throws: HostSettingsError.self) { try access.grants(team: target.teamID, keys: [identity, conflicting]) }
        let saved = try await keys.answer(.allowDistribution(access), resolve: { _ in user }) { [repo] }
        #expect(saved.keys.flatMap(\.permissions).count == 3)
        #expect(saved.keys.contains(identity))
        let savedAPI = try #require(saved.keys.first { $0.id == api.id })
        let changes = savedAPI.addedPermissionDetails(since: api)
        #expect(changes.count == 2)
        #expect(changes.contains { $0["workflow"] == "ios.yaml" && $0["environment"] == "ios-distribution" &&
            $0["branch"] == "stable" && $0["userID"] == "42" && $0["keyID"] == api.id.uuidString })
        #expect(identity.addedPermissionDetails(since: identity).isEmpty)
        for upload in [false, true] {
            let allowed = try await keys.access(target, upload: upload, repository: repo, actor: user.id, workflowBranch: "stable")
            #expect(allowed.grant.operation == (upload ? .upload : .read))
            #expect(allowed.grant.workflow == (upload ? "ios.yaml" : "testflight-read.yml"))
            #expect(allowed.grant.environment == (upload ? "ios-distribution" : "testflight-read"))
            await #expect(throws: HostSettingsError.self) {
                try await keys.access(target, upload: upload, repository: repo, actor: user.id, workflowBranch: "main")
            }
        }
    }

    @Test func automaticSigningUsesOneTeamKeyAndCurrentAccountGrants() async throws {
        let store = MemorySecretStore()
        let repository = GitHubRepository(id: 1, fullName: "owner/Tool", isPrivate: false, visibility: "public")
        let material = ReleaseKeyRequest.Material.notarization(keyID: "TEST", issuerID: UUID(),
                                                               pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        let identities = try JSONDecoder().decode([DeveloperIdentity].self, from: Data("""
        [{"id":"a","name":"Old","selector":"a","teamID":"TEAM","expiration":100},
         {"id":"b","name":"New","selector":"b","teamID":"TEAM","expiration":200},
         {"id":"c","name":"Other","selector":"c","teamID":"OTHER","expiration":300}]
        """.utf8))
        #expect(DeveloperIdentity.preferred(for: "TEAM", in: identities)?.id == "b")
        let canSign = Mutex(false)
        let registry = ReleaseKeychain(store: store, cloud: MemoryReleaseCloud(), identities: { identities },
            transfer: { ReleaseIdentity(data: Data($0.utf8), password: "fixture") },
            install: { _, _ in Issue.record("Already installed.") },
            checkSigning: { archive, selector in
                #expect(archive.data == Data("b".utf8) && selector == "b")
                if !canSign.withLock({ $0 }) { throw HostSettingsError("Test signing failed.") }
            })
        func change(_ request: ReleaseKeyRequest) async throws -> ReleaseKey {
            let report = try await registry.answer(request, resolve: { login in
                SigningUser(id: 7, login: login, type: "User")
            }, authorize: { [repository] })
            return try #require(report.keys.first)
        }
        var key = try await change(.add(name: "Key", material: material))
        key = try await change(.access(id: key.id, revision: key.revision, repository: repository, allow: true))
        await #expect(throws: HostSettingsError.self) { try await registry.signingKey(for: repository, team: "TEAM") }
        let revision = key.revision
        let id = key.id
        await #expect(throws: HostSettingsError.self) { try await change(.automatic(id: id, revision: revision, team: "TEAM")) }
        let report = try await registry.answer(.add(name: "Selected", material: .installed(fingerprint: "a")), authorize: { [repository] })
        let identity = try #require(report.keys.last)
        key = try await change(.pin(id, revision, identity: identity.id))
        #expect(key.signing?.identity == identity.id)
        let entries = try JSONDecoder().decode([ReleaseKeychain.Entry].self, from: #require(store.read()))
        #expect(entries.first?.localIdentity?.fingerprint == "a")
        key = try await change(.grant(id, key.revision, KeyGrant(.notarize, repository: repository), login: "owner"))
        await #expect(throws: HostSettingsError.self) { try await registry.signingKey(for: repository, team: "TEAM") }
        _ = try await change(.grant(identity.id, identity.revision, KeyGrant(.sign, repository: repository), login: "owner"))
        let restored = try await ReleaseKeychain(store: store).signingKey(for: repository, team: "TEAM")
        #expect(restored.signing?.users.map(\.id) == [7])
        await #expect(throws: HostSettingsError.self) { try await registry.signingKey(for: repository, team: "OTHER") }
        let renamed = GitHubRepository(id: 1, fullName: "other/Tool", isPrivate: false, visibility: "public")
        await #expect(throws: HostSettingsError.self) { try await registry.signingKey(for: renamed, team: "TEAM") }
        let current = try await registry.answer(.list) { [repository] }
        let signing = try #require(current.keys.first { $0.id == identity.id })
        _ = try await change(.edit(id: signing.id, revision: signing.revision, name: signing.name,
                                   replacement: .installed(fingerprint: "b")))
        let updated = try JSONDecoder().decode([ReleaseKeychain.Entry].self, from: #require(store.read()))
        #expect(updated.first?.localIdentity?.fingerprint == "b")
        #expect(try await registry.signingKey(for: repository, team: "TEAM").signing?.identity == signing.id)
        let permission = try #require(key.permissions.first)
        let latest = try #require(updated.first?.key)
        _ = try await change(.revoke(id, latest.revision, permission.id))
        let renewed = try #require(updated.last?.key)
        _ = try await change(.remove(id: renewed.id, revision: renewed.revision))
        let remaining = try JSONDecoder().decode([ReleaseKeychain.Entry].self, from: #require(store.read()))
        #expect(remaining.first?.localIdentity == nil && remaining.first?.key.signing == nil)
        await #expect(throws: HostSettingsError.self) { try await registry.signingKey(for: repository, team: "TEAM") }
    }

    @Test func restoredIdentityCanSignWithItsOriginalPrivateKey() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        func openssl(_ arguments: [String]) async throws {
            try await runFixtureTool("/usr/bin/openssl", arguments, in: root)
        }
        try """
        [req]
        distinguished_name=dn
        x509_extensions=sign
        [dn]
        [sign]
        basicConstraints=critical,CA:false
        keyUsage=critical,digitalSignature
        extendedKeyUsage=critical,codeSigning
        """.write(to: root.appending(path: "fixture.cnf"), atomically: true, encoding: .utf8)
        try await openssl(["req", "-config", "fixture.cnf", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=Fixture",
                     "-keyout", "key.pem", "-out", "certificate.pem"])
        try await openssl(["pkcs12", "-export", "-in", "certificate.pem", "-inkey", "key.pem", "-out", "fixture.p12",
                     "-passout", "pass:fixture"])
        // SecItemExport requires an installed identity. Keep the test key out of the login keychain.
        let password = UUID().uuidString
        var temporary: SecKeychain?
        let created = password.withCString { bytes in
            SecKeychainCreate(root.appending(path: "fixture.keychain").path, UInt32(password.utf8.count), bytes, false, nil, &temporary)
        }
        try #require(created == errSecSuccess)
        let keychain = try #require(temporary)
        defer { #expect(SecKeychainDelete(keychain) == errSecSuccess) }
        func identity(_ data: Data, _ password: String, target: SecKeychain? = nil) throws -> SecIdentity {
            var imported: CFArray?
            var options: [CFString: Any] = [kSecImportExportPassphrase: password]
            if let target { options[kSecImportExportKeychain] = target }
            else { options[kSecImportToMemoryOnly] = true }
            let status = SecPKCS12Import(data as CFData, options as CFDictionary, &imported)
            try #require(status == errSecSuccess)
            let item = try #require((imported as? [[String: Any]])?.first?[kSecImportItemIdentity as String])
            try #require(CFGetTypeID(item as CFTypeRef) == SecIdentityGetTypeID())
            return item as! SecIdentity
        }
        let input = try Data(contentsOf: root.appending(path: "fixture.p12"))
        let original = try identity(input, "fixture", target: keychain)
        let material = try await DevelopmentIdentity.registration(input, password: "fixture", profiles: [], temporaryDirectory: root)
        let registration = DevelopmentIdentity.registrationFolder(in: root)
        #expect(try FileManager.default.contentsOfDirectory(atPath: registration.path).isEmpty)
        guard case .development(let prepared?, _) = material, prepared.data != input, prepared.password != "fixture" else {
            throw HostSettingsError("Registration reused the supplied archive or password.")
        }
        let rewrapped = try identity(prepared.data, prepared.password)
        var originalLeaf: SecCertificate?
        var rewrappedLeaf: SecCertificate?
        try #require(SecIdentityCopyCertificate(original, &originalLeaf) == errSecSuccess)
        try #require(SecIdentityCopyCertificate(rewrapped, &rewrappedLeaf) == errSecSuccess)
        #expect(originalLeaf == rewrappedLeaf)
        let transfer = try ReleaseIdentity.export(original)
        let restored = try identity(transfer.data, transfer.password)
        var privateKey: SecKey?
        var certificate: SecCertificate?
        try #require(SecIdentityCopyPrivateKey(restored, &privateKey) == errSecSuccess)
        try #require(SecIdentityCopyCertificate(original, &certificate) == errSecSuccess)
        let leaf = try #require(certificate)
        let publicKey = try #require(SecCertificateCopyKey(leaf))
        let signingKey = try #require(privateKey)
        let message = Data("release".utf8) as CFData
        let signature = try #require(SecKeyCreateSignature(signingKey, .rsaSignatureMessagePKCS1v15SHA256, message, nil))
        #expect(SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, message, signature, nil))

        let selector = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02X", $0) }.joined()
        try await transfer.checkSigning(selector: selector)
        let work = root.appending(path: "signing")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let sample = root.appending(path: "sample")
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: sample)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sample.path)
        try await transfer.withSigningKeychain(in: work) { temporary in
            for _ in 0..<2 {
                try await ReleaseIdentity.codesign(sample, selector: selector, keychain: temporary, dryRun: true)
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty)
        let invalid = ReleaseIdentity(data: transfer.data, password: "wrong")
        await #expect(throws: HostSettingsError.self) {
            try await invalid.withSigningKeychain(in: work) { _ in Issue.record("Invalid identity was imported.") }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty)
        await #expect(throws: CancellationError.self) {
            try await transfer.withSigningKeychain(in: work, forXcode: true) { temporary in
                var reference: SecKeychain?
                try #require(SecKeychainOpen(temporary.path, &reference) == errSecSuccess)
                var settings = SecKeychainSettings(version: UInt32(SEC_KEYCHAIN_SETTINGS_VERS1),
                                                   lockOnSleep: true, useLockInterval: true, lockInterval: 0)
                try #require(SecKeychainCopySettings(reference, &settings) == errSecSuccess)
                // SecKeychainCopySettings leaves the caller's useLockInterval untouched.
                #expect(!settings.lockOnSleep.boolValue)
                #expect(settings.lockInterval == UInt32(Int32.max))
                let listing = try await Subprocess.run(.path("/usr/bin/security"), arguments: ["list-keychains", "-d", "user"],
                                                       output: .string(limit: 65536))
                #expect(listing.standardOutput.contains(temporary.lastPathComponent))
                throw CancellationError()
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty)
    }

    @Test func iCloudActivationRestoresSigningOnlyAfterCoordinatorConfirmation() async throws {
        let cloud = MemoryReleaseCloud()
        let old = MemorySecretStore()
        let fresh = MemorySecretStore()
        let repo = GitHubRepository(id: 7, fullName: "owner/release", isPrivate: true, visibility: "private")
        let certificate = try JSONDecoder().decode(DeveloperIdentity.self, from: Data("""
        {"id":"one","name":"Test","selector":"a","teamID":"TEAM","expiration":100}
        """.utf8))
        let registered = ReleaseKeychain(store: old, cloud: cloud, identities: { [certificate] },
            transfer: { _ in ReleaseIdentity(data: Data([1, 2]), password: "fixture") },
            install: { _, _ in Issue.record("Already installed.") }, checkSigning: { _, _ in })
        let privateKey = P256.Signing.PrivateKey()
        let material = ReleaseKeyRequest.Material.notarization(keyID: "TEST", issuerID: UUID(),
                                                               pem: Data(privateKey.pemRepresentation.utf8))
        func change(_ request: ReleaseKeyRequest) async throws -> ReleaseKey {
            let result = try await registered.answer(request, resolve: { SigningUser(id: 42, login: $0, type: "User") },
                                                     authorize: { [repo] })
            return try #require(result.keys.first)
        }
        var key = try await change(.add(name: "Notary", material: material))
        key = try await change(.access(id: key.id, revision: key.revision, repository: repo, allow: true))
        // This is the old on-disk shape, including the prepared but unregistered identity.
        key.signing = AutomaticSigning(teamID: "TEAM", users: [SigningUser(id: 42, login: "owner", type: "User")])
        let prepared = ReleaseKeychain.LocalIdentity(fingerprint: certificate.id, archive: ReleaseIdentity(data: Data([1, 2]), password: "fixture"))
        struct LegacyEntry: Encodable {
            let key: ReleaseKey
            let privateKey: Data
            let localIdentity: ReleaseKeychain.LocalIdentity
        }
        let legacy = LegacyEntry(key: key, privateKey: privateKey.rawRepresentation, localIdentity: prepared)
        let restricted = GitHubRepository(id: 8, fullName: "owner/other", isPrivate: true, visibility: "private")
        let original = try JSONDecoder().decode(DeveloperIdentity.self, from: Data(#"{"id":"one","name":"Test"}"#.utf8))
        let identity = ReleaseKey(id: UUID(), revision: UUID(), name: "Signing", kind: .developerID(original), repositories: [repo])
        var broader = key
        broader.repositories.append(restricted)
        struct OldEntry: Encodable {
            let key: ReleaseKey
            var privateKey: Data?
            var localIdentity: ReleaseKeychain.LocalIdentity?
        }
        try old.write(JSONEncoder().encode([OldEntry(key: identity)]))
        let standalone = try await registered.answer(.list) { [repo] }
        guard case .developerID(let upgraded) = standalone.keys.first?.kind else {
            Issue.record("Missing standalone Developer ID registration")
            return
        }
        #expect(upgraded.teamID == certificate.teamID && upgraded.selector == certificate.selector)
        #expect(standalone.keys.first?.permissions.isEmpty == true)
        try old.write(JSONEncoder().encode([
            OldEntry(key: broader, privateKey: legacy.privateKey, localIdentity: prepared),
            OldEntry(key: identity)
        ]))
        let migrated = try await registered.answer(.list) { [repo, restricted] }
        #expect(migrated.keys.count == 2)
        #expect(migrated.keys.first?.signing?.identity == identity.id)
        #expect(migrated.keys.last?.kind == .developerID(certificate))
        _ = try await registered.signingKey(for: repo, team: "TEAM")
        await #expect(throws: HostSettingsError.self) { try await registered.signingKey(for: restricted, team: "TEAM") }
        try old.write(JSONEncoder().encode([legacy]))
        key = try await change(.list)
        #expect(key.signing?.identity != nil)
        let registry = ReleaseKeychain(store: old, cloud: cloud, identities: { [certificate] },
            transfer: { _ in throw CocoaError(.fileReadNoPermission) },
            install: { _, _ in Issue.record("Enrollment should use the installed identity.") }, checkSigning: { _, _ in })
        let enabled = try await registry.configureCloud(.enable, coordinator: "Old") { nil }
        let first = try #require(enabled.sync)
        #expect(first.identities == 1 && first.problems.isEmpty)
        #expect(try PropertyListDecoder().decode(ReleaseBinding.self, from: #require(old.read())).activation.id == first.id)
        let installs = Mutex<[String]>([])
        let replacement = ReleaseKeychain(store: fresh, cloud: cloud,
            identities: { installs.withLock { $0.isEmpty ? [] : [certificate] } },
            transfer: { _ in throw CocoaError(.fileReadNoPermission) },
            install: { material, id in
                #expect(material.data == Data([1, 2]) && material.password == "fixture")
                installs.withLock { $0.append(id) }
            }, checkSigning: { material, selector in
                #expect(material.data == Data([1, 2]) && selector == "a")
            })
        try cloud.save(Data([0]), id: UUID(), revision: UUID(), replacing: nil)
        let report = try await replacement.recoveryChoices()
        #expect(report.choices.first?.keys == enabled.keys)
        #expect(report.problems.count == 1)
        #expect(try await replacement.answer(.list, authorize: { [] }).keys.isEmpty)
        #expect(installs.withLock { $0.isEmpty })
        await #expect(throws: HostSettingsError.self) { try await replacement.signingKey(for: repo, team: "TEAM") }
        let updated = try await registry.answer(.edit(id: key.id, revision: key.revision, name: "Updated", replacement: nil),
                                                authorize: { [repo] })
        let latest = try #require(updated.sync)
        await #expect(throws: HostSettingsError.self) {
            try await replacement.configureCloud(.restore(first), coordinator: "New") { nil }
        }
        #expect(fresh.read() == nil)
        try fresh.write(try #require(old.read()))
        let originalMac = cloud.installationID()
        cloud.installation.withLock { $0 = UUID() }
        await #expect(throws: HostSettingsError.self) { try await replacement.signingKey(for: repo, team: "TEAM") }
        guard case .failure(let migration) = try await replacement.signingAuthorization(for: repo, team: "TEAM") else {
            Issue.record("A migrated keychain was authorized without restoration.")
            return
        }
        #expect(migration.message.contains("Restore on This Mac"))
        let result = try await replacement.configureCloud(.restore(latest), coordinator: "New") { nil }
        #expect(installs.withLock { $0 } == [certificate.id])
        let restored = try await ReleaseKeychain(store: fresh, cloud: cloud).signingKey(for: repo, team: "TEAM")
        #expect(restored.name == "Updated" && restored.repositories == [repo] && restored.signing?.users.map(\.id) == [42])
        let restoredMac = cloud.installationID()
        cloud.installation.withLock { $0 = originalMac }
        await #expect(throws: HostSettingsError.self) { try await registry.signingKey(for: repo, team: "TEAM") }
        guard case .failure(let failure) = try await registry.signingAuthorization(for: repo, team: "TEAM") else {
            Issue.record("The old coordinator still has signing access.")
            return
        }
        #expect(failure.message.contains("another coordinator"))
        cloud.installation.withLock { $0 = restoredMac }
        let bytes = try JSONEncoder().encode(result)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("fixture"))
        let record = try PropertyListDecoder().decode(CloudReleases.self, from: #require(cloud.read(first.id)))
        #expect(record.entries.first?.privateKey == privateKey.rawRepresentation)
        #expect(record.entries.allSatisfy { $0.localIdentity == nil })
        let failing = ReleaseKeychain(store: fresh, cloud: cloud, identities: { [certificate] },
            transfer: { _ in throw CocoaError(.fileReadNoPermission) }, install: { _, _ in },
            checkSigning: { _, _ in throw HostSettingsError("Failed signing test.") })
        let selection = try #require(result.sync)
        let recovered = try await failing.configureCloud(.restore(selection), coordinator: "New") { nil }
        let failed = try #require(recovered.sync)
        #expect(failed.problems.isEmpty)
        let passing = try await replacement.configureCloud(.restore(failed), coordinator: "New") { nil }
        #expect(passing.sync?.problems.isEmpty == true)
        #expect(try await replacement.answer(.list, authorize: { [] }).sync == passing.sync)
        let beforeRemoval = try await replacement.answer(.list) { [repo] }
        let pinned = try #require(beforeRemoval.keys.first { $0.id == restored.signing?.identity })
        let revoked = try await replacement.answer(.remove(id: pinned.id, revision: pinned.revision), authorize: { [repo] })
        #expect(revoked.keys.count == 1 && revoked.keys.first?.signing == nil)
        let cleaned = try PropertyListDecoder().decode(CloudReleases.self, from: #require(cloud.read(first.id)))
        #expect(cleaned.certificates.isEmpty && cleaned.automatic.isEmpty)
        await #expect(throws: HostSettingsError.self) { try await replacement.signingKey(for: repo, team: "TEAM") }
    }

    @Test func laterDeliveryCanReplaceAnEmptyRegistryButNotNewKeys() async throws {
        let cloud = MemoryReleaseCloud()
        let replacement = ReleaseKeychain(store: MemorySecretStore(), cloud: cloud)
        let empty = try await replacement.configureCloud(.enable, coordinator: "Replacement") { nil }
        let original = ReleaseKeychain(store: MemorySecretStore(), cloud: cloud)
        let material = ReleaseKeyRequest.Material.notarization(keyID: "KEY", issuerID: UUID(),
            pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        let added = try await original.answer(.add(name: "Key", material: material), authorize: { [] })
        let arrived = try await original.configureCloud(.enable, coordinator: "Previous") { nil }
        let selected = try #require(arrived.sync)
        let restored = try await replacement.configureCloud(.restore(selected), coordinator: "Replacement") { nil }
        #expect(restored.keys == added.keys)
        let other = try #require(empty.sync)
        await #expect(throws: HostSettingsError.self) {
            try await replacement.configureCloud(.restore(other), coordinator: "Replacement") { nil }
        }
        let switched = try await original.configureCloud(.restore(other), coordinator: "Previous") { nil }
        #expect(switched.keys.isEmpty && switched.sync?.id == other.id)
        let key = try #require(restored.keys.first)
        let repo = GitHubRepository(id: 7, fullName: "owner/app", isPrivate: true, visibility: "private")
        var selectedRepositories = [repo]
        await #expect(throws: HostSettingsError.self) {
            try await replacement.answer(.access(id: key.id, revision: key.revision, repository: repo, allow: true)) {
                defer { selectedRepositories = [] }
                return selectedRepositories
            }
        }
        #expect(try await replacement.answer(.list, authorize: { [] }).keys == added.keys)
    }

    @Test func expiredArchiveIsExcludedFromTheRestorableIdentityCount() async throws {
        let identity = try JSONDecoder().decode(DeveloperIdentity.self, from: Data("""
        {"id":"one","name":"Test"}
        """.utf8))
        let registry = ReleaseKeychain(store: MemorySecretStore(), cloud: MemoryReleaseCloud(), identities: { [identity] },
            transfer: { _ in ReleaseIdentity(data: Data([1]), password: "fixture", expiration: .distantPast) },
            install: { _, _ in Issue.record("Refresh should not install anything.") })
        let added = try await registry.answer(.add(name: "Certificate", material: .installed(fingerprint: identity.id)),
                                               authorize: { [] })
        _ = try await registry.configureCloud(.enable, coordinator: "Coordinator") { nil }
        let refreshed = try await registry.configureCloud(.refresh, coordinator: "Coordinator") { nil }
        #expect(refreshed.keys == added.keys)
        #expect(refreshed.sync?.identities == 0)
        #expect(refreshed.sync?.problems.first?.contains("expired") == true)
        let selection = try #require(refreshed.sync)
        let restored = try await registry.configureCloud(.restore(selection), coordinator: "Coordinator") { nil }
        #expect(restored.sync?.problems == selection.problems)
    }

    @Test func aPendingExportDoesNotDelayRevocationOrOverwriteIt() async throws {
        let identity = try JSONDecoder().decode(DeveloperIdentity.self, from: Data("""
        {"id":"one","name":"Test"}
        """.utf8))
        let prompt = DispatchSemaphore(value: 0)
        let exporting = Mutex(false)
        let registry = ReleaseKeychain(store: MemorySecretStore(), cloud: MemoryReleaseCloud(), identities: { [identity] },
            transfer: { _ in
                exporting.withLock { $0 = true }
                #expect(prompt.wait(timeout: .now() + 10) == .success)
                return ReleaseIdentity(data: Data([1]), password: "fixture")
            }, install: { _, _ in Issue.record("Enrollment should not install anything.") })
        let repo = GitHubRepository(id: 7, fullName: "owner/app", isPrivate: true, visibility: "private")
        let added = try await registry.answer(.add(name: "Certificate", material: .installed(fingerprint: identity.id)),
                                              authorize: { [repo] })
        let key = try #require(added.keys.first)
        let allowed = try await registry.answer(.access(id: key.id, revision: key.revision, repository: repo, allow: true),
                                                authorize: { [repo] })
        let grant = try #require(allowed.keys.first)
        let enrollment = Task { try await registry.configureCloud(.enable, coordinator: "Coordinator") { nil } }
        try await waitUntil { exporting.withLock { $0 } }
        _ = try await registry.answer(.access(id: grant.id, revision: grant.revision, repository: repo, allow: false),
                                      authorize: { [repo] })
        prompt.signal()
        await #expect(throws: HostSettingsError.self) { try await enrollment.value }
        let report = try await registry.answer(.list, authorize: { [repo] })
        #expect(report.sync == nil && report.keys.first?.repositories.isEmpty == true)
    }

    @Test func registeringTheSameCertificateRetriesAMissingArchive() async throws {
        let identity = try JSONDecoder().decode(DeveloperIdentity.self, from: Data("""
        {"id":"one","name":"Test","teamID":"TEAM"}
        """.utf8))
        let available = Mutex(false)
        let registry = ReleaseKeychain(store: MemorySecretStore(), cloud: MemoryReleaseCloud(), identities: { [identity] },
            transfer: { _ in
                guard available.withLock({ $0 }) else { throw CocoaError(.fileReadNoPermission) }
                return ReleaseIdentity(data: Data([1]), password: "fixture")
            }, install: { _, _ in Issue.record("Already installed.") })
        _ = try await registry.configureCloud(.enable, coordinator: "Mac") { nil }
        let material = ReleaseKeyRequest.Material.installed(fingerprint: identity.id)
        let added = try await registry.answer(.add(name: "Key", material: material), authorize: { [] })
        #expect(added.sync?.identities == 0)
        let key = try #require(added.keys.first)
        available.withLock { $0 = true }
        let edit = ReleaseKeyRequest.edit(id: key.id, revision: key.revision, name: key.name, replacement: material)
        let retried = try await registry.answer(edit, authorize: { [] })
        #expect(retried.sync?.identities == 1 && retried.sync?.problems.isEmpty == true)
    }

    @Test func renewalKeepsTheRecoverableKeyUntilItsReplacementIsAvailable() async throws {
        let cloud = MemoryReleaseCloud()
        let keys = try JSONDecoder().decode([DeveloperIdentity].self, from: Data("""
        [{"id":"old","name":"Old","selector":"a","teamID":"TEAM","expiration":100},
         {"id":"new","name":"New","selector":"b","teamID":"TEAM","expiration":200}]
        """.utf8))
        let renewed = Mutex(false)
        let available = Mutex(false)
        let canUseRenewal = Mutex(false)
        let attempts = Mutex(0)
        let registry = ReleaseKeychain(store: MemorySecretStore(), cloud: cloud,
            identities: { renewed.withLock { $0 } ? keys : Array(keys.prefix(1)) },
            transfer: { id in
                attempts.withLock { $0 += 1 }
                if id == "new", !available.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
                return ReleaseIdentity(data: Data(id.utf8), password: "fixture")
            }, install: { _, _ in Issue.record("Update should not install anything.") }, checkSigning: { _, selector in
                if selector == "b", !canUseRenewal.withLock({ $0 }) { throw HostSettingsError("Cannot sign.") }
            })
        let material = ReleaseKeyRequest.Material.notarization(keyID: "KEY", issuerID: UUID(),
            pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        let added = try await registry.answer(.add(name: "Test", material: material), authorize: { [] })
        let key = try #require(added.keys.first)
        let list = try await registry.answer(.add(name: "Original", material: .installed(fingerprint: "old")), authorize: { [] })
        let original = try #require(list.keys.last)
        let setup = try await registry.answer(.pin(key.id, key.revision, identity: original.id), authorize: { [] })
        let selected = try #require(setup.keys.first)
        let enabled = try await registry.configureCloud(.enable, coordinator: "Mac") { nil }
        let sync = try #require(enabled.sync)
        func record() throws -> CloudReleases {
            try PropertyListDecoder().decode(CloudReleases.self, from: #require(cloud.read(sync.id)))
        }
        #expect(try record().automatic["TEAM"] == "old")
        renewed.withLock { $0 = true }
        _ = try await registry.configureCloud(.refresh, coordinator: "Mac") { nil }
        #expect(try record().automatic["TEAM"] == "old")
        let addedNew = try await registry.answer(.add(name: "Renewal", material: .installed(fingerprint: "new")), authorize: { [] })
        let replacement = try #require(addedNew.keys.last)
        let pin = ReleaseKeyRequest.pin(key.id, selected.revision, identity: replacement.id)
        await #expect(throws: HostSettingsError.self) { try await registry.answer(pin, authorize: { [] }) }
        #expect(try record().automatic["TEAM"] == "old")
        available.withLock { $0 = true }
        _ = try await registry.answer(pin, authorize: { [] })
        #expect(try record().automatic["TEAM"] == "new")
        #expect(try record().certificates["old"] != nil)
    }

    @Test func restoreKeepsThePreparedFingerprintWithoutSigning() async throws {
        let identities = try JSONDecoder().decode([DeveloperIdentity].self, from: Data("""
        [{"id":"old","name":"Old","selector":"a","teamID":"TEAM","expiration":100},
         {"id":"new","name":"New","selector":"b","teamID":"TEAM","expiration":200}]
        """.utf8))
        let cloud = MemoryReleaseCloud()
        let old = ReleaseIdentity(data: Data([1]), password: "old")
        let new = ReleaseIdentity(data: Data([2]), password: "new")
        let key = ReleaseKey(id: UUID(), revision: UUID(), name: "Team", kind: .notarization(keyID: "KEY", issuerID: UUID()),
                             signing: AutomaticSigning(teamID: "TEAM"))
        let registration = ReleaseKey(id: UUID(), revision: UUID(), name: "New", kind: .developerID(identities[1]))
        let previous = CloudReleases(activation: .init(id: UUID(), owner: UUID()), coordinator: "Old",
            entries: [.init(key: key), .init(key: registration)],
            certificates: ["old": old, "new": new], automatic: ["TEAM": "old"],
            problems: ["old": "Previous signing check failed."])
        let id = previous.activation.id
        try cloud.save(PropertyListEncoder().encode(previous), id: id, revision: previous.revision, replacing: nil)
        let allowed = Mutex(false)
        let registry = ReleaseKeychain(store: MemorySecretStore(), cloud: cloud, identities: { identities },
            transfer: { _ in throw CocoaError(.fileReadNoPermission) }, install: { _, _ in },
            checkSigning: { archive, selector in
                #expect(archive.data == new.data && selector == "b")
                if !allowed.withLock({ $0 }) { throw HostSettingsError("Not ready.") }
            })
        func received() throws -> CloudReleases {
            try PropertyListDecoder().decode(CloudReleases.self, from: #require(cloud.read(id)))
        }
        _ = try await registry.configureCloud(.restore(previous.summary), coordinator: "New") { nil }
        let restored = try received()
        #expect(restored.certificates["new"] != nil)
        #expect(restored.automatic["TEAM"] == "old")
        let entry = try #require(restored.entries.first)
        #expect(entry.preparedIdentity(team: "TEAM", fingerprint: "old", cloud: restored) == nil)
        #expect(restored.preparedIdentity(for: "TEAM", fingerprint: "new") == nil)
        #expect(restored.entries.first?.key.signing?.identity == restored.entries.last?.key.id)
        #expect(restored.problems["old"] != nil)
        let repo = GitHubRepository(id: 1, fullName: "owner/App", isPrivate: false, visibility: "public")
        let user = SigningUser(id: 7, login: "owner", type: "User")
        let savedIdentity = try #require(restored.entries.last?.key)
        let access = DistributionAccess(repository: repo, account: user, destination: .release(
            identity: .existing(id: savedIdentity.id, revision: savedIdentity.revision),
            api: .existing(id: entry.key.id, revision: entry.key.revision)))
        await #expect(throws: HostSettingsError.self) {
            try await registry.answer(.allowDistribution(access), resolve: { _ in user }) { [repo] }
        }
        let after = try received()
        #expect(after.problems["old"] != nil)
        #expect(after.entries.allSatisfy { $0.key.permissions.isEmpty })
    }

    @Test func failedCloudActivationLeavesTheOriginalRegistryAvailable() async throws {
        let local = MemorySecretStore()
        let cloud = MemoryReleaseCloud()
        let keys = ReleaseKeychain(store: local, cloud: cloud)
        let material = ReleaseKeyRequest.Material.notarization(keyID: "KEY", issuerID: UUID(),
            pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8))
        let original = try await keys.answer(.add(name: "Key", material: material), authorize: { [] })
        local.failWrites(with: CocoaError(.fileWriteNoPermission))
        await #expect(throws: CocoaError.self) { try await keys.configureCloud(.enable, coordinator: "Mac") { nil } }
        #expect(cloud.accounts().isEmpty)
        #expect(try await keys.answer(.list, authorize: { [] }).keys == original.keys)
        let healthy = MemorySecretStore()
        try healthy.write(try #require(local.read()))
        let reopened = ReleaseKeychain(store: healthy, cloud: cloud)
        let enabled = try await reopened.configureCloud(.enable, coordinator: "Mac") { nil }
        let sync = try #require(enabled.sync)
        let destination = MemorySecretStore()
        destination.failWrites(with: CocoaError(.fileWriteNoPermission))
        let replacement = ReleaseKeychain(store: destination, cloud: cloud)
        await #expect(throws: CocoaError.self) { try await replacement.configureCloud(.restore(sync), coordinator: "New") { nil } }
        #expect(try await reopened.answer(.list, authorize: { [] }).sync == sync)
        try cloud.remove(sync.id, revision: sync.revision)
        await #expect(throws: HostSettingsError.self) { try await reopened.answer(.list, authorize: { [] }) }
        let other = ReleaseKeychain(store: MemorySecretStore(), cloud: cloud)
        let available = try await other.configureCloud(.enable, coordinator: "Other") { nil }
        let selection = try #require(available.sync)
        let recovered = try await reopened.configureCloud(.restore(selection), coordinator: "Mac") { nil }
        #expect(recovered.sync?.id == selection.id)
        let active = try #require(recovered.sync)
        await #expect(throws: HostSettingsError.self) {
            try await reopened.configureCloud(.startNew, coordinator: "Mac") { nil }
        }
        try cloud.remove(active.id, revision: active.revision)
        #expect(try await reopened.recoveryChoices().missing)
        let replacementRegistry = try await reopened.configureCloud(.startNew, coordinator: "Mac") { nil }
        #expect(replacementRegistry.keys.isEmpty && replacementRegistry.sync?.id != active.id)
        #expect(try await !reopened.recoveryChoices().missing)
    }

    @Test func losingTheRunnerAssignmentCancelsSigning() async throws {
        await #expect(throws: HostLinkError.self) {
            try await ReleaseSigning.whileAssigned({ throw HostLinkError.rejected }) {
                try await Task.sleep(for: .seconds(10))
                return URL.temporaryDirectory
            }
        }
    }

    @Test func signingDownloadStopsWhenAccessIsRevoked() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 7, count: 1024 * 1024 + 1).write(to: file)
        @MainActor final class Transfer {
            var chunks = 0
            var allowed = true
            func sent() { chunks += 1 }
            func revoke() { allowed = false }
        }
        let transfer = Transfer()
        await #expect(throws: HostLinkError.self) {
            try await ReleaseSigning.download(file, send: { _ in await transfer.sent() }, receive: {
                await transfer.revoke()
                return .init()
            }, checkAccess: {
                if !transfer.allowed { throw HostLinkError.rejected }
            })
        }
        #expect(transfer.chunks == 1)
    }

    @Test func signingRetainsTheCodeIdentifierAndEntitlementsOfAStagedBundle() async throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let app = root.appending(path: "Host.app")
        let contents = app.appending(path: "Contents")
        try files.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        try files.copyItem(at: URL(filePath: "/usr/bin/true"), to: contents.appending(path: "MacOS/host"))
        let info = ["CFBundleIdentifier": "org.example.runtime", "CFBundleExecutable": "host", "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
        let entitlements = root.appending(path: "entitlements.plist")
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try encoder.encode(["com.apple.security.cs.allow-dyld-environment-variables": true]).write(to: entitlements)
        func codesign(_ arguments: [String]) async throws {
            try await runFixtureTool("/usr/bin/codesign", arguments + [app.path])
        }
        try await codesign(["--force", "--sign", "-", "--identifier", "org.example.signed", "--entitlements", entitlements.path])
        let lease = try FileHandle(forReadingFrom: entitlements)
        defer { try? lease.close() }
        let signer = ReleaseSigner(root: root, lease: lease.fileDescriptor, identity: "-", keyID: "", issuer: UUID(), privateKey: Data())
        try await signer.signTargets(.init(url: app, targets: [app]), keychain: root.appending(path: "adhoc.keychain-db")) { _ in }
        try await codesign(["--verify", "--strict", "-R",
                      #"=identifier "org.example.signed" and entitlement["com.apple.security.cs.allow-dyld-environment-variables"] exists"#])
    }

    @Test func signingPreservesTheDiskImageIdentifier() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let payload = root.appending(path: "payload")
        let image = root.appending(path: "Release.dmg")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = payload.appending(path: "file")
        try Data("sample".utf8).write(to: file)
        func run(_ tool: String, _ arguments: [String]) async throws {
            try await runFixtureTool(tool, arguments + [image.path])
        }
        try await run("/usr/bin/hdiutil", ["create", "-srcfolder", payload.path, "-fs", "HFS+", "-format", "UDZO", "-o"])
        try await run("/usr/bin/codesign", ["--sign", "-", "--identifier", "org.example.signed.dmg"])
        let lease = try FileHandle(forReadingFrom: file)
        defer { try? lease.close() }
        let signer = ReleaseSigner(root: root, lease: lease.fileDescriptor, identity: "-", keyID: "", issuer: UUID(), privateKey: Data())
        try await signer.signTargets(.init(url: image, targets: [image]), keychain: root.appending(path: "adhoc.keychain-db")) { _ in }
        try await run("/usr/bin/codesign", ["--verify", "--strict", "-R", #"=identifier "org.example.signed.dmg""#])
    }

    @Test func notaryLogMatchesTheImageBeforeStapling() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let bytes = Data("signed disk image".utf8)
        try bytes.write(to: file)
        let id = UUID()
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let log = try JSONEncoder().encode(["jobId": id.uuidString.lowercased(), "status": "Accepted", "sha256": hash])
        try ReleaseSigner.verifyNotaryLog(log, submissionID: id, image: file)
        #expect(throws: HostSettingsError.self) { try ReleaseSigner.verifyNotaryLog(log, submissionID: UUID(), image: file) }
        try Data("other image".utf8).write(to: file)
        #expect(throws: HostSettingsError.self) { try ReleaseSigner.verifyNotaryLog(log, submissionID: id, image: file) }
    }

    @Test func signingPackageKeepsRelativeLinksInsideTheProduct() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func unpack(link: String) throws -> ReleaseSigner.Product {
            var data = Data()
            for entry in [#"{"path":"CLI"}"#, #"{"path":"CLI/bin"}"#,
                          #"{"path":"CLI/tool","size":0,"executable":true,"sign":true}"#,
                          #"{"path":"CLI/bin/tool","link":"\#(link)"}"#] {
                data.append(withUnsafeBytes(of: UInt32(entry.utf8.count).bigEndian) { Data($0) })
                data.append(contentsOf: entry.utf8)
            }
            let input = root.appending(path: "request")
            try data.write(to: input)
            return try ReleaseSigner.unpack(input, into: root.appending(path: UUID().uuidString))
        }
        let product = try unpack(link: "../tool")
        #expect(product.targets.map(\.lastPathComponent) == ["tool"])
        #expect(FileManager.default.isExecutableFile(atPath: product.url.appending(path: "bin/tool").path))
        #expect(throws: HostSettingsError.self) { try unpack(link: "../../../request") }
    }

    @Test func failedReleaseKeyEditsKeepTheStoredKeyAndPermissions() async throws {
        let store = MemorySecretStore()
        let registry = ReleaseKeychain(store: store)
        let pem = Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
        let material = ReleaseKeyRequest.Material.notarization(keyID: "KEY", issuerID: UUID(), pem: pem)
        let report = try await registry.answer(.add(name: "Key", material: material), authorize: { [] })
        let key = try #require(report.keys.first)
        let data = store.read()
        for invalid in [ReleaseKeyRequest.Material.certificate(Data(), password: ""),
                        .notarization(keyID: "bad ID", issuerID: UUID(), pem: pem),
                        .notarization(keyID: "NEW", issuerID: UUID(), pem: Data("invalid".utf8))] {
            await #expect(throws: HostSettingsError.self) {
                try await registry.answer(.edit(id: key.id, revision: key.revision, name: "Change", replacement: invalid), authorize: { [] })
            }
        }
        await #expect(throws: HostSettingsError.self) {
            try await registry.answer(.remove(id: key.id, revision: key.revision)) {
                throw HostSettingsError("The requesting client has been unpaired.")
            }
        }
        #expect(store.read() == data)
        store.failWrites(with: CocoaError(.fileWriteNoPermission))
        await #expect(throws: CocoaError.self) {
            try await registry.answer(.edit(id: key.id, revision: key.revision, name: "Change", replacement: nil), authorize: { [] })
        }
        #expect(store.read() == data)
    }

    @Test func invalidSigningInputsLeaveTheExistingSelectionAlone() async throws {
        var env = environment()
        env.project = "../Project.xcodeproj"
        #expect(throws: HostSettingsError.self) { try env.validate() }
        env = environment()
        env.keyID = "../test"
        #expect(throws: HostSettingsError.self) { try env.validate() }
        var update = SigningUpdate()
        update.apiKey = Data("invalid".utf8)
        let old = environment()
        await #expect(throws: (any Error).self) { _ = try await update.prepare(old, previous: old) }
    }
}

extension ReleaseKeychain {
    func joinRenewal(for repo: GitHubRepository, grant: DevelopmentSigningGrant,
                     started: AsyncStream<Void>.Continuation) async throws -> DevelopmentSigning? {
        started.yield(())
        return try await developmentSigning(for: repo, grant: grant, device: DevelopmentProvisioning.Mac.fingerprint("included"))
    }

    func addDevelopmentFixture() throws -> (ReleaseKey, DevelopmentSigning) {
        let certificate = try JSONDecoder().decode(DeveloperIdentity.self, from: Data(#"{"id":"one","name":"Test","teamID":"TEAM"}"#.utf8))
        let identity = DevelopmentIdentity(certificate: certificate, profiles: [.init(id: UUID(), bundle: "*", expires: .distantFuture)])
        let key = ReleaseKey(id: UUID(), revision: UUID(), name: "App Tests", kind: .development(identity), localOnly: true)
        let material = DevelopmentSigning(identity: identity, archive: .init(data: Data([1, 2, 3]), password: "test-value"),
                                          profiles: [Data("profile data".utf8)])
        let stored = try PropertyListEncoder().encode(material)
        try saveLocal([.init(key: key, privateKey: stored)])
        return (key, material)
    }
}
