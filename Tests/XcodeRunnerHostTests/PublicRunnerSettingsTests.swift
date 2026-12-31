import AppKit
import ComputeKit
import DistributionKit
import Foundation
import ParameterStoreKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
@testable import XcodeRunnerVM
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    enum NativeWorkerFailure: CaseIterable { case storage, scan, pool }

    @Test(arguments: NativeWorkerFailure.allCases)
    func coordinatorUpdateReportsConfirmedNativeWorkerFailures(failure: NativeWorkerFailure) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Coordinator", at: root.appending(path: "Coordinator"))
        let worker = managedMac(named: "Worker", at: root.appending(path: "Worker"))
        defer { await host.managedMacs.shutDown(); await worker.management.shutDown(); await closeAuditLogs(host, worker) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        try await worker.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        let storage = try worker.installation.initializeStorage()
        worker.storageDidBecomeAvailable(storage)
        worker.hostState = .running
        let mac = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: mac.id, at: try local(worker.management.managementPort))
        let saved = """
        {"running":[{"mac":"\(mac.id)","number":0},{"id":"\(UUID())","repository":1,"runner":11,"service":"\(UUID())"}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        try FileManager.default.createDirectory(at: host.installation.hostRoot, withIntermediateDirectories: true)
        try Data(saved.utf8).write(to: host.installation.hostRoot.appending(path: RunnerWorkload.checks.rawValue + "-runners.json"))
        worker.storageDidBecomeUnavailable(CocoaError(.fileReadNoSuchFile))
        #expect(try await host.updateStatus().pending["githubAssignments"] == 1)
        switch failure {
        case .storage: worker.storagePreparationFailed(CocoaError(.fileReadCorruptFile))
        case .scan:
            worker.storageDidBecomeAvailable(storage)
            worker.hostState = .running
            worker.runnerScanError = "Could not scan native runner folders."
        case .pool:
            worker.storageDidBecomeAvailable(storage)
            worker.hostState = .running
            try FileManager.default.removeItem(at: worker.pool.directory)
            try Data().write(to: worker.pool.directory)
            await worker.refreshPoolStatus()
        }
        do {
            _ = try await host.updateStatus()
            Issue.record("A confirmed native worker failure left its assignments waiting indefinitely")
        } catch {
            #expect(error.localizedDescription.contains("Native GitHub assignments on Worker"))
            let reason = switch failure {
            case .storage: "Could not prepare storage"
            case .scan: "Could not scan native runner folders"
            case .pool: "Could not read the execution pool"
            }
            #expect(error.localizedDescription.contains(reason))
            if failure == .pool { #expect(error.localizedDescription.contains("could not be counted")) }
        }
        if failure == .pool {
            try FileManager.default.removeItem(at: worker.pool.directory)
            try await worker.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        }
        worker.storageDidBecomeAvailable(storage)
        worker.hostState = .running
        worker.runnerScanError = nil
        await worker.refreshPoolStatus()
        #expect(try await host.updateStatus().pending["githubAssignments"] == 1)
    }

    @Test(arguments: [false, true])
    func hostUpdateWaitsForManagedPublicEdits(relayed: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Coordinator", at: root.appending(path: "Coordinator"))
        let worker = managedMac(named: "Worker", at: root.appending(path: "Worker"))
        defer { await host.managedMacs.shutDown(); await worker.management.shutDown(); await closeAuditLogs(host, worker) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage())
        host.hostState = .running
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 0))
        let mac = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: mac.id, at: try local(worker.management.managementPort))
        let state = try #require(host.managedMacs.settings(of: mac.id))
        var sampler = RunnerMetricSampler()
        var details = PublicRunnerStatus.Details(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
            hostSample: sampler.sample(), isPaused: false, vmCount: 1)
        state.show(publicVM: .init(repositoryID: 0, repository: nil, state: .waitingForJob, details: details))
        let target = try #require(state.publicVM?.target)
        let id = UUID()
        #expect(try host.pauseForUpdate(id) == .acquired)
        try Data(("P" + id.uuidString).utf8).write(to: host.installation.updateHandoffLock)
        let handoff = try FileHandle(forUpdating: host.installation.updateHandoffLock)
        defer { try? handoff.close() }
        #expect(flock(handoff.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let clock = ManualClock()
        let edit = Task {
            try await HostLink.$clock.withValue(clock) {
                if relayed {
                    let result = await host.managedMacsRelay.answer(.changePublic(.setPaused(true), target: target, mac: mac.id), from: nil, on: host)
                    guard case .macs = result.reply else { throw HostLinkError.unexpectedReply }
                } else { try await host.managedMacs.changePublic(.setPaused(true), target: target, of: mac.id) }
            }
        }
        defer { edit.cancel(); _ = await edit.result }
        try await clock.waitForTimer(after: PairedMacs.settingsInterval * 6)
        let waiting = try await host.updateStatus(confirming: id)
        #expect(waiting.pending["configuration"] == 1 && !waiting.ready)
        #expect(try !host.isUpdatingHost())
        let change = try #require(state.publicRunnerChange(nativeRepositoryIDs: nil))
        details.isPaused = true
        details.receipt = .init(id: change.id, error: nil)
        try await host.managedMacs.answerPackageRequest(.publicRunnerReport(repositoryID: nil, state: .waitingForJob, details: details, activity: []),
            from: mac.pairing, reply: { _ in }, next: { .packageEnd })
        try await edit.value
        #expect(try await host.updateStatus(confirming: id).ready)
        #expect(try host.isUpdatingHost())
        let denied = await host.managedMacsRelay.answer(.changePublic(.setPaused(false), target: target, mac: mac.id), from: nil, on: host)
        guard case .refused(let reason) = denied.reply else { throw HostLinkError.unexpectedReply }
        #expect(reason.contains("updated"))
        await #expect(throws: HostSettingsError.self) { try await host.managedMacs.changePublic(.setPaused(false), target: target, of: mac.id) }
        await #expect(throws: HostSettingsError.self) { _ = try await host.managedMacs.relay(.setPaused(false), to: mac.id) }
        #expect(state.pendingConfigurationCount == 0)
    }

    @Test(arguments: [false, true])
    func hostUpdateReportsTerminalWorkerConnections(incompatible: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Coordinator", at: root.appending(path: "Coordinator"))
        let worker = managedMac(named: "Worker", at: root.appending(path: "Worker"))
        defer { await host.managedMacs.shutDown(); await worker.management.shutDown(); await closeAuditLogs(host, worker) }
        let mac = try await pair(host.managedMacs, with: worker.management)
        let saved = """
        {"running":[{"mac":"\(mac.id)","number":1},{"id":"\(UUID())","repository":1,"runner":9}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        try FileManager.default.createDirectory(at: host.installation.hostRoot, withIntermediateDirectories: true)
        try Data(saved.utf8).write(to: host.installation.hostRoot.appending(path: "PublicVMRunners.json"))
        let (server, endpoint) = try await listener(key: incompatible ? mac.pairing.symmetricKey : .init(data: Data(repeating: 9, count: 32)),
            identity: mac.id.uuidString, version: incompatible ? HostLink.version - 1 : HostLink.version) { _, _, _ in throw HostLinkError.unexpectedReply }
        defer { server.cancel() }
        await host.managedMacs.checkStatus(of: mac.id, at: endpoint)
        do {
            _ = try await host.updateStatus()
            Issue.record("A terminal worker connection left its assignment waiting indefinitely")
        } catch { #expect(error.localizedDescription.contains(incompatible ? "incompatible" : "pairing was rejected")) }
    }

    @Test(arguments: [false, true])
    func coordinatorUpdateReportsDisabledRestoredRemoteVMSlots(liveAssignment: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root.appending(path: "Coordinator"))
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(coordinator, runner) }
        defer {
            await runner.management.shutDown()
            await coordinator.management.shutDown()
            await coordinator.managedMacs.shutDown()
        }
        let mac = try await pair(coordinator.managedMacs, with: runner.management)
        try await waitForObservation { runner.management.managementPort != nil }
        await coordinator.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        coordinator.hostState = .running
        try await coordinator.pool.configure(maximumConcurrentJobs: 1)
        let saved = """
        {"running":[{"mac":"\(mac.id)","number":2},{"id":"\(UUID())","repository":1,"runner":9}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        if !liveAssignment { try Data(saved.utf8).write(to: root.appending(path: "PublicVMRunners.json")) }
        try coordinator.github.dispatch.restore(in: root)
        let assignedSlot = GitHubJobDispatch.Slot(mac: mac.id, number: 2)
        let liveJob: GitHubRunnerJob?
        if liveAssignment {
            let (intake, _) = try await publicIntake(1, at: root.appending(path: "Intake"), runners: [9], assigned: 1,
                after: [.init(path: "/_apis/runtime/runnerscalesets/1", body: #"{"statistics":{"totalAssignedJobs":0}}"#)])
            coordinator.github.dispatch.open(intake)
            liveJob = try await coordinator.github.dispatch.offer(assignedSlot, pinned: nil) { _ in }
            #expect(coordinator.github.dispatch.restoredMacs.isEmpty)
        } else { liveJob = nil }
        defer {
            if let liveJob { try? await coordinator.github.dispatch.finish(assignedSlot, id: liveJob.id, error: nil) }
        }
        var sampler = RunnerMetricSampler()
        runner.publicVM = .init(repositoryID: 0, repository: nil, state: .waitingForJob,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: sampler.sample(), vmCount: 1, slots: [], hosted: true))
        do {
            _ = try await coordinator.updateStatus()
            Issue.record("A disabled restored remote VM slot waited indefinitely")
        } catch {
            #expect(error.localizedDescription.contains("Runner, slots 2"))
        }
        runner.publicVM?.details?.slots = [.init(number: 2, state: .finishing, guest: nil, error: nil)]
        #expect(try await coordinator.updateStatus().pending["githubAssignments"] == 1)
        runner.publicVM?.details?.vmCount = 2
        runner.publicVM?.details?.slots = [.init(number: 2, state: .waitingForJob, guest: nil, error: nil)]
        #expect(try await coordinator.updateStatus().pending["githubAssignments"] == 1)
        runner.publicVM?.details?.slots = []
        for condition in [(paused: true, emptyRepositories: false), (paused: false, emptyRepositories: true)] {
            runner.publicVM?.details?.isPaused = condition.paused
            runner.publicVM?.details?.repositories = condition.emptyRepositories ? [] : nil
            do {
                _ = try await coordinator.updateStatus()
                Issue.record("A restored remote VM slot with no eligible work waited indefinitely")
            } catch { #expect(error.localizedDescription.contains("Runner, slots 2")) }
        }
        runner.publicVM?.details?.isPaused = false
        runner.publicVM?.details?.repositories = nil
        try await runner.pool.configureHosted(.init(maximumConcurrentJobs: 0, vmCount: 2, shareSimulatorSlots: true))
        do {
            _ = try await coordinator.updateStatus()
            Issue.record("A remote VM ignored its disabled shared Simulator capacity")
        } catch { #expect(error.localizedDescription.contains("shared Simulator capacity")) }
        try await runner.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 2, shareSimulatorSlots: true))
        runner.publicVM?.details?.slots = [.init(number: 1, state: .waitingForJob,
            guest: .init(macOS: nil, xcode: nil, preflight: try #require(.init(hits: 1, cacheableTasks: 1))), error: nil)]
        do {
            _ = try await coordinator.updateStatus()
            Issue.record("An idle remote guest hid the shared capacity needed for reconciliation")
        } catch { #expect(error.localizedDescription.contains("shared Simulator capacity")) }
        var pinned = try #require(runner.publicVM?.details)
        pinned.isPaused = nil
        pinned.repositories = nil
        pinned.slots = []
        for state in [RunnerServiceState.waitingForRepositories, .paused] {
            runner.publicVM = .init(repositoryID: 17, repository: "owner/Public", state: state, details: pinned)
            do {
                _ = try await coordinator.updateStatus()
                Issue.record("A pinned VM's unavailable state was treated as eligible")
            } catch { #expect(error.localizedDescription.contains("Runner, slots 2")) }
        }
        var dedicated = try #require(runner.publicVM?.details)
        runner.publicVM = nil
        runner.vmError = "Template volume unavailable"
        do {
            _ = try await coordinator.updateStatus()
            Issue.record("A confirmed image failure hid the worker's pending assignments")
        } catch { #expect(error.localizedDescription.contains(HostSettingsModel.publicVMUnavailableReason ?? "Template volume unavailable")) }
        runner.vmSetup = .init(phase: .running("Attaching image"))
        if let reason = HostSettingsModel.publicVMUnavailableReason {
            do {
                _ = try await coordinator.updateStatus()
                Issue.record("An unsupported remote VM runtime was treated as preparation")
            } catch { #expect(error.localizedDescription.contains(reason)) }
        } else {
            #expect(try await coordinator.updateStatus().pending["githubAssignments"] == 1)
        }
        runner.vmSetup = .init()
        runner.vmError = nil
        do {
            _ = try await coordinator.updateStatus()
            Issue.record("An unattached image hid the worker's pending assignments")
        } catch { #expect(error.localizedDescription.contains(HostSettingsModel.publicVMUnavailableReason ?? "No VM image is attached")) }
        runner.vmSetup = nil
        dedicated.hosted = nil
        dedicated.isPaused = false
        dedicated.repositories = nil
        dedicated.vmCount = 1
        dedicated.slots = []
        try await coordinator.managedMacs.answerPackageRequest(
            .publicRunnerReport(repositoryID: nil, state: .waitingForJob, details: dedicated, activity: []),
            from: mac.pairing, reply: { _ in }, next: { .packageEnd })
        do {
            _ = try await coordinator.updateStatus()
            Issue.record("A disabled restored dedicated VM slot waited indefinitely")
        } catch { #expect(error.localizedDescription.contains("Runner, slots 2")) }
        let native = """
        {"running":[{"mac":"\(mac.id)","number":0},{"id":"\(UUID())","repository":1,"runner":11,"service":"\(UUID())"}],
         "removals":{},"scaleSets":{"1":"coordinator"}}
        """
        let queue = try #require(coordinator.github.native[.checks])
        let nativeRoot = root.appending(path: "Native")
        try FileManager.default.createDirectory(at: nativeRoot, withIntermediateDirectories: true)
        try Data(native.utf8).write(to: nativeRoot.appending(path: RunnerWorkload.checks.rawValue + "-runners.json"))
        try queue.restore(in: nativeRoot)
        do {
            _ = try await coordinator.updateStatus()
            Issue.record("A dedicated VM service was expected to retire native registrations")
        } catch { #expect(error.localizedDescription.contains("Native GitHub assignments on Runner")) }
    }

    @Test func guestBookmarkCannotOpenAReplacementFolderAtTheSamePath() throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let guest = root.appending(path: ".xhr-transient-vm", directoryHint: .isDirectory)
        try files.createDirectory(at: guest, withIntermediateDirectories: true)
        let pending = guest.appending(path: "Pending.asif")
        try Data([7]).write(to: pending)
        let staged = try VMFiles.InputFileState(pending.path)
        #if arch(arm64)
        if #available(macOS 27, *) {
            let linked = root.appending(path: "LinkedImage")
            try files.createSymbolicLink(at: linked, withDestinationURL: guest)
            let image = try VMImage(root: linked)
            #expect(image.root == guest.resolvingSymlinksInPath())
            #expect(image.cache.deletingLastPathComponent() == image.root)
        }
        #endif
        let data = try JSONEncoder().encode(VMFiles.GuestFolder(guest))
        let folder = try JSONDecoder().decode(VMFiles.GuestFolder.self, from: data)
        let opened = try folder.resolve()
        #expect(opened.resolvingSymlinksInPath().path == guest.resolvingSymlinksInPath().path)
        opened.stopAccessingSecurityScopedResource()

        let old = root.appending(path: "Old")
        try files.moveItem(at: guest, to: old)
        try files.copyItem(at: old, to: guest)
        #expect(throws: HostSettingsError.self) { try folder.check(guest) }
        #expect(throws: HostSettingsError.self) { try staged.remove() }
        #expect(try Data(contentsOf: pending) == Data([7]))
        #expect(try Data(contentsOf: old.appending(path: "Pending.asif")) == Data([7]))
        try files.removeItem(at: old)
        #expect(throws: (any Error).self) { try folder.resolve() }
    }

    #if arch(arm64)
    private func guestChannel() throws -> (VMWire, VMWire) {
        var sockets = [Int32](repeating: -1, count: 2)
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        do { return try (VMWire(sockets[0]), VMWire(sockets[1])) }
        catch {
            for fd in sockets { close(fd) }
            throw error
        }
    }

    @Test(arguments: [false, true])
    func aWakeDuringResumeInvalidatesTheFirstClockReply(supportsWakeClock: Bool) async throws {
        let (wire, guest) = try guestChannel()
        defer { close(wire.fd); close(guest.fd) }
        let center = NotificationCenter()
        let host = VMClockConnection(wire: wire, wakeNotifications: center, supportsWakeClock: supportsWakeClock)
        async let replies: Void = {
            let initial = try await guest.receive(Int.self, timeout: .seconds(5))
            await MainActor.run { center.post(NSWorkspace.DidWakeMessage()) }
            try await guest.send(initial)
            if supportsWakeClock {
                _ = try await guest.receive(Int.self, timeout: .seconds(5))
                try await guest.send(-1)
            }
        }()
        await #expect(throws: HostSettingsError.self) { try await host.resume() }
        await host.stop()
        try await replies
        #expect(guest.isWaiting)
    }

    @Test(arguments: [false, true])
    func onlyOneShotGuestsMayCloseTheClockAfterResume(supportsWakeClock: Bool) async throws {
        let (wire, guest) = try guestChannel()
        defer { close(wire.fd); close(guest.fd) }
        let host = VMClockConnection(wire: wire, wakeNotifications: NotificationCenter(), supportsWakeClock: supportsWakeClock)
        async let reply: Void = {
            let time = try await guest.receive(Int.self, timeout: .seconds(5))
            try await guest.send(time)
        }()
        try await host.resume()
        try await reply
        try #require(shutdown(guest.fd, SHUT_RDWR) == 0)
        if supportsWakeClock {
            await #expect(throws: HostSettingsError.self) { try await host.confirmClock() }
        } else {
            try await host.confirmClock()
        }
        await host.stop()
    }

    enum RouteInstallation: CaseIterable, Sendable { case beforeDispatch, signing, retirement }

    @Test(arguments: RouteInstallation.allCases)
    func hostWakeDuringRouteInstallation(stage: RouteInstallation) async throws {
        let (wire, guest) = try guestChannel()
        defer { close(wire.fd); close(guest.fd) }
        let center = NotificationCenter()
        let host = VMClockConnection(wire: wire, wakeNotifications: center, supportsWakeClock: true)
        let (sender, receiver) = try guestChannel()
        defer { close(sender.fd); close(receiver.fd) }
        let writeTimer = ManualClock()
        func sendJob() async throws {
            try await sender.sendJob(.writeMarkers, limit: VMWire.messageLimit, synchronizing: host, timer: writeTimer)
        }
        async let replies: Void = {
            let initial = try await guest.receive(Int.self, timeout: .seconds(5))
            try await guest.send(initial)
            guard case .install(let routes) = try await guest.receive(VMClockCommand.self, timeout: .seconds(5)) else {
                throw HostLinkError.unexpectedReply
            }
            #expect(routes == [.notaryTickets])
            await MainActor.run { center.post(NSWorkspace.DidWakeMessage()) }
            if stage == .retirement {
                await host.stop()
                return
            }
            try await guest.send(true)
            guard case .synchronize(let time) = try await guest.receive(VMClockCommand.self, timeout: .seconds(5)) else {
                throw HostLinkError.unexpectedReply
            }
            if stage == .beforeDispatch {
                #expect(receiver.isWaiting)
                writeTimer.advance(by: .seconds(6))
            }
            await MainActor.run { center.post(NSWorkspace.DidWakeMessage()) }
            try await guest.send(time)
            let next = try await guest.receive(Int.self, timeout: .seconds(5))
            if stage == .beforeDispatch {
                #expect(receiver.isWaiting)
                writeTimer.advance(by: .seconds(6))
            }
            try await guest.send(next)
        }()
        do {
            try await host.resume()
            switch stage {
            case .beforeDispatch:
                try await host.install([.notaryTickets])
                try await sendJob()
                guard case .writeMarkers = try await receiver.receive(VMTask.self, timeout: .seconds(5)) else {
                    throw HostLinkError.unexpectedReply
                }
            case .signing:
                try await sendJob()
                try await host.install([.notaryTickets])
            case .retirement:
                try await sendJob()
                await #expect(throws: CancellationError.self) { try await host.install([.notaryTickets]) }
            }
            try await replies
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    @Test(arguments: [false, true])
    func aWakeDuringJobTransferRequiresAFreshClock(supportsWakeClock: Bool) async throws {
        let (wire, guest) = try guestChannel()
        defer { close(wire.fd); close(guest.fd) }
        let elapsed = ManualClock()
        let host = VMClockConnection(wire: wire, wakeNotifications: NotificationCenter(),
                                     supportsWakeClock: supportsWakeClock, elapsedNow: { elapsed.now })
        let (sender, receiver) = try guestChannel()
        defer { close(sender.fd); close(receiver.fd) }
        var size: Int32 = 4096
        try #require(setsockopt(sender.fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size)) == 0)
        async let replies: Void = {
            let initial = try await guest.receive(Int.self, timeout: .seconds(5))
            try await guest.send(initial)
            if supportsWakeClock {
                _ = try await guest.receive(Int.self, timeout: .seconds(5))
                try await guest.send(-1)
            }
        }()
        try await host.resume()

        // The first bytes fill the socket. Resume reading only after the wake.
        let (started, signal) = AsyncStream<Void>.makeStream()
        let handle = FileHandle(fileDescriptor: receiver.fd, closeOnDealloc: false)
        defer { handle.readabilityHandler = nil }
        handle.readabilityHandler = { reader in
            reader.readabilityHandler = nil
            signal.finish()
        }
        let transfer = Task {
            defer { signal.finish() }
            let job = VMTask.run(jit: String(repeating: "x", count: 256 * 1024))
            try await sender.sendJob(job, limit: VMWire.jobLimit, synchronizing: host)
        }
        for await _ in started {}
        // The wake notification is still queued when the socket becomes writable.
        elapsed.advance(by: .seconds(30))
        async let received = try? receiver.receive(VMTask.self, timeout: .seconds(5), limit: VMWire.jobLimit)
        await #expect(throws: HostSettingsError.self) { try await transfer.value }
        shutdown(sender.fd, SHUT_WR)
        let job = await received
        let accepted = job != nil
        #expect(!accepted)
        await host.stop()
        try await replies
    }

    @Test func guestClockKeepsElapsedTimeWhenTheSystemClockGoesBack() async throws {
        let notifications = NotificationCenter()
        let elapsed = ManualClock()
        let wall = Mutex(Date(timeIntervalSince1970: 0))
        let writes = AsyncStream<Date>.makeStream()
        let clock = GuestClock(notifications: notifications, sample: {
            (elapsed.now, wall.withLock { $0 })
        }, setTime: { time in
            let date = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000)
            wall.withLock { $0 = date }
            writes.continuation.yield(date)
        })

        try await clock.maintain(100) {
            var times = writes.stream.makeAsyncIterator()
            let initial = await times.next()
            #expect(initial == Date(timeIntervalSince1970: 100))
            elapsed.advance(by: .milliseconds(6500))
            wall.withLock { $0 = Date(timeIntervalSince1970: 106.5) }
            try await clock.synchronize(to: 106)
            #expect(wall.withLock { $0.timeIntervalSince1970 } == 106.5)
            try await clock.synchronize(to: 200)
            let resumed = await times.next()
            #expect(resumed == Date(timeIntervalSince1970: 200))
            elapsed.advance(by: .milliseconds(2500))
            wall.withLock { $0 = Date(timeIntervalSince1970: 10) }
            notifications.post(name: .NSSystemClockDidChange, object: nil)
            let corrected = await times.next()
            #expect(corrected == Date(timeIntervalSince1970: 202.5))
        }
    }

    @Test func guestClockReportsAFailedCorrectionWhileWaitingForTheHost() async {
        let notifications = NotificationCenter()
        let elapsed = ManualClock()
        let waiting = AsyncStream<Void>.makeStream()
        let clock = GuestClock(notifications: notifications, sample: {
            (elapsed.now, Date(timeIntervalSince1970: 0))
        }, setTime: { time in
            if time.tv_sec != 100 { throw POSIXError(.EPERM) }
        })

        let error = await #expect(throws: POSIXError.self) {
            try await clock.maintain(100) {
                elapsed.advance(by: .seconds(2))
                notifications.post(name: .NSSystemClockDidChange, object: nil)
                for await _ in waiting.stream {}
                try Task.checkCancellation()
            }
        }
        #expect(error?.code == .EPERM)
    }
    #endif

    @Test func aVMImageLockIsFreeOnceReleasedWhileAnotherProcessStarts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Until it runs its program, a new process holds a copy of each descriptor that its parent leaves open to it,
        // and a lock lasts as long as any copy. Setup locks the image again right after building its cache.
        let relocking = Task.detached {
            while !Task.isCancelled { try VMFiles.lock(root).close() }
        }
        for _ in 0..<200 {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/true")
            try await withCheckedThrowingContinuation { (exit: CheckedContinuation<Void, any Error>) in
                process.terminationHandler = { _ in exit.resume() }
                do { try process.run() } catch { exit.resume(throwing: error) }
            }
        }
        relocking.cancel()
        try await relocking.value
    }

    @Test func runnerStorageKeepsTheChosenDiskAndRejectsAMissingMount() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = RunnerDisk(mount: root.appending(path: "External Disk"), uuid: UUID().uuidString)
        var requested: RunnerDisk?
        let setup = ThisMacSetup(install: { selected in
            requested = selected
            _ = try await selected?.prepare()
        }, hasHost: { false })
        setup.selectedDisk = disk
        setup.start()
        try await waitUntil { if case .failed = setup.phase { return true }; return false }
        #expect(requested == disk)
        #expect(!FileManager.default.fileExists(atPath: disk.directory.path))

        for destination in [nil, disk.directory] {
            let host = HostInstallation(homeDirectory: root.appending(path: UUID().uuidString))
            let storage = try host.initializeStorage(at: destination)
            let expected = (destination ?? host.defaultStorageDirectory).resolvingSymlinksInPath()
            let image = try VMStorage.createImageDirectory(at: nil, storage: storage.directory)
            #expect(expected.pathComponents.contains { $0.hasSuffix(".noindex") })
            #expect(image.pathExtension == "noindex")
            #expect(image.deletingLastPathComponent().path == expected.path)
            #expect(storage.compilationCacheDirectory.deletingLastPathComponent().resolvingSymlinksInPath().path == expected.path)
        }
        #expect(throws: HostSettingsError.self) { try VMStorage.createImageDirectory(at: nil, storage: nil) }
        let explicit = root.appending(path: "Separate VM")
        let created = try VMStorage.createImageDirectory(at: explicit.path, storage: nil)
        #expect(created.path == explicit.resolvingSymlinksInPath().path)
    }

    @Test func publicStorageSwitchesOnlyAfterVerifyingTheCopiedTemplate() async throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = root.appending(path: "Original", directoryHint: .isDirectory)
        let destination = root.appending(path: "New storage", directoryHint: .isDirectory)
        let record = root.appending(path: "settings.json")
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        let template = ["HardwareModel", "MachineID", "AuxiliaryStorage", "System.asif", "Cache.asif"]
        for name in template + [".xhr-transient-vm", "Session-7.json", "VM.lock"] {
            try Data(name.utf8).write(to: source.appending(path: name))
        }
        let storage = try VMStorage(initial: source, record: record)
        #expect(!files.fileExists(atPath: record.path))
        #expect(throws: (any Error).self) { try storage.request(root.path) }
        let alias = root.appending(path: "Template alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: source)
        #expect(throws: HostSettingsError.self) { try storage.request(alias.appending(path: "New").path) }
        let aliased = try VMStorage(initial: alias, record: root.appending(path: "alias.json"))
        #expect(throws: HostSettingsError.self) { try aliased.request(source.appending(path: "New").path) }
        try files.removeItem(at: alias)
        try files.createSymbolicLink(at: alias, withDestinationURL: root)
        #expect(aliased.directory == source.resolvingSymlinksInPath())
        try storage.setVMCount(2)
        try storage.request(destination.path)
        let resumed = try VMStorage(initial: source, record: record)
        #expect(resumed.directory.path == source.path)
        let interrupted = root.appending(path: "interrupted.json")
        await resumed.moveIfNeeded { (copy: URL, _: FileHandle) async throws in
            try files.copyItem(at: record, to: interrupted)
            #expect(resumed.directory.path == source.path)
            #expect(try files.contentsOfDirectory(atPath: copy.path).sorted() == (template + ["VM.lock"]).sorted())
            for name in template {
                #expect(try Data(contentsOf: copy.appending(path: name)) == Data(name.utf8))
            }
        }
        #expect(resumed.status(volumes: nil).error == nil)
        #expect(resumed.directory.path == destination.path)
        #expect(try Data(contentsOf: source.appending(path: "System.asif")) == Data("System.asif".utf8))
        let locked = root.appending(path: "locked.json")
        try files.copyItem(at: interrupted, to: locked)
        let maintenance = try VMFiles.lock(destination)
        let blocked = try VMStorage(initial: source, record: locked)
        await blocked.moveIfNeeded { _, _ in Issue.record("A locked template was replaced.") }
        #expect(blocked.directory.path == source.path)
        #expect(try Data(contentsOf: destination.appending(path: "System.asif")) == Data("System.asif".utf8))
        #expect(throws: HostSettingsError.self) { _ = try VMFiles.lock(destination) }
        try maintenance.close()
        let disposable = destination.appending(path: ".xhr-transient-vm")
        try files.createDirectory(at: disposable, withIntermediateDirectories: false)
        let recovery = try VMStorage(initial: source, record: interrupted)
        let failedRecord = root.appending(path: "failed-cleanup.json")
        try files.copyItem(at: interrupted, to: failedRecord)
        let failedCleanup = try VMStorage(initial: source, record: failedRecord)
        let cleanup = VMGuestCleanup()
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: destination.path)
        await failedCleanup.moveIfNeeded(discardInterruptedGuest: { root, slot in
            try cleanup.discardGuest(inOwnedImage: root, slot: slot)
        }) { _, _ in Issue.record("Verification must not start before interrupted guest cleanup.") }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
        #expect(failedCleanup.pending == nil)
        #expect(cleanup.failures.count == 1)
        cleanup.recoverFailures()
        #expect(cleanup.failures.isEmpty)
        try files.createDirectory(at: disposable, withIntermediateDirectories: false)
        try Data("partial".utf8).write(to: destination.appending(path: "System.asif"), options: .atomic)
        await recovery.moveIfNeeded { (copy: URL, _: FileHandle) async throws in
            #expect(try Data(contentsOf: copy.appending(path: "System.asif")) == Data("System.asif".utf8))
        }
        #expect(recovery.directory.path == destination.path)
        #expect(!files.fileExists(atPath: disposable.path))
        try resumed.request(root.appending(path: "Failed").path)
        await resumed.moveIfNeeded { _, _ in throw HostSettingsError("Verification failed.") }
        let restarted = try VMStorage(initial: source, record: record)
        #expect(restarted.directory.path == destination.path)
        #expect(restarted.pending == nil && restarted.vmCount == 2)
        #expect(!files.fileExists(atPath: root.appending(path: "Failed").path))
        #expect(restarted.status(volumes: nil).error?.contains("Verification failed.") == true)
    }

    @Test func sidebarClearsTheWarningAndItsDescriptionWhenTheMacRecovers() async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = managedMac(at: root)
        defer { await closeAuditLogs(settings) }
        settings.runnerScanError = "Could not read the folder."
        let sidebar = SidebarViewController(model: serviceWindow(settings))
        let window = NSWindow(contentViewController: sidebar)
        defer { window.contentViewController = nil }
        window.setContentSize(NSSize(width: 220, height: 400))
        sidebar.view.layoutSubtreeIfNeeded()
        let outline = try #require((sidebar.view as? NSScrollView)?.documentView as? NSOutlineView)
        let cell = try #require(outline.view(atColumn: 0, row: 2, makeIfNecessary: true) as? NSTableCellView)
        #expect(cell.toolTip == "Could not check GitHub runners.")
        #expect(cell.accessibilityLabel() == "Runners, Could not check GitHub runners.")

        settings.runnerScanError = nil
        try await waitUntil { cell.toolTip == nil }
        #expect(cell.accessibilityLabel() == "Runners")
    }

    @Test func publicVMReportsReachBothSidebarsWithoutOfferingNativeSlots() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 7, fullName: "owner/Project", isPrivate: false, visibility: "public")
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        try GitHubHostConfiguration(repositories: [repository]).save(to: installation.hostRoot.appending(path: "github-host.json"))
        let host = managedMac(named: "Coordinator", at: root)
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        defer {
            await runner.management.shutDown()
            await host.management.shutDown()
            await host.managedMacs.shutDown()
        }
        let mac = try await pair(host.managedMacs, with: runner.management)
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil && runner.management.managementPort != nil }
        let hostEndpoint = try local(host.management.ports[shown.id])
        let nativeEndpoint = try local(runner.management.managementPort)
        let managed = client.macsManaged(by: shown.id)
        let model = ClientWindowModel(pairing: client, pane: .managedMac(mac.id))
        let pane = MacPaneModel(macs: managed, id: mac.id, relay: (client, shown.id), removed: {})
        host.storageDidBecomeAvailable(try installation.initializeStorage())
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 3)
        _ = await host.readRunnerSlots()
        var sampler = RunnerMetricSampler()
        host.publicVM = .init(repositoryID: 0, repository: nil, state: .waitingForJob,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: sampler.sample(), vmCount: 1,
                           slots: [.init(number: 1, state: .waitingForJob, guest: nil, error: nil)], hosted: true))
        host.runnerScanError = "Could not read runner services."
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(model.runnerRows.last?.title == mac.name)
        let hostRow = try #require(model.runnerRows.first { $0.title == shown.name })
        #expect(client.settings(of: shown.id)?.report?.publicVM?.availability == "1 of 1 ready")
        #expect(hostRow.status == RunnerStatus(
            symbol: "exclamationmark.triangle.fill", color: .systemRed, warning: "Could not check GitHub runners."
        ))
        #expect(model.sidebarGroups.flatMap(\.rows).filter { $0.status != nil }.map(\.title) == ["Runners"])
        host.runnerScanError = nil
        let restarted = ManagedMacsRelay().report(for: shown.id, on: host)
        _ = await runner.answer(.saveRunnerLabels(["old"]))
        await host.managedMacs.checkStatus(of: mac.id, at: nativeEndpoint)
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(pane.draft?.runnerLabels == "old")
        let native = try #require(pane.report)
        var slowPoll = host.managedMacsRelay.report(for: shown.id, on: host)
        let priorCapacity = await host.managedMacs.readRunnerSlots()
        slowPoll.runnerMacs = [try #require(slowPoll.runnerMacs.first)] + priorCapacity
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        model.pane = .settings(.runners)
        model.showRunners(slowPoll, on: shown.id)
        let live = try #require(model.inventory(for: shown.id))
        #expect(live.first?.publicVM?.availability == "1 of 1 ready")
        #expect(model.runnerRows.first { $0.title == shown.name }?.status == nil)
        #expect(live.last == priorCapacity.last)
        model.pane = .settings(.managedMac(mac.id))

        // A VM may start after the last native settings read.
        var timeout = host.managedMacsRelay.report(for: shown.id, on: host)
        timeout.macs = [.init(id: mac.id, name: mac.name, status: .unreachable("Settings timed out"),
                              settings: native, readAt: .now)]
        managed.show(timeout)
        let probe = RunnerMacStatus(id: mac.id, name: mac.name, slots: native.runnerSlots, publicVM: host.publicVM)
        let pending = managed.runnerStatus(of: mac.listed).withNativeCapacity(from: [probe], managedBy: managed)
        #expect(pending.publicVM?.readyCount == 1)
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        let refreshed = managed.runnerStatus(of: mac.listed).withNativeCapacity(from: [probe], managedBy: managed)
        #expect(refreshed.publicVM == nil)

        // The VM service uses only the outbound pairing. It never advertises a native runner.
        let (server, endpoint) = try await listener(key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) {
            request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }
        for state in [RunnerServiceState.preparingVM, .waitingForJob, .startingJob, .running] {
            let details = PublicRunnerStatus.Details(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil, hostSample: sampler.sample())
            guard case .publicRunnerPlan = try await HostLink.send(.publicRunnerReport(repositoryID: repository.id, state: state, details: details, activity: []),
                to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) else {
                Issue.record("The coordinator did not accept the VM report.")
                return
            }
            await client.checkStatus(of: shown.id, at: hostEndpoint)
            #expect(model.sidebarGroups.compactMap(\.title) == ["Workspace", "Administration"])
            #expect(managed.runnerStatus(of: mac.listed).publicVM?.state == state)
            #expect(model.inventory(for: shown.id)?.last?.publicVM?.availability == state.rawValue)
            #expect(model.runnerRows.last?.status == nil)
            #expect(model.shownPane == .settings(.managedMac(mac.id)))
            #expect(pane.publicVM?.repository == repository.fullName)
            #expect(pane.publicVM?.state == state)
            #expect(pane.report == nil && !pane.showsSave && !pane.canRemove)
            #expect(pane.removalCandidate == nil)
        }
        #expect(pane.publicVM?.details?.cpuCount == 6)
        sampler = RunnerMetricSampler()
        let first = sampler.sample()
        let latest = sampler.sample()
        let usage = try #require(CompilationCacheUsage(hits: 19, cacheableTasks: 21))
        var details = PublicRunnerStatus.Details(
            cpuCount: 6, memoryBytes: 12 * 1024 * 1024 * 1024, volumeFreeBytes: 50_000_000_000,
            guest: .init(macOS: "27.2.1", xcode: "27.3", iOSRuntimes: ["18.6 (22G86)", "27.3 (24C64)"], preflight: usage), hostSample: latest, isPaused: false
        )
        let poolReport = HostLinkRequest.publicRunnerReport(repositoryID: nil, state: .waitingForJob, details: details, activity: [first, latest])
        let plan = try await HostLink.send(poolReport, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
        guard case .publicRunnerPlan(let selection, change: nil) = plan else {
            Issue.record("The coordinator did not answer the public pool.")
            return
        }
        #expect(selection.repositories.isEmpty)
        let storage = try VMStorage(initial: runner.installation.hostRoot, record: root.appending(path: "vm.json"))
        details.storage = storage.status(volumes: [])
        details.vmCount = 1
        let update = HostLinkRequest.publicRunnerReport(
            repositoryID: repository.id, state: .running, details: details, activity: [first, latest]
        )
        guard case .publicRunnerPlan = try await HostLink.send(update, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) else {
            Issue.record("The coordinator did not accept public runner metrics.")
            return
        }
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(pane.publicVM?.details == details)
        #expect(pane.resourceHistory.samples == [latest])
        #expect(try await managed.readActivity(of: mac.id, after: first.clock) == [latest])
        let activity = Task { await pane.watchActivity() }
        defer { activity.cancel() }
        try await waitUntil { pane.resourceHistory.samples == [first, latest] }
        activity.cancel()
        await activity.value
        // The service polls its coordinator as it would during a real job. Only an acknowledged change updates the toggle.
        let controls = PublicRunnerControls(installation: runner.installation, storage: storage)
        let target = try #require(pane.publicVM?.target)
        let paired = try #require(host.managedMacs.settings(of: mac.id))
        let folder = RunnerDirectory(url: try runner.installation.runnersRoot().appending(path: "Previous"))
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try Data().write(to: folder.registrationFile)
        for known in [false, true] {
            let check = Task { try await paired.requestPublicChange(.checkNativeRunners([repository.id, 42, 43]), target: target) }
            defer { check.cancel() }
            try await waitUntil { paired.awaitingPublicChange }
            guard case .publicRunnerPlan(_, change: let change?) = try await HostLink.send(
                update, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString
            ) else {
                Issue.record("The coordinator did not request the native registration check.")
                return
            }
            if known {
                try folder.configureJobRunner(repositoryID: 42, labels: [])
                try folder.markUnregistering(from: 43)
            }
            await controls.apply(change)
            details.receipt = controls.receipt
            let result = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
            _ = try await HostLink.send(result, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
            if known { #expect(try await check.value.nativeRepositoryIDs == [42, 43]) }
            else { await #expect(throws: HostSettingsError.self) { try await check.value } }
            #expect(paired.publicVM?.details?.receipt?.nativeRepositoryIDs == nil)
        }
        let stale = PublicRunnerChange.Target(session: UUID(), repository: target.repository)
        await managed.setPublicPaused(true, target: stale, of: mac.id)
        #expect(pane.pauseError != nil)
        #expect(host.managedMacs.settings(of: mac.id)?.awaitingPublicChange == false)
        for paused in [true, false] {
            let task = Task { await managed.setPublicPaused(paused, target: target, of: mac.id) }
            defer { task.cancel() }
            try await waitUntil { host.managedMacs.settings(of: mac.id)?.awaitingPublicChange == true }
            let poll = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
            let reply = try await HostLink.send(poll, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
            guard case .publicRunnerPlan(_, change: let change?) = reply else {
                Issue.record("The public runner did not receive its change.")
                return
            }
            #expect(pane.isChangingPause)
            await controls.apply(change)
            #expect(PublicRunnerControls(installation: runner.installation).isPaused == paused)
            #expect(controls.reportedState(.waitingForJob) == (paused ? .paused : .waitingForJob))
            #expect(controls.reportedState(.startingJob) == (paused ? .finishing : .startingJob))
            if paused { #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() } }
            else { try controls.checkAdmission() }
            details.isPaused = controls.isPaused
            details.receipt = controls.receipt
            let report = HostLinkRequest.publicRunnerReport(
                repositoryID: repository.id, state: controls.reportedState(.running), details: details, activity: []
            )
            _ = try await HostLink.send(report, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
            await task.value
            #expect(pane.publicVM?.details?.isPaused == paused)
            #expect(pane.publicVM?.state == (paused ? .finishing : .running))
            #expect(!pane.isChangingPause && pane.pauseError == nil)
        }
        pane.setVMCount(2, target: target)
        try await waitUntil { host.managedMacs.settings(of: mac.id)?.awaitingPublicChange == true }
        let beforeCount = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
        guard case .publicRunnerPlan(_, change: let countChange?) = try await HostLink.send(
            beforeCount, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString
        ) else {
            Issue.record("Missing VM count request.")
            return
        }
        await controls.apply(countChange)
        details.vmCount = controls.vmCount
        details.receipt = controls.receipt
        details.slots = [
            .init(number: 1, state: .running, guest: details.guest, error: nil),
            .init(number: 2, state: .preparingVM, guest: nil, error: nil)
        ]
        let afterCount = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
        _ = try await HostLink.send(afterCount, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
        try await waitUntil { !pane.changingVMCount }
        #expect(pane.publicVM?.details?.vmCount == 2 && pane.vmCountError == nil)
        #expect(pane.publicVM?.details?.slots == details.slots)
        let newFolder = root.appending(path: "NewVM").path
        #expect(pane.showsSave && !pane.hasEdits)
        pane.editPublicStorage(newFolder, target: target)
        let reopened = MacPaneModel(macs: managed, id: mac.id, relay: (client, shown.id), removed: {})
        #expect(reopened.publicStoragePath == newFolder && reopened.canSave)
        #expect(pane.canSave)
        pane.revert()
        #expect(pane.publicStoragePath == runner.installation.hostRoot.path)
        pane.editPublicStorage(newFolder, target: target)
        pane.save()
        try await waitUntil { host.managedMacs.settings(of: mac.id)?.awaitingPublicChange == true }
        let poll = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
        guard case .publicRunnerPlan(_, change: let edit?) = try await HostLink.send(
            poll, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString
        ) else {
            Issue.record("Missing VM storage request.")
            return
        }
        await controls.apply(edit)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() }
        #expect(controls.reportedState(.running) == .finishing)
        details.receipt = controls.receipt
        details.storage = storage.status(volumes: [])
        details.repositories = [.init(id: repository.id, fullName: repository.fullName, error: "Approval missing")]
        let receipt = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .finishing, details: details, activity: [])
        _ = try await HostLink.send(receipt, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
        try await waitForObservation { !pane.isSaving }
        #expect(pane.publicVM?.details?.storage?.pending?.path == newFolder)
        #expect(!pane.showsSave && !pane.canEditPublicStorage && !pane.hasEdits)
        let hostModel = serviceWindow(host)
        #expect(hostModel.sidebarGroups.first?.title == "Workspace")
        #expect(hostModel.runnerRows.map(\.title) == [HostPane.macName, mac.name])
        #expect(host.managedMacs.nativeMacs.isEmpty)
        guard case .macs(let inventory) = try await client.clientReply(.macs(.listRunners), from: shown) else {
            Issue.record("The paired Mac could not read the VM inventory.")
            return
        }
        model.pane = .settings(.runners)
        // Clients that predate VM status use this field to decide whether native settings are editable.
        #expect(inventory.macs.first?.status != .online)
        #expect(pane.connection?.status == .online)
        model.showRunners(slowPoll, on: shown.id)
        #expect(model.inventory(for: shown.id)?.last?.publicVM == pane.publicVM)
        model.showRunners(inventory, on: shown.id)
        let status = try #require(inventory.runnerMacs.last)
        #expect(status.publicVM == pane.publicVM)
        #expect(status.slots.available == 0 && status.slots.workloads == nil)
        #expect(HostControl.Runners.summary(status).contains(repository.fullName))

        let failedSettings = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { _, reply, _ in
            try await reply(.refused("Settings unavailable"))
        }
        defer { failedSettings.task.cancel() }
        await client.checkStatus(of: shown.id, at: failedSettings.endpoint)
        #expect(!managed.relayIsOnline)
        model.showRunners(inventory, on: shown.id)
        let source = try #require(model.coordinator)
        let vmCard = try #require(model.runnerCards(for: source)?.last)
        #expect(vmCard.mac.isDedicatedVM && vmCard.isReporting && vmCard.running == 1)
        await client.checkStatus(of: shown.id, at: hostEndpoint)

        let settings = try #require(host.managedMacs.settings(of: mac.id))
        // A native save and slot read that finished late cannot undo the switch.
        settings.show(native)
        #expect(settings.publicVM == pane.publicVM)
        #expect(status.withNativeCapacity(from: priorCapacity) == status)
        let publicPane = try #require(model.panes?.repositories(.publicRunners))
        #expect(publicPane.vmRepositoryErrors[repository.id] == "Approval missing")
        settings.show(publicVM: pane.publicVM, expiresAfter: .zero)
        try await waitUntil { settings.publicVM?.state == .offline }
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(pane.publicVM?.state == .offline)
        #expect(publicPane.vmRepositoryErrors.isEmpty)
        #expect(model.sidebarGroups.first?.title == "Workspace")
        #expect(model.inventory(for: shown.id)?.last?.publicVM?.availability == nil)
        #expect(model.runnerRows.last?.status == RunnerStatus(
            symbol: "questionmark.circle", color: .secondaryLabelColor, warning: "Not found on the local network"
        ))

        let unavailable = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { _, reply, _ in
            try await reply(.refused("Native service unavailable"))
        }
        defer { unavailable.task.cancel() }
        await host.managedMacs.checkStatus(of: mac.id, at: unavailable.endpoint)
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(pane.publicVM?.state == .offline)
        #expect(pane.connection?.status == .unreachable("Native service unavailable"))
        let unreachable = RunnerStatus(
            symbol: "exclamationmark.triangle.fill", color: .systemOrange, warning: "Native service unavailable"
        )
        #expect(model.runnerRows.last?.status == unreachable)
        #expect(hostModel.runnerRows.last?.status == unreachable)

        // A restarted coordinator has no service report until the first heartbeat or native read.
        managed.show(restarted)
        #expect(model.runnerRows.last?.title == mac.name)
        #expect(pane.report == nil && pane.publicVM == nil)

        _ = await runner.answer(.saveRunnerLabels(["new"]))
        await host.managedMacs.checkStatus(of: mac.id, at: nativeEndpoint)
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        model.showRunners(inventory, on: shown.id)
        #expect(model.inventory(for: shown.id)?.last?.publicVM == nil)
        #expect(pane.draft?.runnerLabels == "new")
        #expect(!pane.hasEdits)
        #expect(model.sidebarGroups.map(\.title) == ["Workspace", "Administration"])
        #expect(model.sidebarGroups[0].rows.map(\.title) == ["Runs", "Runners", "Repositories"])
        #expect(model.sidebarGroups[1].rows.map(\.title) == ["Build Settings", "Swift Build", "Release Keys", "Macs & Access", "GitHub"])
        #expect(model.runnerRows.map(\.title) == [shown.name, mac.name])
        model.pane = .settings(.repositories(.publicRunners))
        model.pane = .runs
        model.select(model.sidebarGroups[0].rows[2].pane)
        #expect(model.shownPane == .settings(.repositories(.publicRunners)))
        #expect(model.title == "Repositories")
        hostModel.select(hostModel.sidebarGroups[0].rows[2].pane)
        #expect(hostModel.pane == .settings(.repositories(.privateRunners)))
        #expect(hostModel.title == "Repositories")
        model.select(try #require(model.runnerRows.last?.pane))
        #expect(model.shownPane == .settings(.managedMac(mac.id)))
        #expect(pane.publicVM == nil && pane.report != nil && pane.showsSave)
        #expect(host.managedMacs.nativeMacs == [mac])
    }

    @Test func aClientReachesManagedRunnersThroughTheCoordinator() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Coordinator", at: root.appending(path: "Host"))
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        var restarts = 0
        runner.restartHost = { restarts += 1 }
        await runner.configureDefaultPool()
        await runner.refreshPoolStatus()
        runner.sampleResources()
        runner.sampleResources()
        await runner.refreshExternalVolumes()
        let mountedVolumes = try #require(runner.externalVolumes)
        var ownDefaults = HostJobOptions()
        ownDefaults.environment = [.init(name: "RUN_GROUP", value: "local")]
        try await runner.saveJobOptions(.init([.environment: ownDefaults.environment]))
        let managed = try await pair(host.managedMacs, with: runner.management)
        try await waitForObservation { runner.management.managementPort != nil }
        runner.jobStorage = .init(startedAt: .now, freeBytes: 0, volumeUUID: nil, totalBytes: 512_000_000_000)
        await host.managedMacs.checkStatus(of: managed.id, at: try local(runner.management.managementPort))

        // The paired Mac pairs with the coordinator only, and lists its managed runner.
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        let endpoint = try local(host.management.ports[shown.id])
        // The runner list can arrive before the paired Mac has read the coordinator's settings.
        let window = ClientWindowModel(pairing: client, pane: .runners)
        window.showRunners(host.managedMacsRelay.report(for: shown.id, on: host), on: shown.id)
        let source = try #require(window.coordinator)
        let coordinatorCard = try #require(window.runnerCards(for: source)?.first)
        #expect(coordinatorCard.access(in: source.accessReport, coordinator: source) == nil)
        let macs = client.macsManaged(by: shown.id)
        let sample = try #require(window.inventory(for: shown.id)?.last)
        #expect(sample.slots.workloads == runner.runnerSlots.workloads)
        #expect(window.runnerRows.last?.status == nil)
        window.pane = .runs
        #expect(window.inventory(for: shown.id)?.last == sample)

        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(macs.listedMacs == [managed.listed])
        #expect(macs.status(of: managed.id) == .online)
        #expect(window.runnerRows.last?.status?.warning?.contains("Job storage is low on space") == true)
        let tabs = try #require(window.panes)
        let card = try #require(window.runnerCards(for: tabs.coordinator)?.first { $0.id == .managedMac(managed.id) })
        #expect(coordinatorCard.access(in: source.accessReport, coordinator: source) == .admin)
        #expect(card.access(in: source.accessReport, coordinator: source) == .developer)
        #expect(card.activity.report?.jobStorageTotalBytes == 512_000_000_000)
        tabs.visibleRunnerCards = [card.id]
        tabs.select(.runners)
        try await waitUntil { tabs.runner(managed.id).resourceHistory.samples == runner.resourceHistory.samples }
        tabs.visibleRunnerCards = []
        tabs.select(.runners)
        runner.jobStorage = nil
        #expect(runner.management.clients.isEmpty)

        let overview = OverviewModel(coordinator: .remote(client, shown), pane: .buildSettings)
        let batchMode = HostJobOptions.Entry(name: "SWIFT_ENABLE_BATCH_MODE", value: "NO")
        let enabled = HostJobOptions.Entry(name: "TEST_RUNNER_LANGUAGE", value: "ja")
        let disabled = HostJobOptions.Entry(name: "EXTRA", value: "off", isEnabled: false)
        overview.swiftBatchCount = 10
        overview[jobOptions: .buildSettings] = [batchMode]
        overview[jobOptions: .environment] = [enabled, disabled]
        overview.save()
        try await waitForObservation { !overview.isSaving }
        #expect(overview.jobOptionsError == nil)
        #expect(host.jobOptions?.environment == [enabled, disabled])
        try await waitForObservation { runner.jobOptions == host.jobOptions?.enabledEntries }
        #expect(runner.jobOptions?.swiftBatchCount == 10)
        overview.swiftBatchCount = nil
        #expect(runner.jobOptions?.environment == [enabled])
        #expect(try runner.installation.parameters.read().options(managedBy: runner.management.coordinator?.id).buildSettings == [batchMode])
        overview[jobOptions: .environment] = []
        overview.revert()
        #expect(overview[jobOptions: .environment] == [enabled, disabled])
        #expect(overview.swiftBatchCount == 10)

        // The settings report carries only the latest sample. Opening Activity also retrieves the runner's history.
        let pane = MacPaneModel(macs: macs, id: managed.id, relay: (client, shown.id), removed: {})
        #expect(pane.report?.externalVolumes == mountedVolumes)
        let (requests, queue) = AsyncStream<VMSetupSubmission>.makeStream()
        runner.vmSetup = VMSetupStatus()
        runner.vmSetupRequests = queue
        try await pane.prepareVM(.existing(directory: "/Volumes/VM/Runner"))
        #expect(pane.report?.vmSetup?.isRunning == true)
        #expect(host.vmSetup == nil)
        queue.finish()
        var iterator = requests.makeAsyncIterator()
        guard case .existing(let folder) = await iterator.next()?.request else {
            Issue.record("Setup did not reach the selected Mac.")
            return
        }
        #expect(folder == "/Volumes/VM/Runner")
        runner.vmSetup = nil
        runner.vmSetupRequests = nil
        let activity = Task { await pane.watchActivity() }
        defer { activity.cancel() }
        try await waitUntil { pane.resourceHistory.samples == runner.resourceHistory.samples }
        let clock = try #require(runner.resourceHistory.samples.last?.clock)
        runner.sampleResources()
        runner.sampleResources()
        #expect(try await macs.readActivity(of: managed.id, after: clock) == Array(runner.resourceHistory.samples.suffix(2)))
        try await waitUntil { pane.resourceHistory.samples == runner.resourceHistory.samples }
        // It changes the Mac through the coordinator, with the checks of the Mac's own window.
        let settings = try #require(macs.settings(of: managed.id))
        #expect(settings.runnerDraft.pool.capacityInput == String(HostInstallation.defaultMaximumConcurrentJobs))
        settings.runnerDraft.pool.capacityInput = "-1"
        await macs.applyPoolConfiguration(of: managed.id)
        #expect(settings.runnerDraft.errors[.pool] == "Enter a whole number of zero or more for each job limit.")
        settings.runnerDraft.pool.capacityInput = "2"
        #expect(await macs.applyPoolConfiguration(of: managed.id))
        #expect(try runner.pool.configuration()?.maximumConcurrentJobs == 2)
        // The coordinator's own pane for the Mac shows the change as well.
        #expect(host.managedMacs.settings[managed.id]?.report?.poolStatus?.configuration.maximumConcurrentJobs == 2)
        settings.runnerDraft.storageDirectory = "Storage"
        await macs.saveStorageDirectory(of: managed.id)
        #expect(settings.runnerDraft.errors[.storage] == "Enter an absolute folder path.")
        await macs.setPaused(true, of: managed.id)
        #expect(settings.pauseError == nil)
        #expect(runner.isPaused)
        #expect(settings.report?.isPaused == true)
        guard case .macs(let inventory) = try await HostLink.send(.macs(.listRunners), to: endpoint,
            key: shown.pairing.symmetricKey, identity: shown.id.uuidString) else {
            Issue.record("The coordinator did not return its runners.")
            return
        }
        #expect(inventory.runnerMacs.map(\.name) == [shown.name, managed.name])
        #expect(inventory.macs.first?.hostID == managed.hostID)
        let pausedSlots = try #require(inventory.runnerMacs.last?.slots)
        #expect(pausedSlots.state == "paused" && pausedSlots.available == 0 && pausedSlots.limit == 2)
        #expect(pausedSlots.active == 0 && pausedSlots.waiting == 0)
        #expect(pausedSlots.workloads?.map(\.limit) == [2, 0, 0])
        await macs.restart(managed.id)
        #expect(settings.restartError == nil)
        try await waitUntil { restarts == 1 }

        // The coordinator pairs with a waiting Mac, and the person enters its code on the paired Mac.
        let other = HostManagement(store: MemorySecretStore(), name: "Other", advertises: false)
        let waiting = try await waitToPair(other)
        let sheet = AddMacModel(macs: macs)
        sheet.start()
        #expect(sheet.isLookingForMacs)
        try await waitUntil { host.managedMacs.isDiscovering }
        host.managedMacs.pairableMacsChanged([.init(id: "other", name: "Other", endpoint: waiting)])
        try await waitUntil { macs.waitingMacs == [WaitingMac(id: "other", name: "Other")] }
        sheet.pair()
        try await waitForObservation { macs.codeConfirmation != nil && other.pairingWindow?.request?.code != nil }
        #expect(macs.codeConfirmation?.code == other.pairingWindow?.request?.code)
        #expect(other.pairingWindow?.request?.requesterName == "Coordinator")
        // Only the paired Mac that started the pairing gets its code and confirms it.
        let anotherClient = UUID()
        let attempt = try #require(host.managedMacsRelay.report(for: shown.id, on: host).pairingAttempt)
        #expect(host.managedMacsRelay.report(for: anotherClient, on: host).codeConfirmation == nil)
        _ = await host.managedMacsRelay.answer(.confirmCode(attempt: attempt), from: anotherClient, on: host)
        #expect(host.managedMacs.codeConfirmation?.isConfirmed == false)
        let code = try #require(other.pairingWindow?.request?.code)
        #expect(!sheet.verify(code == "000000" ? "111111" : "000000"))
        #expect(host.managedMacs.codeConfirmation?.isConfirmed == false)
        #expect(sheet.verify(code))
        other.allowPairing()
        try await waitUntil { sheet.isChoosingMac }
        let added = try #require(macs.listedMacs.first { $0.name == "Other" })
        #expect(added.name == "Other")
        #expect(host.managedMacs.macs.map(\.id) == [managed.id, added.id])
        #expect(other.coordinator?.name == "Coordinator")
        sheet.stop()
        #expect(!sheet.isLookingForMacs)

        // Removing a Mac on the paired Mac ends its pairing with the coordinator.
        try await waitForObservation { other.managementPort != nil }
        await host.managedMacs.checkStatus(of: added.id, at: try local(other.managementPort))
        await macs.remove(added.id)
        #expect(macs.paneMessage == nil)
        #expect(macs.listedMacs == [managed.listed])
        #expect(host.managedMacs.macs.map(\.id) == [managed.id])
        try await waitUntil { other.coordinator == nil }

        // A Mac that the coordinator cannot reach appears that way, with the time the coordinator last read it.
        await client.checkStatus(of: shown.id, at: endpoint)
        let readAt = try #require(settings.readAt)
        await runner.management.shutDown()
        // The failed read leaves the graph and settings visible with the connection error.
        try await waitUntil { pane.activityError != nil }
        #expect(pane.resourceHistory.samples == runner.resourceHistory.samples)
        activity.cancel()
        await macs.refresh(managed.id)
        guard case .unreachable = macs.status(of: managed.id) else {
            Issue.record("Missing runner connection failure")
            return
        }
        #expect(pane.report != nil && !pane.canSave)
        #expect(settings.readAt == readAt)

        // The runner keeps the last defaults offline and receives edits before taking another forwarded build.
        var changed = try #require(host.jobOptions)
        changed.environment = []
        overview[jobOptions: .environment] = []
        overview.save()
        try await waitForObservation { !overview.isSaving }
        #expect(!overview.hasEdits)
        #expect(host.jobOptions == changed)
        #expect(try runner.installation.parameters.read().options(managedBy: runner.management.coordinator?.id).environment == [enabled])
        runner.management.start()
        try await waitForObservation { runner.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: managed.id, at: try local(runner.management.managementPort))
        #expect(try runner.installation.parameters.read().options(managedBy: runner.management.coordinator?.id) == changed.enabledEntries)
        await runner.management.stopManagement()
        #expect(try runner.installation.parameters.read().options(managedBy: runner.management.coordinator?.id) == ownDefaults)
        await runner.management.shutDown()

        await host.management.shutDown()
        await host.managedMacsRelay.shutDown()
        await host.managedMacs.shutDown()
        await other.shutDown()
        await client.shutDown()
    }
}
