import Foundation
import Darwin
import Synchronization
import RunnerBuildKit
import Testing
import XcodeHomeCloudKit
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerHostService
import XcodeRunnerVM
@testable import XcodeRunnerKit
@testable import XcodeRunnerHostApp

private enum FailedVMImageChange: CaseIterable { case abandoned, renamed, removed, attached }

@MainActor @Suite(.timeLimit(.minutes(1)))
struct HostSettingsBridgeTests {
    @Test func anAcceptedRestartKeepsTheUpdateHandoffPending() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        settings.storageDidBecomeAvailable(try settings.installation.initializeStorage())
        settings.hostState = .running
        settings.restartHost = {}
        try await settings.pool.configure(maximumConcurrentJobs: 1)
        let updateID = UUID()
        #expect(try settings.pauseForUpdate(updateID) == .acquired)
        guard case .settings = await settings.answer(.restart) else { throw HostLinkError.unexpectedReply }
        let handoff = settings.installation.updateHandoffLock
        try Data(("P" + updateID.uuidString).utf8).write(to: handoff)
        let descriptor = try FileHandle(forUpdating: handoff)
        defer { try? descriptor.close() }
        #expect(flock(descriptor.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let status = try await settings.updateStatus(confirming: updateID)
        #expect(status.pending["restart"] == 1)
        #expect(!status.ready)
        #expect(try !settings.isUpdatingHost())
        try settings.finishUpdate(updateID)
    }

    @Test func unavailableVMRuntimeIsNotAnErrorOnANativeHost() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        let original = HostSettingsReport(settings)
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        let reason = "Public VMs require macOS 27 or later."
        fields["publicVMUnavailableReason"] = reason
        let unsupported = try JSONDecoder().decode(HostSettingsReport.self, from: JSONSerialization.data(withJSONObject: fields))
        let displayed = PairedMacSettings()
        displayed.show(unsupported)
        #expect(displayed.report?.vmError == nil)
        #expect(unsupported.missingPublicVMDeploymentReason == reason)
        fields.removeValue(forKey: "publicVMUnavailableReason")
        let legacy = try JSONDecoder().decode(HostSettingsReport.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(legacy.publicVMUnavailableReason == nil)
        #expect(legacy.missingPublicVMDeploymentReason == nil)
    }

    @Test func localBuildsKeepExecutionAvailableUntilTheirSlotContextEnds() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        settings.hostState = .running
        try await settings.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1))
        let updateID = UUID()
        let result = await RunnerWorkload.macOS.pool(in: settings.pool).respectingHostUpdates(in: settings.installation.hostRoot)
            .slotOutcome(requestedAt: Date()) { _ in
            await MainActor.run {
                Result<Void, any Error> {
                    #expect(try settings.pauseForUpdate(updateID) == .waiting)
                    #expect(try settings.installation.updatePauseID() == nil)
                    // Even if a slot starts between the pause and the next status scan, the updater releases
                    // that pause through its existing waitingForExecution path before trying again.
                    try settings.installation.pauseForUpdate(updateID)
                    #expect(try settings.updateNeedsExecution())
                    try settings.finishUpdate(updateID)
                }
            }
        }
        try result.value.get().get()
        #expect(result.cleanupErrors.isEmpty)
        let nextUpdate = UUID()
        #expect(try settings.pauseForUpdate(nextUpdate) == .acquired)
        try settings.finishUpdate(nextUpdate)
    }

    @Test func anUnreadablePairingStoreCannotLeaveAssignmentsWaiting() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peers = MemorySecretStore()
        try peers.write(Data("unreadable".utf8))
        let settings = host(HostInstallation(homeDirectory: root), managedStore: peers)
        defer { await closeAuditLogs(settings) }
        settings.hostState = .running
        try FileManager.default.createDirectory(at: settings.installation.hostRoot, withIntermediateDirectories: true)
        let saved = """
        {"running":[{"mac":"\(UUID())","number":1},{"id":"\(UUID())","repository":1,"runner":9}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        try Data(saved.utf8).write(to: settings.installation.hostRoot.appending(path: "PublicVMRunners.json"))
        do {
            _ = try await settings.updateStatus()
            Issue.record("An unreadable pairing store left an assignment waiting indefinitely")
        } catch { #expect(error.localizedDescription.contains("Could not read the paired Macs")) }
    }

    @Test(arguments: [false, true], [false, true])
    func aChangedCoordinatorRoleReportsItsOldRegistrations(publicVM: Bool, local: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostID = UUID()
        let ownerID = local ? hostID : UUID()
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(HostManagement.Record(hostID: hostID,
            coordinator: .init(id: UUID(), name: "New coordinator", key: Data(repeating: 1, count: 32)))))
        let peers = MemorySecretStore()
        if !local {
            try peers.write(JSONEncoder().encode([PairedMac(pairing: .init(id: ownerID, name: "Previous worker", key: Data(repeating: 2, count: 32)), hostID: UUID())]))
        }
        let settings = host(HostInstallation(homeDirectory: root), managedStore: peers, managementStore: store)
        defer { await settings.management.shutDown(); await closeAuditLogs(settings) }
        settings.hostState = .running
        try FileManager.default.createDirectory(at: settings.installation.hostRoot, withIntermediateDirectories: true)
        let saved = """
        {"running":[{"mac":"\(ownerID)","number":1},{"id":"\(UUID())","repository":1,"runner":9}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        let name = publicVM ? "PublicVMRunners.json" : RunnerWorkload.checks.rawValue + "-runners.json"
        try Data(saved.utf8).write(to: settings.installation.hostRoot.appending(path: name))
        do {
            _ = try await settings.updateStatus()
            Issue.record("A former coordinator waited for a native report now sent to its new coordinator")
        } catch { #expect(error.localizedDescription.contains("former coordinator role")) }
        await #expect(throws: HostLinkError.rejected) {
            try await settings.sharedCompilerCache.respond(to: .offer(.init(repository: 1, owner: 2, isPublic: true), []),
                paired: { true }, ownsRunner: { _, _ in true },
                reply: { _ in Issue.record("A managed worker accepted a coordinator cache contribution") }, next: { .packageEnd })
        }
        #expect(throws: HostSettingsError.self) { _ = try settings.pauseForUpdate(UUID()) }
        #expect(try settings.installation.updatePauseID() == nil)
    }

    @Test func aRegistryReadFailureCannotAuthorizeAnEmptyHandoff() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        settings.hostState = .running
        let record = settings.installation.hostRoot.appending(path: "PublicVMRunners.json")
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: true)
        await #expect(throws: HostSettingsError.self) { _ = try await settings.updateStatus() }
        #expect(throws: HostSettingsError.self) { _ = try settings.pauseForUpdate(UUID()) }
        #expect(try settings.installation.updatePauseID() == nil)
        try FileManager.default.removeItem(at: record)
        let saved = """
        {"running":[{"mac":"\(settings.management.hostID)","number":1},{"id":"\(UUID())","repository":1,"runner":9}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        try Data(saved.utf8).write(to: record)
        settings.vmSetup = .init(phase: .running("Attaching image"))
        if let reason = HostSettingsModel.publicVMUnavailableReason {
            do {
                _ = try await settings.updateStatus()
                Issue.record("An unavailable VM runtime was treated as preparation")
            } catch { #expect(error.localizedDescription.contains(reason)) }
        } else {
            #expect(try await settings.updateStatus().pending["githubAssignments"] == 1)
        }
        #expect(try settings.pauseForUpdate(UUID()) == .waiting)
    }

    @Test func aPausedHostWaitsForNativeRegistrationRetirement() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        settings.hostState = .running
        settings.setPaused(true)
        let saved = """
        {"running":[{"mac":"\(settings.management.hostID)","number":0},
         {"id":"\(UUID())","repository":1,"runner":9,"deliveredAt":0,"service":"\(UUID())"}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        try Data(saved.utf8).write(to: settings.installation.hostRoot.appending(path: RunnerWorkload.checks.rawValue + "-runners.json"))
        let jobs = try #require(settings.github.native[.checks])
        try jobs.restore(in: settings.installation.hostRoot)
        settings.runnerScanError = "Could not scan native runner folders."
        try await settings.pool.configureHosted(.init(maximumConcurrentJobs: 0, checkJobs: 1))
        let running = try #require(try await RunnerWorkload.checks.pool(in: settings.pool).reserveAvailableSlot())
        #expect(try await settings.updateStatus().pending["nativeJobs"] == 1)
        try await running.withDescriptor { _ in }
        #expect(try settings.pauseForUpdate(UUID()) == .waiting)
        do {
            _ = try await settings.updateStatus()
            Issue.record("An unreadable local runner inventory left restored registrations waiting indefinitely")
        } catch {
            #expect(error.localizedDescription.contains("Local native GitHub assignments"))
            #expect(error.localizedDescription.contains("Could not scan native runner folders"))
        }
        #expect(try settings.installation.updatePauseID() == nil)
        settings.runnerScanError = nil
        #expect(try await settings.updateStatus().pending["restoredLocalAssignments"] == 1)
        _ = try await settings.github.nativePlan(.init(service: UUID(), labels: [:]), from: settings.management.hostID)
        #expect(jobs.activeAssignmentCount == 0)
        #expect(try settings.pauseForUpdate(UUID()) == .acquired)
    }

    @Test func handoffExpiresAnUnmonitoredSubmission() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ManualClock()
        let activities = RunActivityCounter()
        let settings = HostLink.$clock.withValue(clock) { host(HostInstallation(homeDirectory: root), beginActivity: activities.begin) }
        defer { await closeAuditLogs(settings) }
        try FileManager.default.createDirectory(at: settings.installation.hostRoot, withIntermediateDirectories: true)
        settings.hostState = .running
        try settings.management.prepareLocalSubmission()
        try Data(("A" + UUID().uuidString).utf8).write(to: settings.installation.updateHandoffLock)
        let descriptor = try FileHandle(forUpdating: settings.installation.updateHandoffLock)
        defer { try? descriptor.close() }
        #expect(flock(descriptor.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)),
                                        submission: .init(id: UUID(), requestedAt: .now))
        try await settings.dispatch(operation, from: settings.management.hostID, includingManagedMacs: true, allowRuntimeDownload: false,
                                    next: { throw HostLinkError.unexpectedReply }, reply: { answer in
            guard case .operation(.busy) = answer else { throw HostLinkError.unexpectedReply }
        })
        #expect(activities.active == 1)
        try await clock.waitForTimer(after: .seconds(5))
        clock.advance(by: .seconds(5))
        try await waitForObservation { activities.active == 0 }
    }

    @Test func updateHandoffIgnoresQueuedWorkAndEndsWithItsLock() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        settings.storageDidBecomeAvailable(try settings.installation.initializeStorage())
        settings.hostState = .running
        var restarts = 0
        settings.restartHost = { restarts += 1 }
        try settings.management.prepareLocalSubmission()
        try await settings.pool.configure(maximumConcurrentJobs: 1)
        let (server, bridge) = serve(settings)
        defer { server.stop() }
        let vm = PublicRunnerControls(installation: settings.installation)
        let updateID = UUID()
        guard case .updatePause(let firstPause) = try await bridge.request(.pauseForUpdate(updateID)) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(firstPause == .acquired)
        let competingID = UUID()
        await #expect(throws: HostSettingsError.self) { _ = try await bridge.request(.pauseForUpdate(competingID)) }
        #expect(try settings.installation.updatePauseID() == updateID)
        _ = try await bridge.request(.finishUpdate(competingID))
        #expect(try settings.installation.updatePauseID() == updateID)
        let waiter = try await settings.pool.enqueue(requestedAt: .now)
        defer { try? waiter.withdraw() }
        guard case .updateStatus(let waiting) = try await bridge.request(.getUpdateStatus) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(waiting.ready)
        #expect(waiting.hostState == "Running")
        let preparing = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let temporaryPause = Mutex(false)
        let (received, receipt) = AsyncStream<Void>.makeStream()
        let (release, finished) = AsyncStream<Void>.makeStream()
        let dispatching = Task {
            defer { receipt.finish() }
            try await settings.dispatch(preparing, from: settings.management.hostID, includingManagedMacs: true, allowRuntimeDownload: false,
                                        next: { throw HostLinkError.unexpectedReply }, reply: { reply in
                guard case .operation(.busy) = reply else { return }
                temporaryPause.withLock { $0 = true }
                receipt.yield()
                for await _ in release { break }
            })
        }
        defer { finished.finish(); dispatching.cancel() }
        for await _ in received { break }
        #expect(temporaryPause.withLock { $0 })
        let whileQueued = try await settings.updateStatus()
        #expect(whileQueued.pending["forwardings"] == 0)
        #expect(whileQueued.ready)
        finished.yield()
        try await dispatching.value
        guard case .updateHealth(let health) = try await bridge.request(.getUpdateHealth) else { throw HostLinkError.unexpectedReply }
        #expect(health.hostState == "Running" && health.updatePauseID == updateID)
        guard case .updatePause(let changed) = try await bridge.request(.pauseForUpdate(updateID)) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(changed == .acquired)
        try Data(("P" + updateID.uuidString).utf8).write(to: settings.installation.updateHandoffLock)
        let descriptor = open(settings.installation.updateHandoffLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(descriptor >= 0)
        defer { close(descriptor) }
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        #expect(try !settings.isUpdatingHost())
        let storageLock = open(settings.installation.hostRoot.appending(path: "storage.lock").path, O_RDWR | O_CLOEXEC)
        #expect(storageLock >= 0)
        defer { close(storageLock) }
        #expect(flock(storageLock, LOCK_EX | LOCK_NB) == 0)
        let storageAvailable = try settings.installation.withStorageLockIfAvailable { true }
        #expect(storageAvailable == nil)
        guard case .updateStatus(let busyStorage) = try await bridge.request(.confirmUpdateHandoff(updateID)) else { throw HostLinkError.unexpectedReply }
        #expect(busyStorage.readiness == .draining)
        #expect(busyStorage.pending["storageConfiguration"] == 1)
        #expect(try !settings.isUpdatingHost())
        guard case .updateHealth = try await bridge.request(.getUpdateHealth) else { throw HostLinkError.unexpectedReply }
        #expect(flock(storageLock, LOCK_UN) == 0)
        guard case .updateStatus(let committed) = try await bridge.request(.confirmUpdateHandoff(updateID)) else { throw HostLinkError.unexpectedReply }
        #expect(committed.ready)
        #expect(try settings.installation.updateHandoffState() == .committed(updateID))
        #expect(try settings.isUpdatingHost())
        #expect(!settings.canRestart)
        settings.restart()
        #expect(restarts == 0)
        guard case .refused(let restart) = await settings.answer(.restart) else { throw HostLinkError.unexpectedReply }
        #expect(restart.contains("updated"))
        let cancelledWait = Task { try await settings.installation.waitForUpdateHandoffRelease() }
        cancelledWait.cancel()
        await #expect(throws: CancellationError.self) { try await cancelledWait.value }
        #expect(try settings.isUpdatingHost())
        try settings.management.prepareLocalSubmission()
        let operatorID = CoordinatorSource.local(settings).submitterID
        try await settings.keyJobs.reply(UUID(), request: .distribution(.list), client: operatorID, on: settings) { response in
            if case .refused(let reason) = response { #expect(reason.contains("updated")) }
            else { Issue.record("A new distribution request was admitted during handoff") }
        }
        do {
            _ = try await settings.distribution.answer(.upload(UUID(), .standard), from: operatorID, settings: settings)
            Issue.record("A local upload was admitted during handoff")
        } catch { #expect(error.localizedDescription.contains("updated")) }
        settings.github.storageIsReady = true
        let download = GitHubRunnerDownload(filename: "runner.tar.gz", downloadURL: URL(string: "https://example.invalid/runner.tar.gz")!, sha256Checksum: "checksum")
        guard case .refused(let runnerChange) = await settings.github.answer(.prepareArchive(download)) else { throw HostLinkError.unexpectedReply }
        #expect(runnerChange.contains("updated"))
        do {
            _ = try await settings.repositoryEntries(.init(repository: .init(id: 1, fullName: "owner/Project"), kind: .variable, action: .set("REGION", "value", replacing: false)))
            Issue.record("Repository environment edits were admitted during handoff")
        } catch { #expect(error.localizedDescription.contains("updated")) }
        await #expect(throws: CancellationError.self) {
            try await settings.github.servePackage(.init(repository: "owner/Package", operation: .refs, protocolV2: false, gzip: false),
                                                  reply: { _ in Issue.record("A package transfer started during handoff") }, next: { .packageEnd })
        }
        #expect(throws: HostSettingsError.self) { try settings.management.waitToPair(as: .client) }
        await #expect(throws: (any Error).self) {
            try await settings.sharedCompilerCache.respond(to: .offer(.init(repository: 1, owner: 42, isPublic: true), []),
                                                          paired: { true }, ownsRunner: { _, _ in true },
                                                          reply: { _ in Issue.record("A contribution started during committed handoff") },
                                                          next: { .packageEnd })
        }
        await #expect(throws: HostSettingsError.self) { try await settings.managedMacs.pair(at: .hostPort(host: "127.0.0.1", port: 1)) }
        settings.github.signIn(opensBrowser: false)
        #expect(!settings.github.isConnecting)
        #expect(settings.github.errorMessage?.contains("updated") == true)
        do {
            _ = try await settings.saveJobOptions(.init(swiftBatching: .fixed(10)))
            Issue.record("Job defaults changed during committed handoff")
        } catch { #expect(error.localizedDescription.contains("updated")) }
        do {
            _ = try await settings.configureReleaseCloud(.enable)
            Issue.record("Cloud key recovery was admitted during handoff")
        } catch { #expect(error.localizedDescription.contains("updated")) }
        do {
            _ = try await settings.manageReleaseKeys(.list)
            Issue.record("Local key management was admitted during handoff")
        } catch { #expect(error.localizedDescription.contains("updated")) }
        do {
            _ = try await settings.installation.requestStorageDirectory(root)
            Issue.record("A direct settings/MCP storage change was admitted during handoff")
        } catch { #expect(error.localizedDescription.contains("updated")) }
        settings.runnerDraft.storageDirectory = root.appending(path: "New native storage").path
        await settings.saveStorageSelection()
        #expect(settings.runnerDraft.errors[.storage] != nil)
        #expect(try settings.installation.requestedStorageDirectory() == nil)
        settings.setPaused(false)
        #expect(settings.isPaused)
        #expect(HostSettingsReport(settings).savedPaused == false)
        #expect(!settings.savedPaused)
        let preferences = HostSettingsService(installation: settings.installation, hostRequest: bridge.request)
        let resumed = try await preferences.update(.paused(false))
        #expect(resumed.settings.first?.value == .bool(false))
        #expect(resumed.settings.first?.activeValue == .bool(true))
        #expect(throws: PublicRunnerControls.Paused.self) { try vm.checkAdmission() }
        do {
            _ = try await settings.simulatorRuntimes.answer(.install(.init(platform: .iOS, version: "26.5")), settings: settings)
            Issue.record("A runtime installation started during handoff")
        } catch HostAvailability.busy { }
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let busy = Mutex(false)
        try await settings.dispatch(operation, from: settings.management.hostID, includingManagedMacs: true, allowRuntimeDownload: false,
                                    next: { throw HostLinkError.unexpectedReply }, reply: { reply in
            if case .operation(.busy) = reply { busy.withLock { $0 = true } }
        })
        #expect(busy.withLock { $0 })
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: .now)
        let token = UUID()
        let (confirmed, confirmation) = AsyncStream<Void>.makeStream()
        let hold = Task {
            try await settings.operations.holdSubmission(submission.id, from: settings.management.hostID, token: token,
                next: { try await Task.sleep(for: .seconds(90)); return .operation(.keepalive) }, reply: { answer in
                    if case .completed = answer { confirmation.finish() }
                })
        }
        defer { hold.cancel(); _ = await hold.result }
        for await _ in confirmed {}
        let queuedOperation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)),
                                              submission: submission, submissionHold: token)
        try await settings.dispatch(queuedOperation, from: settings.management.hostID, includingManagedMacs: true, allowRuntimeDownload: false,
                                    next: { throw HostLinkError.unexpectedReply }, reply: { answer in
            guard case .operation(.busy) = answer else { throw HostLinkError.unexpectedReply }
        })
        let remote = PairedMac(pairing: .init(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let submitted = ClientJobs().submit(RunPlan(), to: remote, installation: settings.installation)
        #expect(submitted.task == nil)
        #expect(submitted.issue != nil)
        #expect(flock(descriptor, LOCK_UN) == 0)
        #expect(flock(descriptor, LOCK_SH | LOCK_NB) == 0)
        #expect(try !settings.isUpdatingHost())
        #expect(flock(descriptor, LOCK_UN) == 0)
        #expect(settings.isPaused)
        _ = try await bridge.request(.setPaused(true))
        #expect(HostSettingsReport(settings).savedPaused == true)
        #expect(settings.savedPaused)
        _ = try await bridge.request(.finishUpdate(updateID))
        #expect(settings.isPaused)
        #expect(try settings.installation.updatePauseID() == nil)
        await #expect(throws: HostSettingsError.self) { _ = try await bridge.request(.pauseForUpdate(updateID)) }
        _ = try await bridge.request(.setPaused(false))
        #expect(!settings.isPaused)
        settings.storagePreparationIsTakingLonger()
        #expect(try await settings.updateStatus().pending["nativeStorage"] == 1)
        #expect(try await settings.updateStatus().readiness == .draining)
        settings.storageDidBecomeAvailable(try settings.installation.initializeStorage())
        settings.hostState = .running
        let target = root.appending(path: "Pending native storage")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        _ = try await settings.installation.requestStorageDirectory(target)
        do {
            _ = try await settings.updateStatus()
            Issue.record("The updater used a cached native storage selection")
        } catch { #expect(error.localizedDescription.contains("saved native storage")) }
    }

    @Test func updateReadinessProtectsManagedRunnerTransfersAndExecutionLeases() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        settings.hostState = .running
        try await settings.pool.configure(maximumConcurrentJobs: 1)
        let (server, bridge) = serve(settings)
        defer { server.stop() }
        _ = try await bridge.request(.setPaused(true))
        let reservation = try #require(try await settings.pool.reserveAvailableSlot())
        try await reservation.withDescriptor { _ in
            let status = try await settings.updateStatus()
            #expect(status.pending["nativeJobs"] == 1)
            #expect(!status.ready)
        }
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let run = HostRun(operation: operation, client: .init(id: UUID(), name: "Client", key: Data()))
        settings.operations.history.begin(run)
        #expect(try await settings.updateStatus().pending["routedRuns"] == 0)
        let first = UUID()
        #expect(try settings.pauseForUpdate(first) == .acquired)
        // A managed Mac can accept an offer between the initial pause and the handoff.
        settings.operations.history.record(.operation(.accepted(checkoutDirectory: "/checkout", outputDirectory: "/output", runner: "Other Mac")), for: run.id, runnerID: UUID())
        let accepted = try await settings.updateStatus()
        #expect(accepted.pending["routedRuns"] == 1)
        #expect(accepted.readiness == .waitingForExecution)
        try settings.finishUpdate(first)
        #expect(settings.savedPaused && settings.isPaused)
        _ = try await bridge.request(.setPaused(false))
        settings.operations.history.record(.operation(.exited(0)), for: run.id)
        let collecting = try await settings.updateStatus()
        #expect(collecting.pending["routedRuns"] == 1)
        #expect(collecting.readiness == .waitingForExecution)
        let second = UUID()
        #expect(try settings.pauseForUpdate(second) == .waiting)
        #expect(!settings.isPaused)
        settings.operations.history.record(.operation(.finished(cleanupWarning: nil)), for: run.id)
        #expect(try await settings.updateStatus().pending["routedRuns"] == 0)
        #expect(try settings.pauseForUpdate(second) == .acquired)
        try settings.finishUpdate(second)
        _ = try await bridge.request(.setPaused(true))
        let image = root.appending(path: "Image")
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
        for name in ["HardwareModel", "MachineID", "AuxiliaryStorage", "System.asif", "Cache.asif"] {
            try Data(name.utf8).write(to: image.appending(path: name))
        }
        let storage = try VMStorage(initial: image, record: root.appending(path: "vm-storage.json"))
        let controls = PublicRunnerControls(installation: settings.installation, storage: storage, guestCleanup: settings.vmGuestCleanup)
        settings.vmControls = controls
        let recordCleanup = try settings.vmGuestCleanup.observer(imageRoot: image, slot: 1)
        recordCleanup(.failure(HostSettingsError("The disposable guest disk is still busy.")))
        settings.vmControls = nil
        do {
            _ = try await settings.updateStatus()
            Issue.record("A failed guest cleanup was treated as an idle VM")
        } catch { #expect(error.localizedDescription.contains("guest disk")) }
        settings.vmControls = controls
        controls.activeGuestSlots.insert(1)
        recordCleanup(.success(()))
        let recovering = try await settings.updateStatus()
        #expect(recovering.pending["vmWorkers"] == 1)
        #expect(recovering.pending["vmCleanup"] == 0)
        controls.activeGuestSlots.remove(1)
        let candidate = root.appending(path: "Candidate")
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        let candidateCleanup = try settings.vmGuestCleanup.observer(imageRoot: candidate, slot: 1)
        candidateCleanup(.failure(HostSettingsError("Candidate cleanup failed.")))
        recordCleanup(.success(()))
        #expect(settings.vmGuestCleanup.failures.count == 1)
        do {
            _ = try await settings.updateStatus()
            Issue.record("Cleanup of another image cleared a candidate's failed cleanup")
        } catch { #expect(error.localizedDescription.contains("Candidate cleanup")) }
        candidateCleanup(.success(()))
        #expect(try await settings.updateStatus().pending["vmCleanup"] == 0)
        try storage.request(root.appending(path: "Moved image").path)
        #expect(try await settings.updateStatus().pending["vmStorageMove"] == 1)
        await storage.moveIfNeeded { _, _ in
            let copying = try await settings.updateStatus()
            #expect(copying.pending["vmWorkers"] == 0)
            #expect(copying.pending["vmStorageMove"] == 1)
            #expect(!copying.ready)
        }
        #expect(storage.status(volumes: nil).error == nil)
        #expect(try await settings.updateStatus().pending["vmStorageMove"] == 0)
        try storage.request(root.appending(path: "Unsaved move").path)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        await storage.moveIfNeeded { _, _ in throw HostSettingsError("Verification failed.") }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        #expect(storage.pending == nil && storage.saveFailure != nil)
        do {
            _ = try await settings.updateStatus()
            Issue.record("An uncleared on-disk VM move was treated as drained")
        } catch { #expect(error.localizedDescription.contains("unsaved VM storage")) }
        try Data(("A" + UUID().uuidString).utf8).write(to: settings.installation.updateHandoffLock)
        let handoff = open(settings.installation.updateHandoffLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(handoff >= 0)
        defer { close(handoff) }
        #expect(flock(handoff, LOCK_EX | LOCK_NB) == 0)
        await controls.apply(.init(id: UUID(), operation: .saveStorage(directory: root.appending(path: "Another image").path)))
        #expect(controls.receipt?.error != nil)
        #expect(storage.pending == nil)
    }

    #if arch(arm64)
    @available(macOS 27, *)
    @Test func initialVMRepositoryRestorationIsNotAnEmptySelection() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        settings.hostState = .running
        settings.maximumVMCount = 1
        try await settings.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 1))
        let controls = PublicRunnerControls(installation: settings.installation)
        controls.attach(to: settings, count: 1)
        settings.vmControls = controls
        let saved = """
        {"running":[{"mac":"\(settings.management.hostID)","number":1},{"id":"\(UUID())","repository":1,"runner":9}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        try Data(saved.utf8).write(to: root.appending(path: "PublicVMRunners.json"))
        try settings.github.dispatch.restore(in: root)
        #expect(try await settings.updateStatus().pending["githubAssignments"] == 1)
        controls.update(.init(repositories: [], listening: [], readySlots: [], errors: [:], completed: [], withdrawn: [], isRestoringRepositories: true))
        #expect(try await settings.updateStatus().pending["githubAssignments"] == 1)
        controls.update(.init(repositories: [], listening: [], readySlots: [], errors: [:], completed: [], withdrawn: []))
        await #expect(throws: HostSettingsError.self) { _ = try await settings.updateStatus() }
    }

    @available(macOS 27, *)
    @Test(arguments: FailedVMImageChange.allCases)
    private func verificationCleanupFailureStaysWithTheImage(change: FailedVMImageChange) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        let directory = root.appending(path: "Verification image")
        let guest = directory.appending(path: VMGuestInfo.directoryName(1))
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        for name in ["HardwareModel", "System.asif"] { try Data(name.utf8).write(to: directory.appending(path: name)) }
        var image: VMImage? = try VMImage(root: directory)
        let recordCleanup = try settings.vmGuestCleanup.observer(imageRoot: directory, slot: 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        await #expect(throws: (any Error).self) {
            try await VMWorker.verify(try #require(image), cleanedUp: { recordCleanup($0.map { _ in () }) })
        }
        #expect(FileManager.default.fileExists(atPath: guest.path))
        #expect(settings.vmGuestCleanup.failures.count == 1)
        do {
            _ = try await settings.updateStatus()
            Issue.record("A verification cleanup failure disappeared before VM service attachment")
        } catch { #expect(error.localizedDescription.contains("cleanup needs recovery")) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        settings.recoverVMGuestCleanupForUpdate()
        #expect(settings.vmGuestCleanup.failures.count == 1)
        #expect(FileManager.default.fileExists(atPath: guest.path))
        if change == .attached {
            let attached = try #require(image)
            let controls = PublicRunnerControls(installation: settings.installation)
            controls.recoverGuestCleanup = { settings.vmGuestCleanup.recoverFailures(holding: attached, checking: {}) }
            settings.vmControls = controls
            settings.recoverVMGuestCleanupForUpdate()
            #expect(settings.vmGuestCleanup.failures.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: guest.path))
            #expect(throws: HostSettingsError.self) { _ = try VMFiles.lock(directory) }
            controls.recoverGuestCleanup = nil
            return
        }
        image = nil
        let remainingGuest: URL
        switch change {
        case .removed:
            try FileManager.default.removeItem(at: directory)
            remainingGuest = guest
        case .renamed:
            let renamed = root.appending(path: "Renamed image")
            try FileManager.default.moveItem(at: directory, to: renamed)
            remainingGuest = renamed.appending(path: VMGuestInfo.directoryName(1))
        case .abandoned:
            // A failed storage move has already removed the trusted template files.
            for name in ["HardwareModel", "System.asif", "VM.lock"] {
                let file = directory.appending(path: name)
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            }
            remainingGuest = guest
        case .attached: return
        }
        _ = try settings.pauseForUpdate(UUID())
        if change == .removed {
            #expect(settings.vmGuestCleanup.failures.count == 1)
            await #expect(throws: HostSettingsError.self) { _ = try await settings.updateStatus() }
        } else {
            #expect(settings.vmGuestCleanup.failures.isEmpty)
        }
        #expect(!FileManager.default.fileExists(atPath: remainingGuest.path))
    }

    @available(macOS 27, *)
    @Test func invalidTemplateDoesNotBecomeADeferredCleanupRequest() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        let guest = root.appending(path: VMGuestInfo.directoryName(1))
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        let image = try VMImage(root: root)
        #expect(throws: HostSettingsError.self) { try settings.vmGuestCleanup.discardInterruptedGuest(in: image, slot: 1) }
        let cleanup = try settings.vmGuestCleanup.observer(imageRoot: root, slot: 1)
        await #expect(throws: HostSettingsError.self) {
            try await VMWorker.verify(image, cleanedUp: { cleanup($0.map { _ in () }) })
        }
        #expect(settings.vmGuestCleanup.failures.isEmpty)
        _ = try settings.pauseForUpdate(UUID())
        #expect(FileManager.default.fileExists(atPath: guest.path))
    }

    @available(macOS 27, *)
    @Test func updateReportsRestoredVMsWhoseSlotsCannotReconcile() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        settings.hostState = .running
        settings.maximumVMCount = 2
        try await settings.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 1))
        let deploymentID = UUID()
        let savedDeployment = VMDeployment(initial: root.appending(path: "Image"), repositoryID: nil, coordinator: nil, pairing: deploymentID)
        try JSONEncoder().encode(savedDeployment).write(to: settings.installation.hostRoot.appending(path: "public-vm.json"))
        let controls = PublicRunnerControls(installation: settings.installation, pairingID: deploymentID)
        controls.attach(to: settings, count: 2)
        settings.vmControls = controls
        for (slot, paused, sharedLimit, count, emptyRepositories, hostPaused) in [(1, true, nil as Int?, 1, false, false), (2, false, nil, 1, false, false), (1, false, 0, 1, false, false), (1, false, nil, 1, true, false), (2, false, 1, 2, false, false), (1, false, nil, 1, false, true)] {
            try await settings.pool.configureHosted(.init(maximumConcurrentJobs: sharedLimit ?? 1, vmCount: count, shareSimulatorSlots: sharedLimit != nil))
            controls.update(.init(repositories: emptyRepositories ? [] : [.init(id: 1, fullName: "owner/Public", isPrivate: false, visibility: "public")],
                                  listening: [], readySlots: [], errors: [:], completed: [], withdrawn: []))
            let saved = """
            {"running":[{"mac":"\(deploymentID)","number":\(slot)},{"id":"\(UUID())","repository":1,"runner":9}],
             "removals":{},"scaleSets":{"1":"coordinator"}}
            """
            try Data(saved.utf8).write(to: root.appending(path: "PublicVMRunners.json"))
            try settings.github.dispatch.restore(in: root)
            settings.setPaused(hostPaused)
            settings.vmControls = nil
            #expect(try settings.pauseForUpdate(UUID()) == .waiting)
            settings.vmSetup = .init()
            await #expect(throws: HostSettingsError.self) { _ = try await settings.updateStatus() }
            settings.vmSetup = .init(phase: .running("Attaching image"))
            #expect(try await settings.updateStatus().pending["githubAssignments"] == 1)
            settings.vmSetup = nil
            settings.vmControls = controls
            await controls.apply(.init(id: UUID(), operation: .setPaused(paused)))
            let unrelated = PublicVMSlot(slot == 1 ? 2 : 1, controls: controls)
            try await unrelated.withFreshGuest {
                do {
                    _ = try await settings.updateStatus()
                    Issue.record("An unrelated idle guest hid an unavailable restored VM slot")
                } catch { #expect(error.localizedDescription.contains("public VM")) }
                if sharedLimit == 1, slot == 2 {
                    try await unrelated.claim(1, name: "owner/Public")
                    try unrelated.consume(1)
                    unrelated.release()
                    #expect(controls.activeSlots.contains(1))
                    #expect(unrelated.report?.state == .finishing)
                    #expect(try await settings.updateStatus().pending["vmWorkers"] == 1)
                }
            }
            #expect(controls.activeSlots.isEmpty)
            let reconciling = PublicVMSlot(slot, controls: controls)
            try await reconciling.withFreshGuest {
                let status = try await settings.updateStatus()
                #expect(status.pending["vmWorkers"] == 1)
            }
            #expect(try settings.updateHealth().hostState == "Running")
        }
        let orphan = """
        {"running":[{"mac":"\(UUID())","number":1},{"id":"\(UUID())","repository":1,"runner":9}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        try Data(orphan.utf8).write(to: root.appending(path: "PublicVMRunners.json"))
        try settings.github.dispatch.restore(in: root)
        do {
            _ = try await settings.updateStatus()
            Issue.record("An assignment from a removed public VM pairing waited indefinitely")
        } catch { #expect(error.localizedDescription.contains("removed pairings")) }
    }

    #endif

    @Test func updateReportsCleanupThatCannotFinishWithoutIntervention() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        let images = settings.installation.hostRoot.appending(path: "RemoteOperationCleanup/Images")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        for name in [".DS_Store", UUID().uuidString] { try Data("unrelated".utf8).write(to: images.appending(path: name)) }
        #expect(try await settings.updateStatus().pending["cleanupRecords"] == 0)
        let record = settings.installation.hostRoot.appending(path: "RemoteOperationCleanup").appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: true)
        let lease = open(record.appending(path: "lease").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(lease >= 0)
        defer { close(lease) }
        #expect(flock(lease, LOCK_SH | LOCK_NB) == 0)
        #expect(try await settings.updateStatus().pending["cleanupRecords"] == 1)
        #expect(flock(lease, LOCK_UN) == 0)
        do {
            _ = try await settings.updateStatus()
            Issue.record("An orphaned cleanup receipt was treated as work that would finish itself")
        } catch {
            #expect(error.localizedDescription.contains(record.path))
        }
        try FileManager.default.removeItem(at: record)
        settings.storagePreparationFailed(CocoaError(.fileReadCorruptFile))
        do {
            _ = try await settings.updateStatus()
            Issue.record("A terminated storage preparation was treated as work that would finish itself")
        } catch { #expect(error.localizedDescription.contains("preparation failure")) }
    }

    @Test func knownServiceStatesKeepTheirWireNames() throws {
        let hosts: [(HostState, String)] = [
            (.starting, "Starting"), (.preparingStorage, "Preparing storage"),
            (.stillPreparingStorage, "Still preparing storage"), (.waitingForStorage, "Waiting for storage"),
            (.running, "Running"), (.needsAttention, "Needs attention"), (.stopping, "Stopping"),
        ]
        let runners: [(RunnerServiceState, String)] = [
            (.starting, "Starting"), (.listening, "Listening for GitHub jobs"), (.running, "Running"),
            (.stopped, "Stopped"), (.failed, "Needs attention"), (.individualService, "Individual service"),
            (.paused, "Paused"), (.finishing, "Finishing a job"), (.preparingVM, "Preparing VM"),
            (.waitingForSlot, "Waiting for a shared slot"), (.waitingForMemory, "Waiting for memory"),
            (.waitingForJob, "Waiting for a job"), (.startingJob, "Starting job"), (.offline, "Offline"),
            (.movingStorage, "Moving storage"), (.off, "Off"), (.waitingForRepositories, "Waiting for repositories"),
        ]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for (state, name) in hosts {
            #expect(try decoder.decode(HostState.self, from: encoder.encode(name)) == state)
            #expect(try decoder.decode(String.self, from: encoder.encode(state)) == name)
        }
        for (state, name) in runners {
            #expect(try decoder.decode(RunnerServiceState.self, from: encoder.encode(name)) == state)
            #expect(try decoder.decode(String.self, from: encoder.encode(state)) == name)
        }
    }

    @Test(arguments: ["Refreshing cache", "", " Running ", "同期中"])
    func unknownServiceStatesKeepTheirWireNames(_ name: String) throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let wire = try encoder.encode(name)
        let host = try decoder.decode(HostState.self, from: wire)
        let runner = try decoder.decode(RunnerServiceState.self, from: wire)
        #expect(host == .unknown(name))
        #expect(runner == .unknown(name))
        #expect(host.rawValue == name)
        #expect(runner.rawValue == name)
        #expect(try decoder.decode(String.self, from: encoder.encode(host)) == name)
        #expect(try decoder.decode(String.self, from: encoder.encode(runner)) == name)
    }

    @Test func aNewerMacsStatesRemainVisibleAfterReportDecoding() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        settings.runners = [.init(directory: root, name: "Example", state: .starting, configurationError: nil)]
        settings.publicVM = .init(repositoryID: 0, repository: nil, state: .starting,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: .init(time: .now, clock: nil, cpu: nil, memory: nil),
                           slots: [.init(number: 1, state: .starting, guest: nil, error: nil)]))
        var wire = try #require(JSONSerialization.jsonObject(with: encoder.encode(HostSettingsReport(settings))) as? [String: Any])
        wire["hostState"] = "Refreshing storage"
        var runners = try #require(wire["runners"] as? [[String: Any]])
        runners[0]["state"] = "Refreshing runner"
        wire["runners"] = runners
        var vm = try #require(wire["publicVM"] as? [String: Any])
        vm["state"] = "Refreshing VMs"
        var details = try #require(vm["details"] as? [String: Any])
        var slots = try #require(details["slots"] as? [[String: Any]])
        slots[0]["state"] = "Refreshing guest"
        details["slots"] = slots
        vm["details"] = details
        wire["publicVM"] = vm
        let report = try decoder.decode(HostSettingsReport.self, from: JSONSerialization.data(withJSONObject: wire))
        #expect(report.hostState == .unknown("Refreshing storage"))
        #expect(report.stateTitle == "Refreshing storage")
        #expect(report.stateSymbol == "circle")
        #expect(report.stateTint == .secondaryLabelColor)
        #expect(report.runners.first?.state == .unknown("Refreshing runner"))
        #expect(report.publicVM?.state == .unknown("Refreshing VMs"))
        #expect(report.publicVM?.availability == "Refreshing VMs")
        #expect(report.publicVM?.details?.slots?.first?.state == .unknown("Refreshing guest"))
        let reencoded = try #require(JSONSerialization.jsonObject(with: encoder.encode(report)) as? [String: Any])
        #expect(NSDictionary(dictionary: reencoded).isEqual(to: wire))
    }

    @Test func auditPreservesTheSettingsClientAcrossXPC() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let coordinator = host(installation)
        defer { await closeAuditLogs(coordinator) }
        let (server, bridge) = serve(coordinator)
        defer { server.stop() }
        let service = HostSettingsService(installation: installation, hostRequest: bridge.request)
        _ = try await service.update(.paused(true), source: .mcp)
        _ = try await service.update(.paused(false))
        guard case .audit(let page) = await coordinator.answerAudit(.list(.init(category: "configuration"))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(page.events.map(\.source) == ["cli", "mcp"])
    }

    @Test func repositoryRequestsUseSavedSelectionAndPreserveTheGUIDraft() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        let first = GitHubRepository(id: 1, fullName: "owner/First")
        let second = GitHubRepository(id: 2, fullName: "owner/Second")
        try GitHubHostConfiguration(repositories: [first, second]).save(to: record)
        let github = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory))
        github.selectedRepositoryIDs = []
        let settings = host(installation, github: github)
        defer { await closeAuditLogs(settings) }
        let (server, bridge) = serve(settings)
        defer { server.stop() }

        guard case .repositories(let before, _, let supportsWorkloadPauses) = try await bridge.request(.getRepositories(root: installation.hostRoot)) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(supportsWorkloadPauses == true)
        let legacyRequest = try JSONDecoder().decode(HostSettingsBridgeRequest.self, from: Data(#"{"getRepositories":{}}"#.utf8))
        guard case .repositories(_, _, let legacySupport) = try await bridge.request(legacyRequest) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(legacySupport == false)
        #expect(before.selectedRepositoryIDs == [1, 2])
        #expect(before.choices.map(\.fullName) == ["owner/First", "owner/Second"])
        guard case .repositories(let updated, let error, _) = try await bridge.request(.selectRepositoriesWithPrivateRunners([1])) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(updated.selectedRepositoryIDs == [1])
        #expect(error?.contains("pending") == true)
        #expect(try GitHubHostConfiguration.load(from: record).repositories == [first])
        #expect(github.selectedRepositoryIDs.isEmpty)

        guard case .rejectedSelection(let unchanged, _) = try await bridge.request(.selectRepositoriesWithPrivateRunners([1, 999])) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(unchanged.selectedRepositoryIDs == [1])
        #expect(try GitHubHostConfiguration.load(from: record).repositories == [first])
    }

    @Test func runtimeCatalogOffersOneDownloadPerCompatibleOSVersion() throws {
        let runtime: [String: Any] = [
            "category": "simulator", "platform": "com.apple.platform.iphoneos",
            "simulatorVersion": ["version": "27.0"], "fileSize": 200,
        ]
        func entry(_ fields: [String: Any]) -> [String: Any] { runtime.merging(fields) { _, value in value } }
        let data = try PropertyListSerialization.data(fromPropertyList: ["downloadables": [
            runtime, entry(["fileSize": 100, "architectures": ["arm64"]]),
            entry(["platform": "com.apple.platform.xros"]),
            entry(["fileSize": 50, "hostRequirements": ["maxHostVersion": "26.99.0"]]),
            entry(["fileSize": 25, "hostRequirements": ["minXcodeVersion": "27.2"]]),
        ]], format: .binary, options: 0)
        let downloads = try RuntimeDownload.decodeCatalog(data, macOS: "27.0", xcode: "27.1", architecture: "arm64")
        #expect(downloads.map(\.minimumBytes) == [100, 200])
        let intel = try RuntimeDownload.decodeCatalog(data, macOS: "27.0", xcode: "27.1", architecture: "x86_64")
        #expect(intel.map(\.release.platform) == [.iOS])
        #expect(downloads.first?.release == .init(platform: .iOS, version: "27.0"))
    }

    @Test func runnerHistoryFollowsElapsedTimeWhenTheClockChanges() {
        let session = UUID()
        let first = RunnerMetricSample(time: .now, clock: .init(session: session, elapsed: 0), cpu: nil, memory: nil)
        let next = RunnerMetricSample(time: first.time.addingTimeInterval(-3600), clock: .init(session: session, elapsed: 5), cpu: nil, memory: nil)
        var history = RunnerMetricHistory()
        history.append(first)
        history.append(next)
        history.append(first)
        #expect(history.samples == [first, next])
    }

    @Test func commandsReadAndChangeTheCoordinatorAsAClientDoes() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let settings = host(installation)
        defer { await closeAuditLogs(settings) }
        let (server, bridge) = serve(settings)
        defer { server.stop() }
        func perform(_ request: HostLinkRequest) async throws -> HostSettingsReport {
            let reply = try await HostControl.reply(to: request, over: bridge)
            guard case .settings(let report) = reply else { throw CocoaError(.coderInvalidValue) }
            return report
        }

        let differentRoot = root.appending(path: "Different")
        await #expect(throws: HostSettingsError.self) {
            try await bridge.request(.getRepositories(root: differentRoot))
        }
        await #expect(throws: HostSettingsError.self) {
            try await bridge.request(.updateRunnerLimits(.init(macOSJobs: 1, vmCount: 0), root: differentRoot))
        }
        await #expect(throws: HostSettingsError.self) {
            try await bridge.request(.setWorkloadPaused(true, workload: .simulator, root: differentRoot))
        }
        #expect(installation.pausedWorkloads().isEmpty)
        _ = try await bridge.request(.setWorkloadPaused(true, workload: .simulator, root: installation.hostRoot))
        #expect(installation.pausedWorkloads() == [.simulator] && !installation.isPaused())
        _ = try await bridge.request(.setWorkloadPaused(false, workload: .simulator, root: installation.hostRoot))
        let capacity = try await bridge.request(.getVMCapacity(root: installation.hostRoot))
        guard case .vmCapacity(0) = capacity else {
            Issue.record("A service without a template must allow disabling VMs.")
            return
        }
        #expect(try await perform(.settings(.setPaused(true))).isPaused)
        #expect(installation.isPaused())
        #expect(try await perform(.settings(.saveRunnerLabels(["fast", "gpu"]))).runnerLabels == ["fast", "gpu"])
        #expect(try installation.runnerLabels() == ["fast", "gpu"])
        settings.sampleResources()
        let status = try await perform(.settings(.read))
        let sample = try #require(status.resourceSample)
        let client = PairedMacSettings()
        client.show(status)
        client.show(status)
        #expect(client.resourceHistory.samples == [sample])
        #expect(status.isPaused && status.runnerLabels == ["fast", "gpu"])

        // The service's reason for refusing is the command's failure. This service was not started by launchd.
        await #expect(throws: HostSettingsError.self) { _ = try await perform(.settings(.restart)) }
        // A request that the service takes only from a paired Mac is refused as well.
        await #expect(throws: HostSettingsError.self) { _ = try await perform(.unpair) }

        // `host configure` asks for the window's other changes, here the job limit and the Simulator retention.
        await settings.configureDefaultPool()
        await settings.refreshPoolStatus()
        let custom = try HostControl.Configure.parse(["--swift-build", "latest", "--swift-build-repository", "tools/fork",
                                                      "--swift-build-asset", "build.tar.gz"])
        let encodedRequests = try JSONEncoder().encode(custom.settingsRequests)
        let requests = try JSONDecoder().decode([HostSettingsRequest].self, from: encodedRequests)
        guard case .saveJobDefaults(let edits) = requests.first else { throw HostLinkError.unexpectedReply }
        #expect(edits.swiftBuild == .github(source: .init(repository: "tools/fork", asset: "build.tar.gz"), tag: nil))
        #expect(throws: (any Error).self) { try HostControl.Configure.parse(["--swift-build", "v1.2.3"]) }
        #expect(throws: (any Error).self) { try HostControl.Configure.parse(["--swift-build-repository", "tools/fork"]) }
        #expect(throws: (any Error).self) { try HostControl.Configure.parse(["--swift-build", "none", "--swift-build-asset", "file"]) }
        let configure = try HostControl.Configure.parse(["--maximum-jobs", "2", "--macos-jobs", "1", "--check-jobs", "3", "--simulator-retention", "forever"])
        for request in configure.settingsRequests { _ = try await perform(.settings(request)) }
        let savedPool = try #require(try settings.pool.configuration())
        #expect(savedPool.maximumConcurrentJobs == 2 && savedPool.simulatorRetention == .forever)
        #expect(savedPool.macOSJobs == 1 && savedPool.checkJobs == 3)
        let combined = try HostControl.Configure.parse(["--macos-jobs", "0", "--vm-count", "1", "--share-simulator-slots", "true"])
        #expect(combined.settingsRequests.count == 1)
        let request = try #require(combined.settingsRequests.first)
        guard case .configureSharedRunner = request else {
            Issue.record("A legacy peer could ignore the requested VM limit.")
            return
        }
        settings.maximumVMCount = 2
        let combinedReport = try await perform(.settings(request))
        #expect(combinedReport.poolStatus?.configuration.vmCount == 1)
        #expect(combinedReport.poolStatus?.configuration.shareSimulatorSlots == true)
        #expect(combinedReport.poolStatus?.configuration.macOSJobs == 0)
        let service = HostSettingsService(installation: installation, hostRequest: { request in
            if case .updateRunnerLimits = request {
                Issue.record("An older XPC service could ignore the sharing setting.")
            }
            return try await bridge.request(request)
        })
        let separate = try await service.update(.pool(.init(maximumConcurrentJobs: 3, shareSimulatorSlots: false)))
        #expect(separate.settings.first { $0.key == "shareSimulatorSlots" }?.value == .bool(false))
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == 3)
        #expect(throws: (any Error).self) { try HostControl.Configure.parse(["--vm-count", "3"]) }
        _ = try HostControl.Repositories.parse(["list", "--visibility", "public"])
        _ = try HostControl.Repositories.parse(["add", "owner/Project", "--visibility", "private"])
        #expect(throws: (any Error).self) { try HostControl.Repositories.parse(["remove", "--visibility", "public"]) }
        #expect(throws: (any Error).self) { try HostControl.Configure.parse(["--repositories", "1", "--mac", "Second Mac"]) }
        #expect(throws: (any Error).self) { try HostControl.Configure.parse(["--repositories", "1", "--maximum-jobs", "2"]) }

        // `xcode-runner host settings` changes the labels and the pause through the service as well, and gets its refusal.
        _ = try await bridge.request(.setPaused(false))
        #expect(!installation.isPaused())
        await #expect(throws: HostSettingsError.self) { _ = try await bridge.request(.updateRunnerLabels(["one,two"])) }
        #expect(try installation.runnerLabels() == ["fast", "gpu"])

        // The service's pairings and its reasons for refusing reach a command the same way.
        #expect(try await HostControl.pairing(.read, over: bridge).clients.isEmpty)
        await #expect(throws: HostSettingsError.self) {
            _ = try await HostControl.pairing(.refuse, over: bridge)
        }
    }

    @Test func statusReportsTheSelectedBuildAndHandlesOlderReports() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        settings.runners = [
            RunnerSettingsRow(directory: root.appending(path: "runner"), name: "Example", state: .running, configurationError: nil),
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        func fields(_ value: some Encodable) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any])
        }

        var wire = try fields(HostSettingsReport(settings))
        var slotFields = try #require(wire["runnerSlots"] as? [String: Any])
        let family = slotFields.removeValue(forKey: "macFamily") as? String
        #expect(family == RunnerMacFamily.current?.rawValue)
        wire["runnerSlots"] = slotFields
        wire.removeValue(forKey: "buildProvenance")
        wire.removeValue(forKey: "isInstallingSwiftBuild")
        func decode(_ fields: [String: Any]) throws -> HostSettingsReport {
            try JSONDecoder().decode(HostSettingsReport.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let older = try decode(wire)
        #expect(older.runnerSlots.macFamily == nil)
        #expect(older.isInstallingSwiftBuild == nil)
        #expect(older.defaultPoolError == nil)
        #expect(older.runnerLabelsReadError == nil)
        #expect(older.storageReadError == nil)
        let hostStatus = try fields(HostControl.Status.Output(older))
        #expect(hostStatus["buildProvenance"] is NSNull)
        #expect(hostStatus["defaultPoolError"] == nil)
        #expect(hostStatus["runnerLabelsReadError"] == nil)
        #expect(hostStatus["storageReadError"] == nil)

        let provenance = ["sourceCommit": String(repeating: "a", count: 40), "builtAt": "2026-01-01T00:00:00Z"]
        wire["buildProvenance"] = provenance
        wire["defaultPoolError"] = "Could not save the default execution pool settings."
        wire["runnerLabelsReadError"] = "Could not read the runner labels."
        wire["storageReadError"] = "Could not read the saved storage folder."
        let newer = try decode(wire)
        struct PreviousReport: Decodable {
            let runnerLabels: [String]
            let savedStorageDirectory: URL?
        }
        let previous = try JSONDecoder().decode(PreviousReport.self, from: encoder.encode(newer))
        #expect(previous.runnerLabels == older.runnerLabels)
        #expect(previous.savedStorageDirectory == older.savedStorageDirectory)

        let id = UUID()
        let readAt = Date(timeIntervalSince1970: 42)
        let online = ManagedMacsReport.Mac(id: id, name: "Runner", status: .online, settings: newer, readAt: readAt)
        let runnerStatus = try fields(HostControl.Status.Output(online))
        #expect(runnerStatus["id"] as? String == id.uuidString)
        #expect(runnerStatus["status"] as? [String: [String: String]] == ["online": [:]])
        #expect(runnerStatus["readAt"] as? String == "1970-01-01T00:00:42Z")
        #expect(runnerStatus["buildProvenance"] as? [String: String] == provenance)
        #expect(runnerStatus["defaultPoolError"] as? String == "Could not save the default execution pool settings.")
        #expect(runnerStatus["runnerLabelsReadError"] as? String == "Could not read the runner labels.")
        #expect(runnerStatus["storageReadError"] as? String == "Could not read the saved storage folder.")
        #expect(runnerStatus["hostState"] as? String == hostStatus["hostState"] as? String)
        #expect(runnerStatus["hostState"] as? String == older.hostState.rawValue)
        #expect((runnerStatus["runners"] as? [[String: String]])?.map { $0["name"] } == ["Example"])
        #expect((hostStatus["runners"] as? [[String: String]])?.map { $0["name"] } == ["Example"])
        #expect(runnerStatus["settings"] == nil)

        let offline = ManagedMacsReport.Mac(id: id, name: "Runner", status: .notFound, settings: newer, readAt: readAt)
        let cached = try fields(HostControl.Status.Output(offline))
        #expect(cached["buildProvenance"] is NSNull)
        #expect(cached["readAt"] as? String == runnerStatus["readAt"] as? String)

        let unavailable = ManagedMacsReport.Mac(id: id, name: "Runner", status: .notFound, settings: nil, readAt: nil)
        let missing = try fields(HostControl.Status.Output(unavailable))
        #expect(missing["status"] as? [String: [String: String]] == ["notFound": [:]])
        #expect(missing["buildProvenance"] is NSNull)
        #expect(missing["readAt"] == nil && missing["hostState"] == nil && missing["runners"] == nil)

        var dedicated = offline
        var sampler = RunnerMetricSampler()
        dedicated.publicVM = PublicRunnerStatus(
            repositoryID: 7, repository: "owner/Project", state: .running,
            details: .init(cpuCount: 6, memoryBytes: 12 << 30, volumeFreeBytes: nil, guest: nil,
                           hostSample: sampler.sample(), isPaused: false, vmCount: 2)
        )
        var shared = try #require(dedicated.publicVM)
        shared.details?.hosted = true
        var slots = RunnerSlots(state: .available, available: 3)
        slots.macFamily = "Mac Studio"
        let capacity = RunnerMacStatus(id: id, name: "Runner", slots: slots)
        let runner = RunnerMacStatus(id: id, name: "Runner", slots: .init(state: .unknown), publicVM: shared)
        let merged = runner.withNativeCapacity(from: [capacity])
        #expect(merged.slots == capacity.slots && merged.publicVM == shared)
        var polledVM = merged
        polledVM.publicVM?.details?.hostSample = sampler.sample()
        polledVM.publicVM?.state = .waitingForMemory
        #expect(merged.withNativeCapacity(from: [polledVM]).publicVM?.state == .waitingForMemory)
        #expect(polledVM.withNativeCapacity(from: [merged]).publicVM?.state == .waitingForMemory)
        #expect(capacity.withNativeCapacity(from: [polledVM]).publicVM == nil)
        let failed = RunnerMacStatus(id: id, name: "Runner", slots: .init(state: .unknown, reason: "Timeout"))
        let offlineVM = merged.withNativeCapacity(from: [failed])
        #expect(offlineVM.publicVM?.state == .offline)
        #expect(offlineVM.slots.macFamily == "Mac Studio")
        #expect(offlineVM.withNativeCapacity(from: [polledVM]).publicVM == polledVM.publicVM)
        #expect(offlineVM.withNativeCapacity(from: [merged]).publicVM?.state == .offline)
        let refreshing = RunnerMacStatus(id: id, name: "Runner", slots: .init(state: .refreshing, available: nil))
        let pending = merged.withNativeCapacity(from: [refreshing])
        #expect(pending.publicVM == shared && pending.slots.active == nil && pending.slots.available == nil)
        #expect(HostControl.Runners.summary(merged).contains("owner/Project"))
        let group = HostControl.Runners.Group(host: "Coordinator", runnerMacs: [merged], error: "One peer was unreachable.")
        let inventory = try RunnerInventory(report: encoder.encode([group]))
        #expect(inventory.warning == group.error)
        let observed = try #require(inventory.runners.first)
        #expect(observed.slots == merged.slots && observed.publicVM?.details?.vmCount == 2)
        #expect(observed.publicVM?.state == shared.state.rawValue)
        let failure = HostControl.Runners.Group(host: "Coordinator", runnerMacs: nil, error: "Offline")
        #expect(try RunnerInventory.failureReason(encoder.encode([failure])) == "Offline")
        #expect(throws: (any Error).self) { _ = try RunnerInventory(report: Data("[]".utf8)) }
        let live = try fields(HostControl.Status.Output(dedicated))
        #expect(live["status"] as? [String: [String: String]] == ["online": [:]])
        let vm = try #require(live["publicVM"] as? [String: Any])
        #expect((vm["details"] as? [String: Any])?["vmCount"] as? Int == 2)
        #expect(live["buildProvenance"] is NSNull && live["runners"] == nil)
        dedicated.publicVM?.state = .offline
        let expired = try fields(HostControl.Status.Output(dedicated))
        #expect(expired["status"] as? [String: [String: String]] == ["notFound": [:]])
        #expect(expired["publicVM"] != nil && expired["isPaused"] == nil)
    }

    @Test func storageReadingsExtendTheStatusWithoutChangingOlderFields() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let settings = host(HostInstallation(homeDirectory: root))
        settings.sampleResources()
        let volume = UUID().uuidString
        settings.jobStorage = .init(startedAt: .now, freeBytes: 42, volumeUUID: volume, totalBytes: 256)
        settings.publicVM = .init(repositoryID: 0, repository: nil, state: .running,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: 12, volumeTotalBytes: 256, volumeUUID: volume, guest: nil,
                           hostSample: .init(time: .now, clock: nil, cpu: nil, memory: nil), hosted: true))
        let report = HostSettingsReport(settings)
        struct PreviousReport: Decodable {
            struct VM: Decodable {
                struct Details: Decodable {
                    let volumeFreeBytes: Int64?
                    let hostSample: RunnerMetricSample
                }
                let details: Details?
            }
            let runnerSlots: RunnerSlots
            let resourceSample: RunnerMetricSample?
            let publicVM: VM?
        }
        let data = try JSONEncoder().encode(report)
        #expect(try JSONDecoder().decode(HostSettingsReport.self, from: data) == report)
        let previous = try JSONDecoder().decode(PreviousReport.self, from: data)
        #expect(previous.runnerSlots == report.runnerSlots)
        #expect(previous.resourceSample == report.resourceSample)
        #expect(previous.publicVM?.details?.volumeFreeBytes == 12)
        #expect(previous.publicVM?.details?.hostSample == report.publicVM?.details?.hostSample)
        let status = try JSONEncoder().encode(HostControl.Status.Output(report))
        let fields = try #require(JSONSerialization.jsonObject(with: status) as? [String: Any])
        #expect(fields["jobStorageFreeBytes"] as? Int == 42)
        #expect(fields["jobStorageTotalBytes"] as? Int == 256)
        #expect(fields["jobStorageVolumeUUID"] as? String == volume)
    }

    @Test(arguments: [false, true])
    func commandsConnectTheCoordinatorToGitHub(revoked: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let transport = GitHubTestTransport([
            .init(path: "/login/device/code", body: #"{"device_code":"device-secret","user_code":"USER-CODE","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"token-secret"}"#),
            .init(path: "/user", body: #"{"id":1,"login":"owner"}"#),
            .init(path: "/user/installations", body: #"{"installations":[]}"#),
            .init(path: "/user/installations", body: #"{"message":"Bad credentials"}"#, status: 401),
        ])
        let client = await transport.client
        // The coordinator asks GitHub for the token once the test lets its wait end, as after the code is entered.
        let authorized = AsyncStream<Void>.makeStream()
        let authentication = GitHubAuthentication(clientID: "app", client: client, store: MemorySecretStore(), sleep: { _ in
            for await _ in authorized.stream { return }
        })
        var opened: [URL] = []
        let github = GitHubHostSettings(
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            app: GitHubApp(clientID: "app", slug: "host-app"), client: client, authentication: authentication,
            openURL: { opened.append($0); return true }
        )
        let settings = host(installation, github: github)
        defer { await closeAuditLogs(settings) }
        let (server, bridge) = serve(settings)
        defer { server.stop() }
        func perform(_ request: GitHubRequest) async throws -> GitHubReport {
            let reply = try await HostControl.reply(to: .github(request), over: bridge)
            guard case .github(let report) = reply else { throw CocoaError(.coderInvalidValue) }
            return report
        }

        // The command gets the code to enter, and the coordinator opens no browser for a sign-in that a command started.
        #expect(try await perform(.signIn).isConnecting)
        try await waitUntil { github.deviceAuthorization != nil }
        let waiting = try await perform(.read)
        #expect(waiting.signInCode?.userCode == "USER-CODE")
        #expect(waiting.accountLogin == nil)
        #expect(opened.isEmpty)

        authorized.continuation.yield()
        try await waitUntil { github.account != nil && !github.isConnecting }
        #expect(try await perform(.read).accountLogin == "owner")
        if revoked {
            let failed = try await perform(.reloadRepositories)
            #expect(failed.accountLogin == nil && failed.errorMessage != nil)
        }
        try await HostControl.change(.signOut, on: nil, over: bridge)
        #expect(try await perform(.read).accountLogin == nil)

        // With no saved sign-in, reloading succeeds without asking GitHub for repositories.
        try await HostControl.change(.reloadRepositories, on: nil, over: bridge)
        #expect(github.account == nil)
        #expect(github.errorMessage == nil)
    }

    @Test func repositoryCommandsReportTheSavedSelection() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        let saved = GitHubRepository(id: 1, fullName: "owner/Old", isPrivate: true, visibility: "private")
        try GitHubHostConfiguration(repositories: [saved]).save(to: record)
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let listing: [GitHubTestTransport.Reply] = [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":2,"full_name":"team/Project","private":true,"visibility":"private","owner":{"id":42}}]}"#),
        ]
        let transport = GitHubTestTransport(listing + [
            .init(path: "/user/installations", body: #"{"message":"Network unavailable"}"#, status: 503),
            .init(path: "/user/installations", body: #"{"message":"No access"}"#, status: 403),
        ] + listing + listing)
        let client = await transport.client
        let github = GitHubHostSettings(
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store)
        )
        await github.restore()
        let settings = host(installation, github: github)
        defer { await closeAuditLogs(settings) }
        let (server, bridge) = serve(settings)
        defer { server.stop() }

        func output(_ arguments: String...) async throws -> Any {
            let command = try HostControl.Repositories.parse(arguments + ["--visibility", "private"])
            let result = try await command.output(on: nil, over: bridge)
            return try JSONSerialization.jsonObject(with: JSONEncoder().encode(result))
        }

        github.storageIsReady = true
        let added = try #require(try await output("add", "team/project") as? [String: Any])
        #expect(Set(added.keys) == ["id", "fullName", "selected", "requiresReauthorization"])
        #expect(added["id"] as? Int == 2)
        #expect(added["fullName"] as? String == "team/Project")
        #expect(added["selected"] as? Bool == true)
        #expect(added["requiresReauthorization"] as? Bool == false)
        try await waitForObservation { !github.isSavingSelection }

        // The error from synchronizing after the add is still in the reply to the next successful save.
        let failure = try #require(github.errorMessage)
        #expect(failure.contains("Network unavailable"))
        await #expect(throws: HostSettingsError.self) {
            try await HostControl.change(.reloadRepositories, on: nil, over: bridge)
        }
        #expect(github.report.registrationNeedsRetry)
        #expect(github.errorMessage?.contains("No access") == true)
        for _ in 0..<2 {
            try await HostControl.change(.reloadRepositories, on: nil, over: bridge)
            #expect(github.errorMessage == failure)
            #expect(github.report.registrationNeedsRetry)
        }
        github.storageIsReady = false
        let removed = try #require(try await output("remove", saved.fullName) as? [String: Any])
        #expect(Set(removed.keys) == Set(added.keys))
        #expect(removed["id"] as? Int == saved.id)
        #expect(removed["fullName"] as? String == saved.fullName)
        #expect(removed["selected"] as? Bool == false)
        #expect(removed["requiresReauthorization"] as? Bool == false)
        try await waitForObservation { !github.isSavingSelection }
        // GitHub no longer lists the removed repository, so only the newly selected one remains.
        let listed = try #require(try await output("list") as? [NSDictionary])
        #expect(listed == [added as NSDictionary])
        let updated = try #require(try await output("cache-branch", "team/project", "--branch", "release/main") as? [String: Any])
        #expect(updated["cacheBranch"] as? String == "release/main")
        #expect(try GitHubHostConfiguration.load(from: record).cacheBranches?[2] == "release/main")
        let cleared = try #require(try await output("cache-branch", "team/project", "--branch", "") as? [String: Any])
        #expect(cleared["cacheBranch"] == nil)
        #expect(try GitHubHostConfiguration.load(from: record).cacheBranches?[2] == nil)

        // A directory at the settings path prevents the coordinator from saving the next edit.
        try FileManager.default.removeItem(at: record)
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: false)
        let error = try await #require(throws: HostSettingsError.self) {
            _ = try await output("remove", "team/Project")
        }
        #expect(HostControl.exitCode(for: error).rawValue != 0)
        #expect(HostControl.fullMessage(for: error).contains("github-host.json"))
        #expect(github.savedRepositoryIDs == [2])
        await github.shutDown()
    }

    @Test func githubReloadFailsUntilTheCoordinatorCanReadItsSettings() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: record)
        let transport = GitHubTestTransport([
            .init(path: "/login/device/code", body: #"{"error":"incorrect_client_credentials","error_description":"The Client ID is incorrect."}"#),
        ])
        let client = await transport.client
        let github = GitHubHostSettings(
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: MemorySecretStore())
        )
        let settings = host(installation, github: github)
        defer { await closeAuditLogs(settings) }
        let (server, bridge) = serve(settings)
        defer { server.stop() }

        let error = try await #require(throws: HostSettingsError.self) {
            try await HostControl.change(.reloadRepositories, on: nil, over: bridge)
        }
        let reason = try #require(github.report.configurationReadError)
        #expect(HostControl.exitCode(for: error).rawValue != 0)
        #expect(error.message.contains(reason))
        #expect(error.message.contains("xcode-runner host github reload"))
        try await HostControl.change(.signOut, on: nil, over: bridge)

        github.signIn(opensBrowser: false)
        try await waitUntil { !github.isConnecting }
        #expect(github.report.errorMessage?.contains("The Client ID is incorrect.") == true)

        let repository = GitHubRepository(id: 1, fullName: "owner/Existing")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        try await HostControl.change(.reloadRepositories, on: nil, over: bridge)
        #expect(github.report.errorMessage == nil)
        #expect(github.savedRepositoryIDs == [repository.id])
    }

    @Test(arguments: [false, true])
    func githubReloadRetriesUnreadableCredentials(repairBothAtOnce: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let record = installation.hostRoot.appending(path: "github-host.json")
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: record)
        let store = MemorySecretStore()
        try store.write(Data("invalid".utf8))
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":2,"full_name":"owner/New"}]}"#),
        ])
        let client = await transport.client
        let github = GitHubHostSettings(
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: store)
        )
        await github.restore()
        #expect(github.report.configurationReadError != nil)
        #expect(github.errorMessage?.contains("Could not access GitHub credentials") == true)
        let settings = host(installation, github: github)
        defer { await closeAuditLogs(settings) }
        let (server, bridge) = serve(settings)
        defer { server.stop() }

        let repository = GitHubRepository(id: 1, fullName: "owner/Existing")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        if !repairBothAtOnce {
            let error = try await #require(throws: HostSettingsError.self) {
                try await HostControl.change(.reloadRepositories, on: nil, over: bridge)
            }
            #expect(HostControl.exitCode(for: error).rawValue != 0)
            #expect(error.message.contains("Could not access GitHub credentials"))
            #expect(github.report.errorMessage == error.message)
            #expect(github.report.configurationReadError == nil)
            #expect(github.account == nil)
            #expect(github.savedRepositoryIDs == [repository.id])
        }

        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        try await HostControl.change(.reloadRepositories, on: nil, over: bridge)
        let report = github.report
        #expect(report.configurationReadError == nil)
        #expect(report.errorMessage == nil)
        #expect(report.accountLogin == "owner")
        #expect(report.savedRepositoryIDs == [repository.id])
        #expect(report.selectableRepositories.map(\.fullName) == ["owner/Existing", "owner/New"])
    }

    @Test func scopedPauseKeepsTheRunnerCheckedForSupportWhenItsNameIsReused() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = host(HostInstallation(homeDirectory: root))
        defer { await closeAuditLogs(settings) }
        let original = UUID(), replacement = UUID()
        var checked = false
        var changed: UUID?
        var inventory = settings.managedMacsRelay.report(for: UUID(), on: settings)
        func report(_ id: UUID) -> HostLinkReply {
            inventory.macs = [.init(id: id, name: "Runner", status: .online, settings: HostSettingsReport(settings), readAt: .now)]
            inventory.runnerMacs = []
            return .macs(inventory)
        }
        let server = ScriptedSettingsServer { request in
            switch request {
            case .macs(.read(refreshing: nil)): return report(checked ? replacement : original)
            case .macs(.read(refreshing: let id)):
                #expect(id == original)
                checked = true
                return report(original)
            case .macs(.setWorkloadPaused(let paused, let workload, let id)):
                #expect(paused && workload == .simulator)
                changed = id
                return report(id)
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.stop() }
        try await HostControl.setWorkloadPaused(true, workload: .simulator, host: nil, mac: "Runner", over: server.bridge)
        #expect(checked && changed == original)
    }

    @Test func commandsReachAManagedRunner() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = self.host(HostInstallation(homeDirectory: root.appending(path: "Host")))
        let managed = self.host(HostInstallation(homeDirectory: root.appending(path: "Managed")), named: "Managed")
        defer { await closeAuditLogs(host, managed) }
        // The coordinator pairs with the Mac as a person does after seeing the same code on both.
        managed.management.allowManagement()
        try await waitUntil { managed.management.pairingWindow?.port != nil }
        let pairing = Task {
            try await host.managedMacs.pair(at: local(managed.management.pairingWindow?.port))
        }
        try await waitUntil { host.managedMacs.codeConfirmation != nil && managed.management.pairingWindow?.request?.code != nil }
        host.managedMacs.confirmCode()
        managed.management.allowPairing()
        let mac = try await pairing.value
        try await waitUntil { managed.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: mac.id, at: try local(managed.management.managementPort))
        let (server, bridge) = serve(host)
        defer { server.stop() }

        // The command names the Mac as the coordinator lists it, and the coordinator passes the change on as for a paired Mac.
        let paused = try await HostControl.managed("Managed", on: nil, over: bridge) { .setPaused(true, mac: $0) }
        #expect(paused.id == mac.id && paused.settings?.isPaused == true)
        #expect(paused.hostID == nil)
        #expect(managed.installation.isPaused())
        let storage = try managed.installation.initializeStorage()
        try await managed.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1))
        await managed.refreshPoolStatus()
        await managed.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        let volume = try #require(managed.xcodeStorageAccess.deniedVolume)
        let encoder = JSONEncoder()
        let hostStatus = try await HostControl.Status.output(host: nil, mac: nil, over: bridge)
        let runnerStatus = try await HostControl.Status.output(host: nil, mac: mac.id.uuidString, over: bridge)
        let hostFields = try #require(JSONSerialization.jsonObject(with: encoder.encode(hostStatus)) as? [String: Any])
        let runnerFields = try #require(JSONSerialization.jsonObject(with: encoder.encode(runnerStatus)) as? [String: Any])
        #expect(hostFields["isPaused"] as? Bool == false)
        #expect(runnerFields["isPaused"] as? Bool == true)
        #expect(hostFields["xcodeStorageAccessDeniedOnVolume"] is NSNull)
        #expect(hostFields["xcodeStorageWarning"] == nil)
        #expect(runnerFields["xcodeStorageAccessDeniedOnVolume"] as? String == volume)
        let warning = try #require(runnerFields["xcodeStorageWarning"] as? String)
        #expect(warning.contains("macOS tests. This Mac will retry automatically."))
        let (localServer, localBridge) = serve(managed)
        defer { localServer.stop() }
        let pairingStatus = try await HostControl.pairing(.read, over: localBridge)
        let pairingFields = try #require(JSONSerialization.jsonObject(with: encoder.encode(pairingStatus)) as? [String: Any])
        #expect(pairingFields["xcodeStorageAccessDeniedOnVolume"] as? String == volume)
        #expect(pairingFields["xcodeStorageWarning"] == nil)
        let local = try await HostControl.Status.output(host: nil, mac: nil, over: localBridge)
        let localFields = try #require(JSONSerialization.jsonObject(with: encoder.encode(local)) as? [String: Any])
        #expect(localFields["xcodeStorageAccessDeniedOnVolume"] as? String == volume)
        #expect(localFields["xcodeStorageWarning"] as? String == warning)
        await #expect(throws: HostSettingsError.self) {
            _ = try await HostControl.Status.output(host: nil, mac: "Another Mac", over: bridge)
        }

        let developer = root.appending(path: "Fixture Xcode.app/Contents/Developer")
        let tools = developer.appending(path: "usr/bin")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(["CFBundleShortVersionString": "27.2"])
            .write(to: developer.deletingLastPathComponent().appending(path: "version.plist"))
        for (name, script) in [
            "xcodebuild": """
                case "$1" in
                    -downloadPlatform) test "$2 $3 $4" = 'iOS -buildVersion 26.5' && touch "$DEVELOPER_DIR/installed";;
                    *) exit 1;;
                esac
                """,
            "xcrun": """
                if test "$1" = xcodebuild; then shift; exec "$DEVELOPER_DIR/usr/bin/xcodebuild" "$@"; fi
                if test "$*" = '--find xcodebuild'; then echo "$DEVELOPER_DIR/usr/bin/xcodebuild"; exit 0; fi
                if test "$*" = 'xcdevice list --timeout 1'; then
                    echo '[{"identifier":"mac","platform":"com.apple.platform.macosx","name":"My Mac","available":true,"architecture":"arm64e"},{"identifier":"sim","platform":"com.apple.platform.iphonesimulator","name":"Phone","available":true,"architecture":"x86_64"},{"identifier":"device","platform":"com.apple.platform.iphoneos","name":"Device","available":true,"architecture":"arm64e.x1"}]'
                    exit 0
                fi
                if test "$*" = 'simctl runtime match list -j'; then cat "$DEVELOPER_DIR/matches.json"; exit; fi
                case "$*" in 'simctl list runtimes --json'|'simctl list --json') ;; *) exit 1;; esac
                if test -f "$DEVELOPER_DIR/installed"; then
                    cat "$DEVELOPER_DIR/inventory.json"
                else
                    echo '{"runtimes":[]}'
                fi
                """,
        ] {
            let url = tools.appending(path: name)
            try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let identifier = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
        let installed: [String: Any] = [
            "identifier": identifier, "name": "iOS 26.5", "version": "26.5", "buildversion": "23F77",
            "isAvailable": true, "supportedDeviceTypes": [["identifier": "phone"]], "supportedArchitectures": ["arm64", "x86_64"],
        ]
        let other = installed.merging(["buildversion": "23F10", "supportedDeviceTypes": [["identifier": "other"]]]) { _, new in new }
        try JSONSerialization.data(withJSONObject: ["runtimes": [other, installed], "devicetypes": [], "devices": [identifier: [["udid": "sim"]]]])
            .write(to: developer.appending(path: "inventory.json"))
        _ = try managed.installation.saveDeveloperDirectory(developer)
        let pane = MacPaneModel(macs: host.managedMacs, id: mac.id, removed: {})
        guard case .installation(let started) = try await pane.runtimes(.install(.init(platform: .iOS, version: "26.5"))) else {
            throw HostLinkError.unexpectedReply
        }
        func runtimes(_ request: SimulatorRuntimeRequest) async throws -> SimulatorRuntimeReply {
            try await HostControl.reply(to: .simulatorRuntimes(request, mac: mac.id), over: bridge).runtimeReply()
        }
        try await waitUntil {
            guard case .installation(let current) = try await runtimes(.status(started.id)) else { throw HostLinkError.unexpectedReply }
            if let error = current.error { throw HostSettingsError(error) }
            return current.finished
        }
        guard case .list(let inventory) = try await runtimes(.list(available: false)) else { throw HostLinkError.unexpectedReply }
        #expect(inventory.mac == "Managed")
        #expect(inventory.installed.map(\.buildVersion) == ["23F10", "23F77"])
        let destinations = XcodeInvocation(.test, arguments: [
            "--destination=platform=macOS", "--", "-destination", "platform=macOS,id=mac,arch=arm64",
            "-destination", "platform=iOS Simulator,id=sim,arch=arm64",
            "-destination", "platform=iOS,id=device,arch=arm64",
        ])
        try await destinations.checkDestination(savedXcode: developer, allowRuntimeDownload: false)
        let matches = developer.appending(path: "matches.json")
        try Data(#"{"iphoneos26.5":{"chosenRuntimeBuild":"23F77"}}"#.utf8).write(to: matches)
        let test = XcodeInvocation(.test, arguments: ["--simulator-runtime=\(identifier)", "--simulator-device-type=phone"])
        try await test.checkDestination(savedXcode: developer, jobXcode: developer.path, allowRuntimeDownload: false)
        let otherDevice = XcodeInvocation(.test, arguments: ["--simulator-runtime=\(identifier)", "--simulator-device-type=other"])
        await #expect(throws: RemoteOperationFailure.self) {
            try await otherDevice.checkDestination(savedXcode: developer, jobXcode: developer.path, allowRuntimeDownload: false)
        }
        try Data("{}".utf8).write(to: matches)
        try await test.checkDestination(savedXcode: developer, jobXcode: developer.path, allowRuntimeDownload: false)

        await managed.management.shutDown()
        await host.managedMacs.shutDown()
    }

    @Test func aCommandPairsTheCoordinatorWithAMacToManageGivenItsCode() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = self.host(HostInstallation(homeDirectory: root.appending(path: "Host")))
        let managed = self.host(HostInstallation(homeDirectory: root.appending(path: "Managed")), named: "Managed")
        defer { await closeAuditLogs(host, managed) }
        let (server, bridge) = serve(host)
        defer { server.stop() }
        /// Lists the Mac as found on the network once the coordinator looks for Macs, while it waits for a coordinator.
        func find() async throws {
            _ = try await managed.answer(pairing: .allow(.coordinator))
            try await waitUntil { managed.management.pairingWindow?.port != nil && host.managedMacs.isDiscovering }
            host.managedMacs.pairableMacsChanged([.init(
                id: UUID().uuidString, name: "Managed", endpoint: try local(managed.management.pairingWindow?.port)
            )])
        }

        // Another code than the coordinator's ends the pairing on the coordinator.
        var shown: [String] = []
        let refused = Task {
            try await HostControl.pairManagedMac(named: "Managed", on: nil, timeout: .seconds(30), over: bridge) {
                shown.append($0.code)
            } otherCode: { shown.last == "000000" ? "111111" : "000000" }
        }
        try await find()
        await #expect(throws: HostSettingsError.self) { _ = try await refused.value }
        #expect(host.managedMacs.macs.isEmpty)
        try await waitUntil { !host.managedMacs.isPairing }
        _ = try await managed.answer(pairing: .cancel)
        // The Mac no longer advertises the wait that ended.
        host.managedMacs.pairableMacsChanged([])

        // Each Mac's command gets the other's code, as an agent that runs both passes them on.
        let pairing = Task {
            try await HostControl.pairManagedMac(named: "Managed", on: nil, timeout: .seconds(30), over: bridge) {
                shown.append($0.code)
            } otherCode: {
                try await waitUntil { managed.management.pairingWindow?.request?.code != nil }
                let macCode = try #require(managed.management.pairingWindow?.request?.code)
                _ = try await managed.answer(pairing: .confirm(code: try #require(shown.last)))
                return macCode
            }
        }
        try await find()
        let report = try await pairing.value
        #expect(report.pairedMac?.name == "Managed" && report.macs.map(\.name) == ["Managed"])
        #expect(report.macs.first?.hostID == nil)
        #expect(managed.management.coordinator?.name == "Coordinator")

        await managed.management.shutDown()
        await host.managedMacs.shutDown()
    }

    private func host(_ installation: HostInstallation, github: GitHubHostSettings? = nil, named name: String = "Coordinator",
                      beginActivity: @escaping RunActivity.Begin = RunActivity.begin,
                      managedStore: MemorySecretStore = MemorySecretStore(), managementStore: MemorySecretStore = MemorySecretStore()) -> HostSettingsModel {
        HostSettingsModel(
            installation: installation, github: github,
            management: HostManagement(store: managementStore, name: name, advertises: false),
            managedMacs: PairedMacs(store: managedStore, name: name, role: .coordinator, browses: false), beginActivity: beginActivity
        )
    }

    /// Starts the settings service of a service, and connects to it as a command does.
    private func serve(_ settings: HostSettingsModel) -> (server: HostSettingsServer, bridge: HostSettingsBridge) {
        let listener = NSXPCListener.anonymous()
        let server = HostSettingsServer(settings: settings, listener: listener)
        server.start()
        return (server, HostSettingsBridge(endpoint: listener.endpoint))
    }
}

@MainActor
private final class ScriptedSettingsServer: NSObject, NSXPCListenerDelegate, HostSettingsBridgeProtocol {
    private let listener = NSXPCListener.anonymous()
    private let answer: @MainActor (HostLinkRequest) async throws -> HostLinkReply
    var bridge: HostSettingsBridge { HostSettingsBridge(endpoint: listener.endpoint) }

    init(answer: @escaping @MainActor (HostLinkRequest) async throws -> HostLinkReply) {
        self.answer = answer
        super.init()
        listener.delegate = self
        listener.activate()
    }

    func stop() { listener.invalidate() }

    nonisolated func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: HostSettingsBridgeProtocol.self)
        connection.exportedObject = self
        connection.activate()
        return true
    }

    nonisolated func link(_ request: Data, withReply reply: @escaping HostServiceReply) {
        Task { @MainActor in
            do { reply(try JSONEncoder().encode(await answer(JSONDecoder().decode(HostLinkRequest.self, from: request))), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    nonisolated func settings(_ request: Data, withReply reply: @escaping HostServiceReply) { reply(nil, "Unexpected settings request") }
    nonisolated func pairing(_ request: Data, withReply reply: @escaping HostServiceReply) { reply(nil, "Unexpected pairing request") }
}
