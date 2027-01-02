@testable import CompilerCacheKit
import ComputeKit
import DistributionKit
import Foundation
import Darwin
import RunnerBuildKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    #if arch(arm64)
    @available(macOS 27, *)
    @Test func publicVMOnCoordinatorWithdrawsOnPauseAndReceivesLocalJob() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 1
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 1))
        let dispatch = host.github.dispatch
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9])
        dispatch.open(intake)
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 1)
        controls.update(dispatch.plan([.init(id: 1, fullName: "owner/Project1", isPrivate: false, visibility: "public")],
                                      for: host.management.hostID))
        let slot = PublicVMSlot(1, controls: controls)
        let location = GitHubJobDispatch.Slot(mac: host.management.hostID, number: 1)
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { for fd in sockets { close(fd) } }
        let wire = try VMWire(sockets[0])
        let clock = ManualClock()
        let idle = try await HostLink.$clock.withValue(clock) {
            try await slot.backOff(discardedJob: true)
            clock.advance(by: .seconds(10))
            return Task { try await slot.waitForJob(on: wire, at: location, coordinator: nil) }
        }
        defer { idle.cancel() }
        try await clock.waitForTimer(after: .seconds(5))
        #expect(dispatch.capacity(for: 1) == 0)
        clock.advance(by: .seconds(5))
        try await waitUntil { dispatch.capacity(for: 1) == 1 }
        await controls.apply(.init(id: UUID(), operation: .setPaused(true)))
        #expect(try await idle.value == nil)
        #expect(dispatch.capacity(for: 1) == 0)
        await controls.apply(.init(id: UUID(), operation: .setPaused(false)))
        let pressured = try await HostLink.$clock.withValue(clock) {
            try await slot.backOff(discardedJob: true)
            clock.advance(by: .seconds(45))
            return Task { try await slot.waitForJob(on: wire, at: location, coordinator: nil) }
        }
        defer { pressured.cancel() }
        try await waitUntil { dispatch.capacity(for: 1) == 1 }
        controls.update(dispatch.plan(controls.repositories, for: host.management.hostID))
        controls.memoryPressure = 2
        #expect(slot.isReady(for: 1))
        controls.memoryPressure = 4
        #expect(try await pressured.value == nil)
        #expect(dispatch.capacity(for: 1) == 0)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() }
        controls.memoryPressure = 2
        try await slot.runIfAvailable {
            let waiting = Task { try await slot.waitForJob(on: wire, at: location, coordinator: nil) }
            defer { waiting.cancel() }
            try await waitUntil { dispatch.capacity(for: 1) == 1 }
            try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
            let job = try #require(try await waiting.value)
            #expect(job.jit == "one-job" && job.runnerID == 9)
            #expect(slot.report?.repository == "owner/Project1")
            try slot.consume(1)
            slot.release()
            try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: nil, in: intake)
            try await dispatch.finish(location, id: job.id, error: nil)
        }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
    }

    @available(macOS 27, *)
    @Test func publicVMReoffersAnUnclaimedGuestAfterTheCoordinatorDropsItsOffer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 3, count: 32))
        let location = GitHubJobDispatch.Slot(mac: pairing.id, number: 1)
        let dispatch = host.github.dispatch
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9, 10])
        dispatch.open(intake)
        let repository = GitHubRepository(id: 1, fullName: "owner/Project1", isPrivate: false, visibility: "public")
        let controls = PublicRunnerControls(installation: host.installation)
        controls.update(dispatch.plan([repository], for: pairing.id))
        let slot = PublicVMSlot(1, controls: controls)
        let (failures, failed) = AsyncStream<Void>.makeStream()
        let (server, endpoint) = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { request, reply, next in
            guard case .publicVMReady = request else { throw HostLinkError.unexpectedReply }
            do {
                _ = try await dispatch.offer(location, pinned: nil) { job in
                    if job.runnerID == 9 {
                        let provisioning = dispatch.plan([repository], for: pairing.id)
                        #expect(provisioning.readySlots.isEmpty && provisioning.registeredSlots == [1])
                        throw HostLinkError.timedOut
                    }
                    try await reply(.runnerJob(job))
                    guard case .runnerReceived(job.id) = try await next() else { throw HostLinkError.unexpectedReply }
                    try await reply(.completed)
                }
            } catch HostLinkError.timedOut {
                // The registration is gone but the waiting Mac has received neither a job nor EOF.
                failed.yield()
                _ = try await next()
            }
        }
        defer { server.cancel() }
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { for fd in sockets { close(fd) } }
        let wire = try VMWire(sockets[0])
        let clock = ManualClock()
        let waiting = HostLink.$clock.withValue(clock) {
            Task { try await slot.waitForJob(on: wire, at: location, coordinator: pairing, endpoint: endpoint) }
        }
        defer { waiting.cancel() }
        try await HostLink.within(.seconds(15)) { @MainActor in
            try await waitUntil { dispatch.capacity(for: 1) == 1 }
            let active = dispatch.plan([repository], for: pairing.id)
            controls.update(active, requestedAt: clock.now, slots: [slot])
            #expect(slot.isReady(for: 1))
            #expect(slot.report?.state == .waitingForJob)
            controls.planUnavailable()
            #expect(slot.report?.state == .waitingForCoordinator)
            controls.update(active, requestedAt: clock.now, slots: [slot])
            try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
            for await _ in failures { break }
        }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        #expect(dispatch.capacity(for: 1) == 0)
        clock.advance(by: HostLink.requestTimeout + PairedMacs.settingsInterval)
        controls.update(dispatch.plan([repository], for: pairing.id), requestedAt: clock.now, slots: [slot])
        #expect(!slot.isReady(for: 1))
        #expect(slot.report?.state == .waitingForCoordinator)
        try await HostLink.within(.seconds(12)) { @MainActor in
            try await waitUntil { slot.claimed == 1 }
        }
        let job = try #require(try await waiting.value)
        #expect(job.runnerID == 10)
        slot.release()
        try await waitUntil { dispatch.awaitingExit(repository: 1, runner: job.runnerID) }
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: nil, in: intake)
        try await dispatch.finish(location, id: job.id, error: nil)
        #expect(dispatch.activeAssignmentCount == 0)
    }

    func nativeFolder(at root: URL, repository: Int, kind: RunnerWorkload = .simulator) throws -> NativeRunnerFolder {
        let directory = RunnerDirectory(url: root.appending(path: "\(repository)-\(kind.rawValue)", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
        try Data().write(to: directory.url.appending(path: ".xcode-runner-host"))
        try JSONEncoder().encode(["workFolder": "Work"]).write(to: directory.registrationFile)
        let registration = try directory.configureJobRunner(repositoryID: repository, labels: [kind.rawValue])
        return try NativeRunnerFolder(directory, registration: registration, xcode: nil)
    }

    @Test func nativePoolOffersExcludeDirectRunsAndWaiters() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let pool = host.pool
        let a = try nativeFolder(at: root, repository: 1)
        let b = try nativeFolder(at: root, repository: 2)
        let mac = try nativeFolder(at: root, repository: 1, kind: .macOS)
        let limits = try await pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 0))
        #expect(NativeRunnerFolder.enabled(a.registration, limits: limits, access: host.xcodeStorageAccess))
        #expect(!NativeRunnerFolder.enabled(mac.registration, limits: limits, access: host.xcodeStorageAccess))
        let idle = try await pool.status()
        #expect(NativeRunnerSlot.choices([a, b], status: idle, failures: [:]) == [[1: a, 2: b]])
        let waiter = try await pool.enqueue(requestedAt: .now)
        let queued = try await pool.status()
        #expect(NativeRunnerSlot.choices([a, b], status: queued, failures: [:]).isEmpty)
        let busy = try await pool.withLocalSlot(waiting: waiter) { _ in try await pool.status() }
        #expect(busy?.waitingJobCount == 0)
        #expect(NativeRunnerSlot.choices([a, b], status: busy, failures: [:]).isEmpty)
    }

    @Test func sharedPoolPausedWaitersLeaveNativeOffersAndVMSlotsAvailable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await host.management.shutDown(); await closeAuditLogs(host) }
        try host.management.setAdmin(true, for: shown.id)
        host.hostState = .running
        let pool = host.pool
        let configuration = try await pool.configure(.init(maximumConcurrentJobs: 1, vmCount: 1, shareSimulatorSlots: true))
        #expect(configuration.macOSJobs == nil && configuration.checkJobs == nil)
        let folder = try nativeFolder(at: root, repository: 1)
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: .now)
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "",
            command: .xcode(.init(.build, arguments: ["--destination=platform=macOS"])), submission: submission, submissionHold: token)
        var occupiedSlot = try await pool.reserveAvailableSlot()
        try #require(occupiedSlot != nil)
        guard case .busy = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        #expect((try await pool.status())?.waitingJobCount == 1)
        occupiedSlot = nil
        _ = await host.readRunnerSlots()
        let original = try #require(try FileManager.default.contentsOfDirectory(at: pool.directory, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("waiter-") })
        let collision = pool.directory.appending(path: "retained-" + original.lastPathComponent)
        try Data("keep".utf8).write(to: collision)
        let answer = try await HostLink.send(.settings(.setWorkloadPaused(true, workload: .macOS)),
            to: endpoint, key: shown.pairing.symmetricKey, identity: shown.id.uuidString)
        guard case .settings(let saved) = answer else { throw HostSettingsError("Pause reply: \(answer)") }
        #expect(saved.pausedWorkloads == [.macOS] && saved.pausePublicationWarning?.contains("saved") == true)
        #expect(saved.runnerSlots.status == .refreshing && saved.runnerSlots.available == nil && saved.runnerSlots.active == nil)
        #expect(saved.jobCounts == nil && saved.activeJobsForRestart == nil)
        let output = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(HostControl.Status.Output(saved))) as? [String: Any])
        #expect(output["pausePublicationWarning"] as? String == saved.pausePublicationWarning)
        let listener = NSXPCListener.anonymous()
        let server = HostSettingsServer(settings: host, listener: listener)
        server.start()
        defer { server.stop() }
        let bridge = HostSettingsBridge(endpoint: listener.endpoint)
        let bridgeAnswer = try await bridge.request(.setWorkloadPaused(true, workload: .macOS, root: host.installation.hostRoot))
        guard case .cleanupFailed(let warning) = bridgeAnswer else { throw HostSettingsError("Pause bridge reply: \(bridgeAnswer)") }
        #expect(warning == saved.pausePublicationWarning)
        let updateID = UUID()
        try await waitForObservation { host.configurationWorkForUpdate == 0 }
        await #expect(throws: HostSettingsError.self) { _ = try await bridge.request(.pauseForUpdate(updateID)) }
        #expect(try host.installation.updatePauseID() == updateID)
        guard case .cleanupFailed = try await bridge.request(.finishUpdate(updateID)) else { throw HostLinkError.unexpectedReply }
        #expect(try host.installation.updatePauseID() == nil)
        #expect(!host.isPaused && host.pausedWorkloads == [.macOS])
        #expect(host.pausedWorkloads == [.macOS] && host.workloadPauseErrors[.macOS] == nil)
        #expect(host.pauseError?.contains("saved") == true && host.runnerScanError == nil)
        #expect(HostSettingsReport(host).pausePublicationWarning?.contains("saved") == true)
        let failedPublication = try #require(try await pool.status())
        #expect(failedPublication.waitingJobCount == 1 && failedPublication.admissionWaitingJobCount == 0)
        #expect(NativeRunnerSlot.choices([folder], status: failedPublication, failures: [:]) == [[1: folder]])
        await host.audit.flush()
        guard case .audit(let changes) = await host.answerAudit(.list(.init(category: "configuration"))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(changes.events.contains { $0.event == "runner.pause" && $0.details["workload"] == "macos" && $0.outcome == "succeeded" })
        #expect(try Data(contentsOf: collision) == Data("keep".utf8))
        try FileManager.default.removeItem(at: collision)
        host.setWorkloadPaused(true, workload: .macOS)
        try await waitForObservation { host.runnerSlots.status == .available && host.runnerSlots.available == 1 }
        #expect(host.workloadPauseErrors[.macOS] == nil)
        #expect(host.pauseError == nil)
        #expect(host.runnerSlots.waiting == 1 && host.runnerSlots.available == 1)
        #expect(host.poolStatus?.waitingJobCount == 1 && host.poolStatus?.availableSlots == 1)
        #expect(HostSettingsReport(host).jobSummary == "0 running · 1 waiting · Limit 1")
        let queued = await host.operations.history.report().runs
        #expect(queued.map(\.state) == [.queued] && queued.first?.id.submission == submission.id)
        #expect(queued.first?.requestedAt == submission.requestedAt)
        let status = try #require(try await pool.status())
        #expect(status.waitingJobCount == 1 && status.activeJobCount == 0 && status.admissionWaitingJobCount == 0)
        #expect(NativeRunnerSlot.choices([folder], status: status, failures: [:]) == [[1: folder]])
        let report = await host.readRunnerSlots()
        #expect(report.available == 1 && report.waiting == 1 && report.limit == 1)
        #expect(report.workloads?.count == 1)
        let shared = try #require(report.workloads?.first)
        #expect(shared.name == "Shared native jobs" && shared.reason == nil && shared.admissionWaiting == 0)
        let sharedWorkloads = try #require(shared.sharedWorkloads)
        #expect(sharedWorkloads[RunnerWorkload.macOS.rawValue] == .paused)
        #expect(Set(sharedWorkloads.keys) == Set(RunnerWorkload.allCases.map(\.rawValue)))
        #expect(shared.capacity.contains("Paused queues: macOS") && shared.available == 1)
        #expect(try JSONDecoder().decode(RunnerSlots.self, from: JSONEncoder().encode(report)) == report)
        var guest = try await pool.reserveVM(1, forJob: true)
        #expect(guest != nil)
        let occupied = await host.readRunnerSlots()
        #expect(occupied.active == 0 && occupied.occupiedSlots == 1)
        #expect(occupied.workloads?.first?.capacity.hasPrefix("1 of 1") == true)
        let sample = RunnerMacStatus(name: "Runner", slots: occupied)
        let activity = RunnerActivity(sample: sample, report: nil)
        #expect(activity.runnerDetail == "1 of 1 in use")
        #expect(RunnerSummary([RunnerCardData(mac: sample, activity: activity)]).waiting == 1)
        guest = nil
        let checks = try await pool.enqueue(requestedAt: .now)
        defer { try? checks.withdraw() }
        let checkSlot = try #require(try await pool.reserve(checks))
        try await checkSlot.withDescriptor { _ in }
        host.setWorkloadPaused(true, workload: .simulator)
        #expect((await host.readRunnerSlots()).available == 1)
        host.setWorkloadPaused(true, workload: .checks)
        let paused = await host.readRunnerSlots()
        #expect(paused.status == .nativePaused && paused.available == 0 && paused.waiting == 1)
        try Data("keep".utf8).write(to: original)
        guard case .settings(let unpublished) = await host.answer(.setWorkloadPaused(false, workload: .macOS)) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(unpublished.pausedWorkloads == [.simulator, .checks] && unpublished.pausePublicationWarning != nil)
        guard case .busy = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        #expect(FileManager.default.fileExists(atPath: collision.path))
        #expect(try Data(contentsOf: original) == Data("keep".utf8))
        let retrying = await host.operations.history.report().runs
        #expect(retrying.map(\.state) == [.queued] && retrying.first?.id.submission == submission.id)
        #expect(retrying.first?.requestedAt == submission.requestedAt)
        try FileManager.default.removeItem(at: original)
        guard case .settings(let resumed) = await host.answer(.setWorkloadPaused(false, workload: .macOS)) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(resumed.runnerSlots.status == .refreshing && resumed.runnerSlots.available == nil && resumed.pausePublicationWarning == nil)
        let current = await host.readRunnerSlots()
        #expect(current.available == 0 && current.waiting == 1)
        #expect((try await pool.status())?.waitingJobCount == 1)
        guard case .accepted = try await admission(operation, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
        #expect(try pool.configuration() == configuration)
    }

    @Test func macOSJobsUseTheVerifiedDiskImageAcrossRestarts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let host = managedMac(at: root)
        let storage = try host.installation.initializeStorage()
        let image = XcodeJobImage(storage: storage, installation: host.installation)
        defer {
            do {
                try await host.audit.close()
                try await image.eject()
                try FileManager.default.removeItem(at: root)
            } catch { Issue.record(error) }
        }
        host.storageDidBecomeAvailable(storage)
        let mac = try nativeFolder(at: root, repository: 1, kind: .macOS)
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1))
        let original = storage.buildDirectory.appending(path: "previous")
        try Data("original".utf8).write(to: original)
        func check() async {
            await host.refreshXcodeStorageAccess(in: storage, run: { tool, file, disclaim in
                if file.deletingLastPathComponent().path == storage.buildDirectory.path {
                    return .exited(disclaim ? 1 : 0)
                }
                return try await XcodeStorageAccess.runLipo(tool, file: file, disclaim: disclaim)
            }, isExternal: { _ in true })
        }
        try Data("unrelated".utf8).write(to: storage.macOSJobImage)
        await check()
        #expect(host.macOSStorage == nil)
        #expect(HostPairingReport(host.management).xcodeStoragePreparationError?.contains(storage.macOSJobImage.path) == true)
        #expect(try Data(contentsOf: storage.macOSJobImage) == Data("unrelated".utf8))
        try FileManager.default.removeItem(at: storage.macOSJobImage)
        await check()
        #expect(host.xcodeStoragePreparationError == nil)
        let jobs = try #require(host.macOSStorage)
        #expect(jobs.directory.path == image.jobs.path)
        #expect(host.activeStorageDirectory == storage.directory)
        #expect(host.xcodeStorageAccess.deniedVolume == nil)
        let slot = NativeRunnerSlot(service: UUID(), workload: .macOS, number: 0, coordinator: nil, folders: [1: mac])
        let target = try await slot.claim(1, on: host)
        let selected = try #require(slot.jobStorage)
        #expect(target.workFolder == jobs.workDirectory.appending(component: mac.directory.name).path)
        slot.release(on: host)
        let environment = host.installation.environment(for: selected, cacheStorage: storage)
        let hosted = try #require(try HostInstallation.hostedConfiguration(environment: environment))
        #expect(hosted.storage.buildDirectory.path == jobs.buildDirectory.path)
        #expect(hosted.cacheStorage.directory.path == storage.directory.path)
        let mixed = XcodeInvocation(.test, arguments: ["--destination=platform=iOS Simulator", "--", "-destination", "platform=macOS"])
        #expect(try host.jobStorage(for: .simulator, command: .xcode(mixed))?.directory == jobs.directory)
        let simulator = XcodeInvocation(.test, arguments: ["--destination=platform=iOS Simulator"])
        #expect(try host.jobStorage(for: .simulator, command: .xcode(simulator))?.directory == storage.directory)
        let previous = jobs.buildDirectory.appending(path: "retained")
        try Data("retained".utf8).write(to: previous)
        let again = try #require(try await image.prepare(createIfNeeded: false))
        #expect(again.volumeUUID == jobs.volumeUUID)
        let destination = root.appending(path: "Moved")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let conflict = jobs.directory.appending(path: "Nested")
        try FileManager.default.createDirectory(at: conflict, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await host.installation.requestStorageDirectory(conflict) }
        try FileManager.default.removeItem(at: conflict)
        _ = try await host.installation.requestStorageDirectory(destination)
        await #expect(throws: (any Error).self) { try await host.installation.prepareStorageForLaunch() }
        #expect(try host.installation.storage()?.directory == storage.directory)
        // Leave the backing device attached, as can happen on an interrupted mount.
        try await runFixtureTool("/usr/sbin/diskutil", ["unmount", host.installation.macOSJobMount.path])
        await #expect(throws: (any Error).self) { try await slot.claim(1, on: host) }
        #expect(slot.selected == nil)
        let installation = host.installation
        await host.refreshXcodeStorageAccess(in: storage) { _, file, disclaim in
            if disclaim, file.deletingLastPathComponent().path == jobs.buildDirectory.path, try installation.developerDirectory() == nil {
                try installation.saveDeveloperDirectory(root)
                await host.refreshPoolStatus()
                return .exited(0)
            }
            return .exited(disclaim ? 1 : 0)
        }
        #expect(host.savedDeveloperDirectory != nil)
        #expect(host.macOSStorage == nil)
        #expect(throws: HostAvailability.self) { try host.jobStorage(for: .simulator, command: .xcode(mixed)) }
        try installation.saveDeveloperDirectory(nil)
        await host.refreshPoolStatus()
        await check()
        let remounted = try #require(host.macOSStorage)
        #expect(remounted.volumeUUID == jobs.volumeUUID)
        #expect(try Data(contentsOf: previous) == Data("retained".utf8))
        #expect(try Data(contentsOf: original) == Data("original".utf8))
        let wrongDisk = HostInstallation.Storage(directory: storage.directory, volumeUUID: UUID().uuidString)
        await #expect(throws: HostInstallation.ConfigurationError.self) { try await XcodeJobImage(storage: wrongDisk, installation: host.installation).eject() }
        try await RemoteOperations.requireStorage(jobs)
        let moved = try await host.installation.waitForStorageForLaunch(beforeMigration: { active in
            try await host.operations.prepareForMigration(active)
        }, onUnavailable: { error in Issue.record(error) })
        let copy = XcodeJobImage(storage: moved, installation: host.installation)
        defer {
            do { try await copy.eject() }
            catch { Issue.record(error) }
        }
        let restarted = managedMac(at: root)
        defer { await closeAuditLogs(restarted) }
        restarted.storageDidBecomeAvailable(moved)
        let readable = managedMac(at: root)
        defer { await closeAuditLogs(readable) }
        readable.storageDidBecomeAvailable(moved)
        try Data().write(to: installation.macOSJobMount)
        await readable.refreshXcodeStorageAccess(in: moved) { _, _, _ in .exited(0) }
        #expect(readable.xcodeStorageAccess.deniedVolume == nil)
        #expect(HostSettingsReport(readable).xcodeStorageWarning?.contains(installation.macOSJobMount.path) == true)
        try FileManager.default.removeItem(at: installation.macOSJobMount)
        await restarted.refreshXcodeStorageAccess(in: moved) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        #expect(restarted.mountedJobStorage?.directory.path == copy.jobs.path)
        #expect(restarted.macOSStorage == nil)
        #expect(restarted.xcodeStorageAccess.deniedVolume != nil)
        await restarted.refreshXcodeStorageAccess(in: moved) { _, _, _ in .exited(0) }
        let mounted = try #require(restarted.macOSStorage)
        #expect(try Data(contentsOf: mounted.buildDirectory.appending(path: "retained")) == Data("retained".utf8))
    }

    @Test func aMoveCleansUpInterruptedOperationsInTheOriginalJobImage() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        let image = XcodeJobImage(storage: storage, installation: host.installation)
        let files = FileManager.default
        defer {
            await host.management.shutDown()
            await closeAuditLogs(host)
            do {
                try await image.eject()
                try files.removeItem(at: root)
            } catch { Issue.record(error) }
        }
        await host.refreshXcodeStorageAccess(in: storage, run: { _, file, disclaim in
            .exited(disclaim && file.deletingLastPathComponent().path == storage.buildDirectory.path ? 1 : 0)
        }, isExternal: { _ in true })
        let jobs = try #require(host.macOSStorage)
        try Data().write(to: directory.appending(path: "block-cleanup"))
        let status = try await RemoteOperationClient.run(
            .xcode(.init(.build)), in: Checkout.containing(directory), on: shown, at: endpoint,
            outputDirectory: root.appending(path: "Output"), warning: { _ in }
        ) { _ in }
        #expect(status == 3)
        let build = jobs.buildDirectory.appending(path: "Remote")
        let leftover = build.appending(path: try #require(files.contentsOfDirectory(atPath: build.path).first))
        try #require(chflags(leftover.appending(path: "Job/CleanupBlocked").path, 0) == 0)
        try await image.eject()
        try await host.operations.prepareForMigration(storage)
        let reopened = try #require(try await image.prepare(createIfNeeded: false))
        #expect(reopened.directory == jobs.directory)
        #expect(!files.fileExists(atPath: leftover.path))
    }

    @Test func xcodeStorageAccessWithdrawsAndRestoresOnlyMacOSOffers() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let storage = try host.installation.initializeStorage()
        let limits = try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 1))
        let folders = try RunnerWorkload.allCases.map { try nativeFolder(at: root, repository: 1, kind: $0) }
        let service = UUID()
        func report(_ configuration: HostExecutionPool.Configuration) -> NativeReport {
            NativeReport(service: service, folders: folders.filter {
                NativeRunnerFolder.enabled($0.registration, limits: configuration, access: host.xcodeStorageAccess)
            })
        }
        let id = host.management.hostID
        let other = UUID()
        let jobs = try #require(host.github.native[.macOS])
        let initial = report(limits)
        var disabled = limits
        disabled.macOSJobs = 0
        let withoutMacOS = report(disabled)
        _ = try await host.github.nativePlan(initial, from: id)
        try jobs.updateLabels([1: ["xcode-27"]], for: other)
        #expect(jobs.commonLabels(for: 1, on: [id, other]) == [RunnerWorkload.macOS.rawValue])
        let (intake, _) = try await publicIntake(1, at: root, runners: [])
        jobs.open(intake)
        let mac = try #require(folders.first { $0.workload == .macOS })
        let slot = NativeRunnerSlot(service: service, workload: .macOS, number: 0, coordinator: nil, folders: [1: mac])
        let waiting = Task { try await slot.receive(on: host) { _ in } }
        defer { waiting.cancel() }
        try await waitUntil { jobs.capacity(for: 1) == 1 }

        await host.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        let denied = report(limits)
        #expect(denied == withoutMacOS)
        #expect(denied.labels[.macOS] == nil)
        #expect(denied.labels[.simulator]?[1] == [RunnerWorkload.simulator.rawValue])
        #expect(denied.labels[.checks]?[1] == [RunnerWorkload.checks.rawValue])
        _ = try await host.github.nativePlan(denied, from: id)
        #expect(jobs.commonLabels(for: 1, on: [id, other]) == ["xcode-27", RunnerWorkload.macOS.rawValue])
        #expect(jobs.capacity(for: 1) == 0)
        await #expect(throws: CancellationError.self) { _ = try await slot.claim(1, on: host) }

        await host.refreshXcodeStorageAccess(in: storage) { _, _, _ in .exited(0) }
        #expect(try host.pool.configuration() == limits)
        #expect(report(limits) == initial)
        _ = try await host.github.nativePlan(report(limits), from: id)
        #expect(jobs.capacity(for: 1) == 1)
    }

    @Test func nativeRunnerFailureExcludesOnlyItsFolderForOneMinute() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let status = try await host.pool.status()
        let a = try nativeFolder(at: root, repository: 1)
        let b = try nativeFolder(at: root, repository: 2)
        let start = ContinuousClock.now
        let failures = [
            a.directory.url: NativeRunnerFolder.Failure(message: "Runner failed", failedAt: start),
            b.directory.url: NativeRunnerFolder.Failure(message: "Finish report failed", failedAt: nil)
        ]
        let before = start.advanced(by: .seconds(59))
        #expect(NativeRunnerSlot.choices([a], status: status, failures: failures, now: before).isEmpty)
        #expect(NativeRunnerSlot.choices([a, b], status: status, failures: failures, now: before) == [[2: b]])
        #expect(NativeRunnerSlot.choices([a, b], status: status, failures: failures, now: start.advanced(by: .seconds(60))) == [[1: a, 2: b]])
    }

    @Test(arguments: RunnerWorkload.allCases, [false, true])
    func nativePauseIsCheckedBeforeHandingTheJobToTheRunner(workload: RunnerWorkload, afterPreparing: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 1))
        let folder = try nativeFolder(at: root, repository: 1, kind: workload)
        let slot = NativeRunnerSlot(service: UUID(), workload: workload, number: 0, coordinator: nil, folders: [1: folder])
        defer { slot.release(on: host) }
        let dispatch = try #require(host.github.native[workload])
        let (base, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        let intake = GitHubJobDispatch.Intake(set: base.set, trace: base.trace, authorize: {
            if afterPreparing { host.setWorkloadPaused(true, workload: workload) }
            return nil
        })
        try dispatch.updateLabels([1: folder.labels], for: host.management.hostID)
        dispatch.open(intake)
        let other: RunnerWorkload = workload == .checks ? .simulator : .checks
        host.setWorkloadPaused(true, workload: other)
        let requestsBeforePreparing = await transport.requests.count
        await #expect(throws: CancellationError.self) {
            _ = try await slot.receive(on: host) { prepared in
                #expect(prepared == folder)
                if !afterPreparing { host.setWorkloadPaused(true, workload: workload) }
            }
        }
        #expect(await transport.requests.count == requestsBeforePreparing + (afterPreparing ? 2 : 0))
        slot.release(on: host)
        #expect(!host.github.reservations.contains(folder.directory.url))
        #expect(try await workload.pool(in: host.pool).status()?.activeJobCount == 0)
        await #expect(throws: CancellationError.self) { _ = try await slot.claim(1, on: host) }
        host.setWorkloadPaused(false, workload: workload)
        #expect(host.installation.isPaused(for: other))
        #expect(try await slot.claim(1, on: host) == folder.target)
    }

    @Test func nativeCoordinatorClaimsItsFolderAndStopsOnlyAnUnusedRunner() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let folder = try nativeFolder(at: root, repository: 1)
        let slot = NativeRunnerSlot(service: UUID(), workload: .simulator, number: 0, coordinator: nil, folders: [1: folder])
        let dispatch = try #require(host.github.native[.simulator])
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        try dispatch.updateLabels([1: folder.labels], for: host.management.hostID)
        dispatch.open(intake)
        let job = try await slot.receive(on: host) { #expect($0 == folder) }
        #expect(job.jit == "one-job" && job.runnerID == 9)
        let body = try #require(await transport.requests.last?.httpBody)
        let request = try JSONDecoder().decode([String: String].self, from: body)
        #expect(request["name"] == folder.registration.name)
        #expect(request["workFolder"] == folder.directory.url.appending(path: "Work").path)
        #expect(try await host.pool.status()?.freeSlots == 0)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (running, stop) = AsyncStream<Void>.makeStream()
        defer { stop.finish() }
        let run = Task {
            try await slot.run(withdrawn: { dispatch.plan([], for: host.management.hostID).withdrawn.contains(job.id) },
                               worker: { false }, observed: { Issue.record("No worker has started") }) { descriptor in
                #expect(fcntl(descriptor, F_GETFD) == (FD_CLOEXEC | FD_CLOFORK))
                signal.yield()
                for await _ in running {}
                try Task.checkCancellation()
            }
        }
        defer { run.cancel() }
        for await _ in started { break }
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        await #expect(throws: CancellationError.self) { try await run.value }
        slot.release(on: host)
        try await slot.finish(job, error: nil, on: host) { _ in throw HostLinkError.unexpectedReply }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        #expect(!host.github.reservations.contains(folder.directory.url))
        try await host.pool.withSlot {}
    }

    @Test(arguments: [false, true])
    func nativeOfferSurvivesOlderReportsUntilItsRegistrationDisappears(lost: Bool) async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 7, count: 32))
        let slot = NativeRunnerSlot(service: UUID(), workload: .simulator, number: 0, coordinator: pairing, folders: [:])
        let clock = ManualClock()
        let (messages, replies) = AsyncStream<HostLinkReply>.makeStream()
        let (reads, reading) = AsyncStream<Void>.makeStream()
        let link = HostLink.Exchange(send: { request in
            guard case .nativeReady = request else { throw HostLinkError.unexpectedReply }
        }, receive: {
            reading.yield()
            for await message in messages { return message }
            try Task.checkCancellation()
            throw HostLinkError.unexpectedReply
        })
        let waiting = HostLink.$clock.withValue(clock) {
            Task { try await slot.receive(over: link) { _ in throw HostLinkError.rejected } }
        }
        defer { waiting.cancel(); replies.finish() }
        for await _ in reads { break }
        let missing = NativePlan(registeredSlots: [.simulator: [], .macOS: [0]])
        slot.reconcile(missing, requestedAt: clock.now)
        clock.advance(by: HostLink.requestTimeout)
        slot.reconcile(NativePlan(registeredSlots: nil), requestedAt: clock.now)
        slot.reconcile(NativePlan(registeredSlots: [.simulator: [0]]), requestedAt: clock.now)
        if lost {
            slot.reconcile(missing, requestedAt: clock.now)
            await #expect(throws: CancellationError.self) { try await waiting.value }
        } else {
            replies.yield(.prepareNative(1))
            await #expect(throws: HostLinkError.rejected) { try await waiting.value }
        }
        #expect(slot.selected == nil)
    }

    @Test(arguments: [false, true])
    func nativeHandoffTimeoutReleasesTheClaim(waitingForCompletion: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = managedMac(at: root)
        defer { await closeAuditLogs(runner) }
        try await runner.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let folder = try nativeFolder(at: root, repository: 1)
        let coordinator = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 7, count: 32))
        let slot = NativeRunnerSlot(service: UUID(), workload: .simulator, number: 0, coordinator: coordinator, folders: [1: folder])
        let key = try coordinator.coordinatorKey
        let idle = try #require(try await runner.pool.status())
        let clock = ManualClock()
        let timeout = PairedMacs.changeTimeout
        let waiting = Mutex(false)
        let (stalled, finish) = AsyncStream<Void>.makeStream()
        defer { finish.finish() }
        let (server, endpoint) = try await listener(key: key) { request, reply, next in
            guard case .nativeReady = request else { throw HostLinkError.unexpectedReply }
            try await reply(.prepareNative(1))
            guard case .nativePrepared(let target) = try await next() else { throw HostLinkError.unexpectedReply }
            #expect(target == folder.target)
            if waitingForCompletion {
                let job = GitHubRunnerJob(id: UUID(), repositoryID: 1, repository: "owner/Project", runnerID: 9, jit: "one-job", policy: nil)
                try await reply(.runnerJob(job))
                guard case .runnerReceived(job.id) = try await next() else { throw HostLinkError.unexpectedReply }
            }
            waiting.withLock { $0 = true }
            try await clock.waitForTimer(after: timeout)
            clock.advance(by: timeout)
            for await _ in stalled {}
        }
        defer { server.cancel() }
        var failures: [URL: NativeRunnerFolder.Failure] = [:]
        do {
            _ = try await HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
                try await HostLink.$clock.withValue(clock) {
                    try await slot.receive(over: link) { id in
                        let target = try await slot.claim(id, on: runner)
                        #expect(try await runner.pool.status()?.freeSlots == 0)
                        #expect(runner.github.reservations.contains(folder.directory.url))
                        return target
                    }
                }
            }
            Issue.record("An incomplete handoff started a runner")
        } catch {
            #expect(error as? HostLinkError == .timedOut)
            slot.release(on: runner, after: error, failures: &failures)
        }
        #expect(waiting.withLock { $0 })
        #expect(!runner.github.reservations.contains(folder.directory.url))
        #expect(NativeRunnerSlot.choices([folder], status: idle, failures: failures).isEmpty)
        let next = try #require(try await runner.pool.reserveAvailableSlot())
        try await next.withDescriptor { _ in }
    }

    enum NativeRunnerExit: CaseIterable { case unused, ranJob, withdrawn, cancelled }

    @Test(arguments: NativeRunnerExit.allCases)
    func nativeRunnerExitRequiresAnObservedWorker(_ exit: NativeRunnerExit) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let folder = try nativeFolder(at: root, repository: 1)
        let slot = NativeRunnerSlot(service: UUID(), workload: .simulator, number: 0, coordinator: nil, folders: [1: folder])
        let dispatch = try #require(host.github.native[.simulator])
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        try dispatch.updateLabels([1: folder.labels], for: host.management.hostID)
        dispatch.open(intake)
        let job = try await slot.receive(on: host) { _ in }
        let audit = RunnerAudit(job: job, slot: 0, workload: slot.offer.workload.rawValue, coordinator: nil,
                                installation: host.installation, settings: host)
        let (launched, start) = AsyncStream<Void>.makeStream()
        let (running, done) = AsyncStream<Void>.makeStream()
        var observed = false
        let run = Task {
            try await slot.run(audit: audit, withdrawn: { exit == .withdrawn }, worker: { exit == .ranJob }, observed: {
                observed = true
                done.finish()
            }) { _ in
                audit.launched()
                start.finish()
                if exit != .unused { for await _ in running {} }
                audit.exitStatus = 0
            }
        }
        defer { run.cancel() }
        for await _ in launched {}
        if exit == .cancelled { run.cancel() }
        var failures: [URL: NativeRunnerFolder.Failure] = [:]
        do { try await run.value }
        catch {
            #expect(exit == .unused || error is CancellationError && exit != .ranJob)
            _ = slot.recordFailure(error, in: &failures)
        }
        #expect(observed == (exit == .ranJob))
        slot.release(on: host)
        audit.cleanedUp()
        guard case .audit(let page) = await host.answerAudit(.list(.init(dispatchID: job.id.uuidString))) else {
            throw HostLinkError.unexpectedReply
        }
        let records = page.events.filter { $0.category == "runner" }
        let listener = try #require(records.first { $0.event == "runner.listenerExit" })
        #expect(records.first?.event == "runner.cleanup")
        #expect(listener.mac == "coordinator" && listener.details["elapsedMS"] != nil)
        #expect(records.contains { $0.event == "runner.workerObserved" } == observed)
        switch exit {
        case .unused: #expect(listener.reason == "startupFailed")
        case .withdrawn: #expect(listener.reason == "withdrawn")
        case .cancelled: #expect(listener.reason == "cancelled")
        case .ranJob: #expect(listener.outcome == "finished" && listener.details["executionMS"] != nil)
        }
        let failure = failures[folder.directory.url]
        if exit == .unused {
            #expect(failure?.message == "The GitHub runner exited while a job was still awaiting pickup. See the runner log.")
        } else {
            #expect(failure == nil)
        }
        let status = try await host.pool.status()
        let failedAt = failure?.failedAt ?? .now
        #expect(NativeRunnerSlot.choices([folder], status: status, failures: failures, now: failedAt.advanced(by: .seconds(59))).isEmpty == (exit == .unused))
        #expect(NativeRunnerSlot.choices([folder], status: status, failures: failures, now: failedAt.advanced(by: .seconds(60))) == [[1: folder]])
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        try await slot.finish(job, error: failure?.message, on: host) { _ in throw HostLinkError.unexpectedReply }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        await intake.trace.timeline.flush()
        let log = try String(contentsOf: root.appending(path: "github-job-timeline.jsonl"), encoding: .utf8)
        let ended = try #require(log.split(separator: "\n").first { $0.contains(job.id.uuidString) && $0.contains("admissionEnded") })
        #expect(ended.contains(exit == .unused ? #""outcome":"failed""# : #""outcome":"finished""#))
    }

    enum FinishPairing: CaseIterable { case unchanged, removedDuringSend, replacedBeforeFinish, rejected, incompatible }

    @Test(arguments: FinishPairing.allCases)
    func nativeReverseConnectionRetriesFinishAfterTheCoordinatorRestarts(_ pairing: FinishPairing) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        let runner = managedMac(at: root.appending(path: "runner"))
        let mac = try await pair(host.managedMacs, with: runner.management)
        defer {
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
            await closeAuditLogs(host, runner)
        }
        let key = try mac.pairing.coordinatorKey
        let (server, endpoint) = try await listener(key: key) { request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }
        try await runner.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let service = UUID()
        let folder = try nativeFolder(at: root, repository: 1)
        let coordinator = try #require(runner.management.coordinator)
        let slot = NativeRunnerSlot(service: service, workload: .simulator, number: 0, coordinator: coordinator, folders: [1: folder])
        let dispatch = try #require(host.github.native[.simulator])
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9])
        try dispatch.restore(in: root)
        try dispatch.updateLabels([1: folder.labels], for: mac.id)
        dispatch.open(intake)
        async let waiting = HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
            try await slot.receive(over: link) { try await slot.claim($0, on: runner) }
        }
        try await waitForObservation { dispatch.capacity(for: 1) == 1 }
        #expect(host.github.native[.macOS]?.capacity(for: 1) == 0)
        try Data(("A" + UUID().uuidString).utf8).write(to: host.installation.updateHandoffLock)
        let handoff = open(host.installation.updateHandoffLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(handoff >= 0)
        defer { close(handoff) }
        #expect(flock(handoff, LOCK_EX | LOCK_NB) == 0)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        #expect(dispatch.activeAssignmentCount == 0)
        #expect(flock(handoff, LOCK_UN) == 0)
        let job = try await waiting
        #expect(dispatch.activeAssignmentCount == 1)
        let update = try await host.updateStatus()
        #expect(update.pending["githubAssignments"] == 1)
        #expect(update.readiness == .waitingForExecution)
        #expect(try host.pauseForUpdate(UUID()) == .waiting)
        #expect(try host.installation.updatePauseID() == nil)
        #expect(job.repositoryID == 1 && job.runnerID == 9)
        try dispatch.restore(in: root)
        await dispatch.reconnect(mac.id, service: service)
        #expect(dispatch.capacity(for: 1) == 1)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        slot.release(on: runner)
        if pairing == .replacedBeforeFinish {
            await runner.management.stopManagement()
            let other = PairedMacs(store: MemorySecretStore(), name: "Other", role: .coordinator, browses: false)
            defer { await other.shutDown() }
            _ = try await pair(other, with: runner.management)
        }
        var attempts = 0
        let usage = try #require(CompilationCacheUsage(hits: 0, cacheableTasks: 12))
        let clock = ManualClock()
        let interval = PairedMacs.settingsInterval
        try await HostLink.$clock.withValue(clock) {
            async let retry: Void = {
                if pairing != .replacedBeforeFinish {
                    try await clock.waitForTimer(after: interval)
                    #expect(await runner.nativeFinishReports == 1)
                    if pairing == .rejected || pairing == .incompatible {
                        do {
                            _ = try await runner.updateStatus()
                            Issue.record("An explicit completion connection rejection was treated as a transient wait")
                        } catch { #expect(error.localizedDescription.contains("GitHub completion reports")) }
                    } else {
                        #expect(try await runner.updateStatus().pending["nativeFinishReports"] == 1)
                    }
                    clock.advance(by: interval)
                }
            }()
            try await slot.finish(job, error: nil, usage: usage, on: runner) { request in
                attempts += 1
                if pairing == .removedDuringSend && attempts == 1 { await runner.management.stopManagement() }
                if attempts == 1 {
                    switch pairing {
                    case .rejected: throw HostLinkError.rejected
                    case .incompatible: throw HostLinkError.incompatible(.newer)
                    default: throw HostLinkError.timedOut
                    }
                }
                return try await HostLink.send(request, to: endpoint, key: key, identity: "listener")
            }
            try await retry
        }
        #expect(runner.nativeFinishReports == 0)
        #expect(try await runner.updateStatus().pending["nativeFinishReports"] == 0)
        switch pairing {
        case .unchanged, .rejected, .incompatible:
            #expect(attempts == 2)
            let action = ActionJob(id: 37, name: "Test", status: "completed", conclusion: "success", htmlUrl: nil, steps: nil, runnerId: 9)
            #expect(await ActionCacheHistory(root: root).measurements(repository: 1, jobs: [action])[37] == usage)
        case .removedDuringSend: #expect(attempts == 1)
        case .replacedBeforeFinish: #expect(attempts == 0)
        }
        if pairing == .removedDuringSend || pairing == .replacedBeforeFinish {
            dispatch.unpair(mac.id)
            try await waitForObservation { dispatch.capacity(for: 1) == 0 }
        }
        #expect(await transport.requests.last?.url?.path.hasSuffix("/agents/9") == true)
        #expect(dispatch.capacity(for: 1) == 0)
        let restarted = GitHubJobDispatch(workload: .simulator)
        try restarted.restore(in: root)
        #expect(restarted.capacity(for: 1) == 0)
    }

    enum NativeDemand: CaseIterable { case withdrawn, reassigned, started }

    @Test(.timeLimit(.minutes(1)), arguments: NativeDemand.allCases)
    func publicDispatchUsesCurrentNativeDemand(afterWithdrawal: NativeDemand) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let simulator = try #require(host.github.native[.simulator])
        let (builds, _) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        simulator.open(builds)
        let busy = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        try simulator.updateLabels([1: []], for: busy.mac)
        let native = NativeOffer(service: UUID(), workload: .simulator, number: 1, repositories: [1])
        let job = try await simulator.offer(busy, pinned: nil, native: native, prepare: { _ in
            RunnerTarget(name: "iOS", workFolder: "Work")
        }) { _ in }
        try simulator.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: builds)
        try #require(simulator.plan([], for: busy.mac).withdrawn.contains(job.id))
        let started = #"[{"messageType":"JobStarted","runnerId":9,"runnerRequestId":77}]"#
        let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(started.utf8))
        let assigned = afterWithdrawal == .reassigned ? 1 : 0
        try simulator.receive(afterWithdrawal == .started ? events : [],
                              statistics: .init(totalAssignedJobs: assigned, totalAvailableJobs: 0), pollID: UUID(), in: builds)
        if afterWithdrawal == .started {
            #expect(simulator.owns(repository: 1, runner: job.runnerID, mac: busy.mac))
        }

        let vm = host.github.dispatch
        let (checks, _) = try await publicIntake(2, at: root, runners: [10], setID: 2)
        defer {
            await builds.trace.timeline.flush()
            await checks.trace.timeline.flush()
        }
        vm.open(checks)
        let idle = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let (selected, choice) = AsyncStream<UUID>.makeStream()
        let offers = [busy, idle].map { slot in
            Task.immediate { try await vm.offer(slot, pinned: nil) { _ in choice.yield(slot.mac) } }
        }
        defer { for task in offers { task.cancel() } }
        try #require(vm.capacity(for: 2) == 2)
        try vm.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: checks)
        var choices = selected.makeAsyncIterator()
        #expect(await choices.next() == (afterWithdrawal == .withdrawn ? busy : idle).mac)
    }

    @Test func nativeRunnerRefusesAStolenSlotBeforeJITAndAnotherMacTakesTheJob() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let folder = try nativeFolder(at: root, repository: 1)
        let first = NativeRunnerSlot(service: UUID(), workload: .simulator, number: 0, coordinator: nil, folders: [1: folder])
        let jobs = try #require(host.github.native[.simulator])
        let other = try #require(host.github.native[.macOS])
        let macOnly = NativeOffer(service: UUID(), workload: .macOS, number: 0, repositories: [1])
        let wrong = Task {
            try await other.offer(.init(mac: UUID(), number: 0), pinned: nil, native: macOnly, prepare: { _ in
                Issue.record("A macOS slot received a Simulator job")
                throw HostLinkError.unexpectedReply
            }) { _ in }
        }
        defer { wrong.cancel() }
        try await waitUntil { other.capacity(for: 1) == 1 }
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9])
        try jobs.updateLabels([1: folder.labels], for: host.management.hostID)
        jobs.open(intake)
        let waiting = Task { try await first.receive(on: host) { _ in } }
        defer { waiting.cancel() }
        try await waitUntil { jobs.capacity(for: 1) == 1 }
        let direct = try #require(try await host.pool.reserveAvailableSlot())
        try jobs.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        #expect(try await host.pool.status()?.waitingJobCount == 0)
        try #require(await transport.requests.count == 3)
        let second = NativeOffer(service: UUID(), workload: .simulator, number: 0, repositories: [1])
        let secondMac = UUID()
        try jobs.updateLabels([1: folder.labels], for: secondMac)
        let job = try await jobs.offer(.init(mac: secondMac, number: 0), pinned: nil, native: second, prepare: { _ in
            RunnerTarget(name: "second", workFolder: "/work")
        }) { _ in }
        #expect(job.runnerID == 9 && other.capacity(for: 1) == 1)
        #expect(await transport.requests.count == 4)
        try await direct.withDescriptor { _ in }
    }

    @Test func publicVMCanReportCacheUsageBeforeTheCoordinatorResumesListening() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        let runner = managedMac(at: root.appending(component: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        let mac = try await pair(host.managedMacs, with: runner.management)
        defer {
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
        }
        let directory = host.installation.hostRoot
        let previous = GitHubJobDispatch()
        let (intake, _) = try await publicIntake(1, at: directory, runners: [9], assigned: 1, after: [
            .init(path: "/_apis/runtime/runnerscalesets/1", body: #"{"statistics":{"totalAssignedJobs":0}}"#)
        ])
        try previous.restore(in: directory)
        previous.open(intake)
        let job = try await previous.offer(.init(mac: mac.id, number: 1), pinned: nil) { _ in }
        host.github.dispatch.open(intake)
        let usage = try #require(CompilationCacheUsage(hits: 7, cacheableTasks: 8))
        let message = HostLinkRequest.publicVMFinished(slot: 1, id: job.id, error: nil, usage: usage)
        try await host.managedMacs.answerPackageRequest(message, from: mac.pairing, reply: { reply in
            guard case .completed = reply else { throw HostLinkError.unexpectedReply }
        }, next: { throw HostLinkError.unexpectedReply })
        let action = ActionJob(id: 17, name: "Test", status: "completed", conclusion: "success", htmlUrl: nil, steps: nil, runnerId: 9)
        #expect(await ActionCacheHistory(root: directory).measurements(repository: 1, jobs: [action])[17] == usage)
    }

    @Test func publicVMReverseConnectionWithdrawsAndAcknowledgesDelivery() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        let runner = managedMac(at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        let mac = try await pair(host.managedMacs, with: runner.management)
        defer {
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
        }
        let key = try mac.pairing.coordinatorKey
        let (server, endpoint) = try await listener(key: key) { request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }
        let dispatch = host.github.dispatch
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9, 10])
        try dispatch.restore(in: root)
        dispatch.open(intake)
        let request = HostLinkRequest.publicVMReady(slot: 1, repositoryID: nil, supportsSwiftBuild: true)
        try await HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
            try await link.send(request)
            try await waitUntil { await dispatch.capacity(for: 1) == 1 }
        }
        try await waitUntil { dispatch.capacity(for: 1) == 0 }
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
        try await HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
            try await link.send(request)
            guard case .runnerJob(let job) = try await link.receive() else { throw HostLinkError.unexpectedReply }
            #expect(job.runnerID == 9)
        }
        try await waitUntil { await transport.requests.last?.httpMethod == "DELETE" }
        let job = try await HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
            try await link.send(request)
            guard case .runnerJob(let job) = try await link.receive() else { throw HostLinkError.unexpectedReply }
            try await link.send(.runnerReceived(job.id))
            guard case .completed = try await link.receive() else { throw HostLinkError.unexpectedReply }
            return job
        }
        #expect(job.runnerID == 10)
        var untrusted = SigningFrame(challenge: "private-challenge", bytes: Data("product".utf8))
        untrusted.token = "unverified-actor"
        let denied = try await HostLink.send(.signingJob(repository: 1, runner: 10, publicVM: true, request: untrusted),
                                             to: endpoint, key: key, identity: "listener")
        guard case .signingFrame(let refusal) = denied else { throw HostLinkError.unexpectedReply }
        #expect(refusal.error != nil)
        guard case .audit(let audit) = await host.answerAudit(.list(.init(category: "signing"))) else {
            throw HostLinkError.unexpectedReply
        }
        let event = try #require(audit.events.first)
        #expect(event.event == "signing.authorization" && event.outcome == "refused")
        #expect(event.details["dispatchID"] == job.id.uuidString && event.actor == mac.id.uuidString)
        #expect(event.source == "vm" && event.details["actorLogin"] == nil)
        let serialized = String(decoding: try JSONEncoder().encode(audit), as: UTF8.self)
        #expect(!serialized.contains("unverified-actor") && !serialized.contains("private-challenge"))
        await host.audit.flush()
        #expect(dispatch.capacity(for: 1) == 1)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        let error = "The guest Actions listener ended with status 4."
        let usage = try #require(CompilationCacheUsage(hits: 5, cacheableTasks: 9))
        let result = HostLinkRequest.publicVMFinished(slot: 1, id: job.id, error: error, usage: usage)
        guard case .completed = try await HostLink.send(result, to: endpoint, key: key, identity: "listener")
        else { throw HostLinkError.unexpectedReply }
        let action = ActionJob(id: 37, name: "Test", status: "completed", conclusion: "failure", htmlUrl: nil, steps: nil, runnerId: 10)
        #expect(await ActionCacheHistory(root: root).measurements(repository: 1, jobs: [action])[37] == usage)
        #expect(dispatch.plan([], for: mac.id).errors[1] == error)
        #expect(dispatch.plan([], for: UUID()).errors[1] == nil)
        #expect(await transport.requests.last?.url?.path.hasSuffix("agents/10") == true)
    }

    @available(macOS 27, *)
    @Test func publicVMBacksOffBeforeBootWhenCleanupIsUnconfirmed() async throws {
        let controls = PublicRunnerControls(installation: .init(homeDirectory: .temporaryDirectory))
        let slot = PublicVMSlot(1, controls: controls)
        let clock = ManualClock()
        let retry = Task {
            try await HostLink.$clock.withValue(clock) {
                try await slot.backOff(discardedJob: false)
            }
        }
        defer { retry.cancel() }
        try await clock.waitForTimer(after: .seconds(15))
        retry.cancel()
        await #expect(throws: CancellationError.self) { try await retry.value }
    }

    @available(macOS 27, *)
    @Test(arguments: [HostLinkError.timedOut, .rejected, .incompatible(.newer)])
    func disabledPublicVMSlotRetriesItsFinishAndFreesDemandForAnotherMac(_ connectionFailure: HostLinkError) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        let runner = managedMac(at: root.appending(path: "Runner"))
        let mac = try await pair(host.managedMacs, with: runner.management)
        defer {
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
            await closeAuditLogs(host, runner)
        }
        let key = try mac.pairing.coordinatorKey
        let (server, endpoint) = try await listener(key: key) { request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }
        let dispatch = host.github.dispatch
        try dispatch.restore(in: root)
        let set = "/_apis/runtime/runnerscalesets/1"
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1, after: [
            .init(path: set, body: #"{"statistics":{"totalAssignedJobs":1}}"#),
            .init(path: set + "/generatejitconfig", body: #"{"encodedJITConfig":"next","runner":{"id":10}}"#)
        ])
        dispatch.open(intake)
        let controls = PublicRunnerControls(installation: runner.installation)
        controls.hostedCount = 2
        runner.vmControls = controls
        let slot = PublicVMSlot(2, controls: controls)
        defer { await slot.stopFinishRetry() }
        let first = GitHubJobDispatch.Slot(mac: mac.id, number: slot.number)
        let job = try await dispatch.offer(first, pinned: nil) { _ in }
        #expect(try host.pauseForUpdate(UUID()) == .waiting)
        #expect(try host.installation.updatePauseID() == nil)
        let failure = "The guest Actions listener ended with status 4."
        var attempts = 0
        let usage = try #require(CompilationCacheUsage(hits: 1, cacheableTasks: 3))
        let clock = ManualClock()
        await HostLink.$clock.withValue(clock) {
            await #expect(throws: connectionFailure) {
                try await slot.reportFinish(id: job.id, error: failure, usage: usage) { request in
                    attempts += 1
                    if attempts == 1 { throw connectionFailure }
                    return try await HostLink.send(request, to: endpoint, key: key, identity: "listener")
                }
            }
        }
        if connectionFailure.isConnectionFailure {
            #expect(try await runner.updateStatus().pending["vmFinishReports"] == 1)
        } else {
            do {
                _ = try await runner.updateStatus()
                Issue.record("An explicit completion connection rejection was treated as a transient wait")
            } catch { #expect(error.localizedDescription.contains("GitHub completion reports")) }
        }
        controls.coordinatorChanged = true
        do {
            _ = try await runner.updateStatus()
            Issue.record("An old coordinator completion report was treated as a transient retry after pairing removal")
        } catch { #expect(error.localizedDescription.contains("previous coordinator")) }
        async let reuse: Void = HostLink.$clock.withValue(clock) {
            try await slot.runIfAvailable { Issue.record("A new VM would retire the outstanding cache report") }
        }
        // Both the retry and the attempt to reuse the slot wait for the same interval.
        try await clock.waitForTimer(after: PairedMacs.settingsInterval, count: 2)
        #expect(slot.state == .finishing)
        slot.failure = "The retired image failed preflight."
        #expect(slot.report?.state == .finishing)
        slot.imageDidChange()
        #expect(slot.failure == nil)
        #expect(slot.state == .finishing)
        controls.hostedCount = 1
        #expect(slot.draining)
        #expect(slot.report?.state == .finishing)
        let body = #"[{"messageType":"JobAssigned","runnerRequestId":78}]"#
        let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(body.utf8))
        try dispatch.receive(events, statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        async let waiting = dispatch.offer(second, pinned: nil) { _ in }
        try await waitForObservation { dispatch.capacity(for: 1) == 2 }
        clock.advance(by: PairedMacs.settingsInterval)
        let next = try await waiting
        try await reuse
        #expect(attempts == 2)
        try await waitForObservation { controls.pendingFinishReports == 0 }
        #expect(try await runner.updateStatus().pending["vmFinishReports"] == 0)
        let action = ActionJob(id: 1, name: "Build", status: "completed", conclusion: "failure", htmlUrl: nil, steps: nil, runnerId: 9)
        #expect(await ActionCacheHistory(root: root).measurements(repository: 1, jobs: [action])[1] == usage)
        #expect(next.repositoryID == 1 && next.runnerID == 10)
        #expect(dispatch.plan([], for: mac.id).errors[1] == failure)
        #expect(dispatch.capacity(for: 1) == 1)
        #expect(await transport.requests.contains { $0.httpMethod == "DELETE" && $0.url?.path.hasSuffix("agents/9") == true })
    }

    @available(macOS 27, *)
    @Test func publicVMClaimsOnlySelectedRepositoriesAndDrainsWhenTheCoordinatorChanges() async throws {
        let installation = HostInstallation(homeDirectory: .temporaryDirectory.appending(path: UUID().uuidString))
        let controls = PublicRunnerControls(installation: installation)
        let first = GitHubRepository(id: 1, fullName: "owner/A", isPrivate: false, visibility: "public")
        let second = GitHubRepository(id: 2, fullName: "owner/B", isPrivate: true, visibility: "private")
        let activities = RunActivityCounter()
        let slot = PublicVMSlot(1, controls: controls, beginActivity: activities.begin)
        controls.updateRepositories([first, second, .init(id: 3, fullName: "o/Unknown"),
                                     .init(id: 4, fullName: "o/Internal", isPrivate: true, visibility: "internal")])
        #expect(controls.repositoryIDs == [1, 2])
        try await slot.withFreshGuest {
            try await slot.claim(first.id, name: first.fullName)
            await #expect(throws: PublicRunnerControls.Paused.self) { try await slot.claim(second.id, name: second.fullName) }
            slot.release() // GitHub withdrew the first offer before dispatch.
            try await slot.claim(second.id, name: second.fullName)
            #expect(activities.started == 0)
            try slot.consume(second.id)
            controls.updateRepositories([first])
            #expect(slot.report?.repository == second.fullName)
            slot.release()
            #expect(activities.active == 1)
            await #expect(throws: PublicRunnerControls.Paused.self) { try await slot.claim(first.id, name: first.fullName) }
        }
        #expect(activities.active == 0)
        try await slot.withFreshGuest {
            await #expect(throws: PublicRunnerControls.Paused.self) { try await slot.claim(second.id, name: second.fullName) }
            try await slot.claim(first.id, name: first.fullName)
            try slot.consume(first.id)
            #expect(slot.report?.repository == first.fullName)
        }
        #expect(activities.started == 2 && activities.active == 0)
        let fixed = PublicRunnerControls(installation: installation, pinnedRepositoryID: second.id)
        fixed.updateRepositories([first])
        #expect(fixed.repositoryIDs.isEmpty)
        fixed.updateRepositories([first, second])
        #expect(fixed.repositories == [second])
        fixed.coordinatorChanged = true
        #expect(fixed.shouldDrain)
        #expect(throws: PublicRunnerControls.Paused.self) { try fixed.checkAdmission() }
        fixed.hostedCount = 1
        fixed.updateRepositories([first])
        #expect(fixed.repositoryIDs.isEmpty)
        fixed.updateRepositories([first, second])
        #expect(fixed.repositoryIDs == [second.id])

        let original = URL(filePath: "/Volumes/VM/Runner", directoryHint: .isDirectory)
        let pairing = UUID()
        let previous = VMDeployment(initial: original, repositoryID: nil, coordinator: nil, pairing: UUID())
        #expect(VMDeployment.identity(for: nil, localID: nil, previous: previous) == previous.pairing)
        #expect(VMDeployment.identity(for: pairing, localID: nil, previous: previous) == pairing)
    }

    @available(macOS 27, *)
    @Test func concurrentPublicVMsDrainOnlyTheRetiringSlot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let file = installation.hostRoot.appending(path: "settings.json")
        #expect(throws: CocoaError.self) { try VMStorage(record: file) }
        let settings = try VMStorage(initial: root, record: file)
        try settings.pin()
        #expect(try VMStorage(record: file).directory == settings.directory)
        let coordinator = HostPairing(id: UUID(), name: "Coordinator", key: nil)
        await #expect(throws: HostLinkError.rejected) {
            try await VMImage.serve(storage: settings, repositoryID: nil, coordinator: coordinator, pairing: coordinator.id, settings: nil)
        }
        let controls = PublicRunnerControls(installation: installation, storage: settings, pinnedRepositoryID: 7)
        let first = PublicVMSlot(1, controls: controls)
        let activities = RunActivityCounter()
        let second = PublicVMSlot(2, controls: controls, beginActivity: activities.begin)
        #expect(controls.vmCount == 1)
        #expect(PublicVMSlot.directoryName(1) != PublicVMSlot.directoryName(2))
        #expect(second.report == nil)
        await controls.apply(.init(id: UUID(), operation: .setVMCount(2)))
        let repository = GitHubRepository(id: 7, fullName: "owner/Project", isPrivate: false, visibility: "public")
        controls.update(.init(repositories: [repository], listening: [7], readySlots: [2], errors: [:], completed: [], withdrawn: []))
        second.state = .waitingForJob
        #expect([first, second].filter { $0.isReady(for: 7) }.map(\.number) == [2])
        #expect(try VMStorage(initial: root, record: file).vmCount == 2)
        try controls.checkAdmission(slot: 1)
        try controls.checkAdmission(slot: 2)
        first.state = .running
        await #expect(throws: CancellationError.self) {
            try await second.withFreshGuest {
                try await second.claim(7, name: "owner/Project")
                await controls.apply(.init(id: UUID(), operation: .setVMCount(1)))
                #expect(first.report?.state == .running)
                #expect(second.report?.state == .finishing)
                try second.consume(7)
                second.release()
                #expect(activities.active == 1)
                throw CancellationError()
            }
        }
        #expect(activities.active == 0)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission(slot: 2) }
        try controls.checkAdmission(slot: 1)
        second.state = .preparingVM
        #expect(second.report == nil)
        await controls.apply(.init(id: UUID(), operation: .setVMCount(3)))
        #expect(controls.receipt?.error != nil && controls.vmCount == 1)
        await controls.apply(.init(id: UUID(), operation: .setVMCount(2)))
        await controls.apply(.init(id: UUID(), operation: .setPaused(true)))
        #expect(first.report?.state == .finishing && second.report?.state == .paused)
        await controls.apply(.init(id: UUID(), operation: .setPaused(false)))
        #expect(!first.draining && !second.draining)
        try settings.request(root.deletingLastPathComponent().appending(path: UUID().uuidString).path)
        #expect(first.draining && second.draining)
        await settings.moveIfNeeded(prepare: { throw HostSettingsError("Guest cleanup failed.") }) { _, _ in
            Issue.record("A failed cleanup must not move VM storage.")
        }
        #expect(settings.status(volumes: nil).error?.contains("Guest cleanup failed.") == true)
        #expect(!first.draining && !second.draining)
    }
    #endif
}
