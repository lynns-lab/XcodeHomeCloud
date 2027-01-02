import Foundation
import Synchronization
import Testing
@testable import XcodeRunnerKit

@Suite(.timeLimit(.minutes(1)))
struct HostExecutionPoolTests {
    @Test func retainedWaitersKeepTheirIdentityAndOrderAcrossReservations() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 1)
        let id = UUID()
        let older = try await pool.enqueue(requestedAt: Date(timeIntervalSince1970: 100), id: id)
        let younger = try await pool.enqueue(requestedAt: Date(timeIntervalSince1970: 100))
        defer { try? older.withdraw(); try? younger.withdraw() }
        let identity = older.identifier
        try older.setPublication(.retained)
        let paused = try #require(try await pool.status())
        #expect(paused.waitingJobCount == 2 && paused.admissionWaitingJobCount == 1)
        #expect(paused.waitingJobIDs?.contains(id) == true)
        let first = try #require(try await pool.reserve(younger, preservingWaiter: true))
        try younger.withdraw()
        try await first.withDescriptor { _ in }
        try older.setPublication(.published)
        let local = try await pool.enqueue(requestedAt: Date(timeIntervalSince1970: 300))
        defer { try? local.withdraw() }
        #expect(try await pool.reserve(local) == nil)
        let reserved = try #require(try await pool.reserve(older, preservingWaiter: true))
        #expect(try older.setPublication(.retained) == false)
        let claimed = try #require(try await pool.status())
        #expect(claimed.waitingJobCount == 1 && claimed.waitingJobIDs?.contains(id) == false)
        try older.returnToQueue(.retained)
        try await reserved.withDescriptor { _ in }
        #expect(older.identifier == identity)
        #expect((try await pool.status())?.waitingJobCount == 2)
        try older.setPublication(.published)
        #expect(try await pool.reserve(local) == nil)
        let resumed = try #require(try await pool.reserve(older))
        try await resumed.withDescriptor { _ in }
        let last = try #require(try await pool.reserve(local))
        try await last.withDescriptor { _ in }
        #expect((try await pool.status())?.waitingJobCount == 0)
    }

    @Test func sequenceAllocationRecoversItsFirstWriteAndIncludesOlderCLIWaiters() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 1)
        let counter = root.appending(path: "pool.lock")
        #expect(try Data(contentsOf: counter).isEmpty)
        let requestedAt = Date(timeIntervalSince1970: 100)
        func legacyWaiter(_ sequence: Int) throws -> FileHandle {
            let file = root.appending(path: "waiter-\(sequence)-\(UUID().uuidString).lock")
            try Data().write(to: file)
            try FileManager.default.setAttributes([.modificationDate: requestedAt], ofItemAtPath: file.path)
            let descriptor = open(file.path, O_RDWR | O_CLOEXEC | O_CLOFORK)
            try #require(descriptor >= 0)
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
            return handle
        }
        let earlierCLI = try legacyWaiter(10)
        var partial = UInt64(11).littleEndian
        try withUnsafeBytes(of: &partial) { try Data($0).write(to: counter) }
        let first = try await pool.enqueue(requestedAt: requestedAt)
        defer { try? first.withdraw() }
        let laterCLI = try legacyWaiter(20)
        let last = try await pool.enqueue(requestedAt: requestedAt)
        defer { try? last.withdraw() }
        #expect(try await pool.reserve(first) == nil)
        #expect(try await pool.reserve(last) == nil)
        try earlierCLI.close()
        let firstSlot = try #require(try await pool.reserve(first))
        try await firstSlot.withDescriptor { _ in }
        #expect(try await pool.reserve(last) == nil)
        try laterCLI.close()
        let lastSlot = try #require(try await pool.reserve(last))
        try await lastSlot.withDescriptor { _ in }
    }

    @Test func sequenceAllocationKeepsTiedOrderAfterAnInterruptedOlderRecord() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 1)
        let requestedAt = Date(timeIntervalSince1970: 100)
        let first = try await pool.enqueue(requestedAt: requestedAt)
        let second = try await pool.enqueue(requestedAt: requestedAt)
        defer { try? first.withdraw(); try? second.withdraw() }
        try first.setPublication(.retained)
        let counter = try FileHandle(forUpdating: root.appending(path: "pool.lock"))
        var partial = UInt64(2).littleEndian
        try withUnsafeBytes(of: &partial) { try counter.write(contentsOf: Data($0)) }
        try counter.close()
        let last = try await pool.enqueue(requestedAt: requestedAt)
        defer { try? last.withdraw() }
        try first.setPublication(.published)
        #expect(try await pool.reserve(second) == nil)
        #expect(try await pool.reserve(last) == nil)
        let firstSlot = try #require(try await pool.reserve(first))
        try await firstSlot.withDescriptor { _ in }
        #expect(try await pool.reserve(last) == nil)
        let secondSlot = try #require(try await pool.reserve(second))
        try await secondSlot.withDescriptor { _ in }
        let lastSlot = try #require(try await pool.reserve(last))
        try await lastSlot.withDescriptor { _ in }
    }

    @Test func waiterPublicationFailuresPreserveBothFilesAndCanBeRetried() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 1)
        let waiter = try await pool.enqueue(requestedAt: Date(timeIntervalSince1970: 100))
        defer { try? waiter.withdraw() }
        let published = root.appending(path: waiter.identifier)
        let retained = root.appending(path: "retained-" + waiter.identifier)
        let contents = Data("do not replace".utf8)
        try contents.write(to: retained)
        #expect(throws: (any Error).self) { try waiter.setPublication(.retained) }
        #expect(try Data(contentsOf: retained) == contents && FileManager.default.fileExists(atPath: published.path))
        try FileManager.default.removeItem(at: retained)
        try waiter.setPublication(.retained)
        let time = try retained.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        #expect(time == Date(timeIntervalSince1970: 100))
        try contents.write(to: published)
        #expect(throws: (any Error).self) { try waiter.setPublication(.published) }
        #expect(try Data(contentsOf: published) == contents && FileManager.default.fileExists(atPath: retained.path))
        try FileManager.default.removeItem(at: published)
        try waiter.setPublication(.published)
        let slot = try #require(try await pool.reserve(waiter))
        try await slot.withDescriptor { _ in }
    }

    @Test func statusKeepsIncompleteMetadataConservativelyWaiting() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root.appending(path: "Pool"))
        try await pool.configure(maximumConcurrentJobs: 1)
        let intake = RunnerIntake(hostRoot: root)
        let work = RunnerIntake.Work.paired(.simulator, intake: intake)
        let waiter = try await pool.enqueue(requestedAt: .now, work: work)
        defer { try? waiter.withdraw() }
        let file = pool.directory.appending(path: waiter.identifier)
        try Data("{\"paired\":".utf8).write(to: file)
        var status = try #require(try await pool.status())
        #expect(status.waitingJobCount == 1 && status.admissionWaitingJobCount == nil && status.availableSlots == 0)
        try JSONEncoder().encode(work).write(to: file)
        try Data().write(to: intake.pausedRecord(for: .simulator))
        status = try #require(try await pool.status())
        #expect(status.waitingJobCount == 1 && status.admissionWaitingJobCount == 0 && status.availableSlots == 1)
        let local = try await pool.enqueue(requestedAt: .now.addingTimeInterval(1))
        defer { try? local.withdraw() }
        let slot = try #require(try await pool.reserve(local))
        try await slot.withDescriptor { _ in }
    }

    @Test(arguments: RunnerWorkload.allCases, [false, true])
    func hostUpdateKeepsStandaloneWaitersAndLetsExistingJobsContinue(_ workload: RunnerWorkload, symlinkedPool: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "ExecutionPool")
        if symlinkedPool {
            let physical = root.appending(path: "Moved/ExecutionPool")
            try FileManager.default.createDirectory(at: physical, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: physical)
        }
        let base = HostExecutionPool(directory: directory)
        try await base.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 1))
        let pool = workload.pool(in: base)
        let standalone = pool.respectingHostUpdates(in: root)
        let existing = try #require(try await pool.reserveAvailableSlot())
        let local = try await standalone.enqueue(requestedAt: .now.addingTimeInterval(-10))
        let paired = try await pool.enqueue(requestedAt: .now.addingTimeInterval(-5), work: .paired(workload, intake: RunnerIntake(hostRoot: root)))
        let continuingPool = workload.pool(in: HostExecutionPool(directory: base.directory))
        let continuation = try await continuingPool.enqueue(requestedAt: .now)
        defer { try? local.withdraw(); try? paired.withdraw(); try? continuation.withdraw() }
        let intake = RunnerIntake(hostRoot: root)
        enum PreviousWork: Decodable {
            case continuingWork
            case paired(RunnerWorkload, intake: RunnerIntake)
        }
        let waiterRecords = try FileManager.default.contentsOfDirectory(at: pool.directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("waiter-") }
        var continuingRecords = 0
        var pairedRecords = 0
        for record in waiterRecords {
            let data = try Data(contentsOf: record)
            if data.isEmpty { continue }
            switch try JSONDecoder().decode(PreviousWork.self, from: data) {
            case .continuingWork: continuingRecords += 1
            case .paired: pairedRecords += 1
            }
        }
        #expect(continuingRecords == 1 && pairedRecords == 1)
        try Data().write(to: intake.pausedRecord)
        try Data(UUID().uuidString.utf8).write(to: intake.updatePauseRecord)
        let running = try await base.workloadStatusesForUpdate()
        #expect(running[workload]?.activeJobCount == 1)
        try await existing.withDescriptor { _ in }
        #expect(try await standalone.reserveAvailableSlot() == nil)
        #expect(try await standalone.reserve(local) == nil)
        let finishing = try #require(try await continuingPool.reserve(continuation))
        try await finishing.withDescriptor { _ in }
        #expect(try await pool.status()?.waitingJobCount == 2)
        try FileManager.default.removeItem(at: intake.updatePauseRecord)
        let localSlot = try #require(try await standalone.reserve(local))
        try await localSlot.withDescriptor { _ in }
        #expect(try await pool.reserve(paired) == nil)
        try FileManager.default.removeItem(at: intake.pausedRecord)
        let pairedSlot = try #require(try await pool.reserve(paired))
        try await pairedSlot.withDescriptor { _ in }
    }

    @Test func jobsRequireExplicitConfiguration() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        #expect(try pool.configuration() == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))

        do {
            try await pool.withSlot { Issue.record("An unconfigured pool admitted a job.") }
            Issue.record("An unconfigured pool returned successfully.")
        } catch HostExecutionPool.ConfigurationError.notConfigured { }

        #expect(try pool.configuration() == nil)
        let configured = try await pool.configure(maximumConcurrentJobs: 2, simulatorRetention: .forever)
        #expect(configured == HostExecutionPool.Configuration(maximumConcurrentJobs: 2, simulatorRetention: .forever))
        try await pool.withSlot { }
        #expect(try await pool.status()?.configuration == configured)
    }

    @Test func waiterFromAnOlderClientFailsStatusUntilAbandonedAndDoesNotBlockAdmissionAfterward() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 1)
        let abandoned = root.appending(path: "waiter-0-medium-\(UUID().uuidString).lock")
        try Data().write(to: abandoned)

        // The other client is another process. A process that a test starts must not get a copy of its lock,
        // which would last until that process runs its program.
        let descriptor = open(abandoned.path(percentEncoded: false), O_RDWR | O_CLOEXEC | O_CLOFORK)
        try #require(descriptor >= 0)
        let ownership = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        await #expect {
            _ = try await pool.status()
        } throws: { error in
            guard case HostExecutionPool.ConfigurationError.invalidStoredWaiter(let url) = error else { return false }
            return url.lastPathComponent == abandoned.lastPathComponent
        }
        try ownership.close()

        try await pool.withSlot {}

        #expect(!FileManager.default.fileExists(atPath: abandoned.path))
        #expect(try await pool.status()?.activeJobCount == 0)
        #expect(try await pool.status()?.waitingJobCount == 0)
    }

    @Test func sharingTracksExistingVMJobsAndOnlyDisplacesIdleGuests() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configureHosted(.init(maximumConcurrentJobs: 2, vmCount: 2))
        let first = try #require(try await pool.reserveVM(1, forJob: false))
        let second = try #require(try await pool.reserveVM(2, forJob: false))
        let job = try #require(try await pool.reserveVM(2, forJob: true))
        defer { withExtendedLifetime((first, second, job)) {} }
        #expect(try await pool.status()?.freeSlots == 2)
        try await pool.configureHosted(.init(shareSimulatorSlots: true))
        #expect(try await pool.status()?.freeSlots == 1)
        try await pool.configure(maximumConcurrentJobs: 1)
        #expect(try await pool.excessVMs() == [1])
        #expect(try await pool.reserveVM(1, forJob: true) == nil)
        #expect(try await pool.reserveAvailableSlot() == nil)
        let waiter = try await pool.enqueue(requestedAt: Date())
        #expect(try await pool.reserve(waiter) == nil)
        try await pool.configureHosted(.init(shareSimulatorSlots: false))
        let native = try #require(try await pool.reserve(waiter))
        try await native.withDescriptor { _ in }
        #expect(try await pool.excessVMs().isEmpty)
    }

    @Test func imageVerificationKeepsNativeJobsAndProtectsItsGuestWhilePublicJobsAreOff() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configureHosted(.init(maximumConcurrentJobs: 2, vmCount: 0, shareSimulatorSlots: true))
        let native = try #require(try await pool.reserveAvailableSlot())
        let before = try pool.configuration()
        var verification = try await pool.reserveVMForMaintenance(1)
        #expect(verification != nil)
        #expect(try await pool.reserveVMForMaintenance(1) == nil)
        #expect(try await pool.reserveVMForMaintenance(2) == nil)
        #expect(try await pool.reserveVM(1, forJob: false) == nil)
        #expect(try await pool.reserveAvailableSlot() == nil)
        #expect(try await pool.excessVMs().isEmpty)
        try await native.withDescriptor { _ in
            let status = try await pool.status()
            #expect(status?.activeJobCount == 1)
            #expect(status?.sharedVMJobs == 1)
        }
        #expect(try pool.configuration() == before)
        verification = nil
        try await pool.withSlot {
            try await pool.withSlot {}
        }
        #expect(try pool.configuration()?.vmCount == 0)
    }

    @Test func imageVerificationLeavesSharedCapacityForAlreadyQueuedSimulatorJobs() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 0, shareSimulatorSlots: true))
        var verification = try await pool.reserveVMForMaintenance(1)
        #expect(verification != nil)
        let waiting = try await pool.enqueue(requestedAt: .now)
        #expect(try await pool.reserve(waiting) == nil)
        verification = nil
        // A second physical guest must not take the free capacity before this existing request can poll.
        #expect(try await pool.reserveVMForMaintenance(1) == nil)
        try await pool.withLocalSlot(waiting: waiting) { _ in
            let competing = try await pool.reserveVMForMaintenance(1)
            #expect(competing == nil)
        }
        // An eligible waiter uses only its share; it does not disable spare maintenance capacity.
        try await pool.configure(maximumConcurrentJobs: 3)
        let next = try await pool.enqueue(requestedAt: .now)
        defer { withExtendedLifetime(next) {} }
        let spare = try await pool.reserveVMForMaintenance(1)
        #expect(spare != nil)
    }

    @Test func imageVerificationRefusesDisabledSharingAndObservesLiveLimitChanges() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configureHosted(.init(maximumConcurrentJobs: 0, vmCount: 2, shareSimulatorSlots: true))
        #expect(throws: HostExecutionPool.ConfigurationError.self) { try pool.configurationForVMMaintenance() }
        await #expect(throws: HostExecutionPool.ConfigurationError.self) { try await pool.reserveVMForMaintenance(1) }
        try await pool.configure(maximumConcurrentJobs: 1)
        #expect(try pool.configurationForVMMaintenance().maximumConcurrentJobs == 1)
        var verification = try await pool.reserveVMForMaintenance(1)
        #expect(verification != nil)
        try await pool.configure(maximumConcurrentJobs: 0)
        #expect(try await pool.reserveAvailableSlot() == nil)
        verification = nil
        await #expect(throws: HostExecutionPool.ConfigurationError.self) { try await pool.reserveVMForMaintenance(1) }
        #expect(try pool.configuration()?.maximumConcurrentJobs == 0)
        #expect(try pool.configuration()?.vmCount == 2)

        try await pool.configure(maximumConcurrentJobs: 1)
        var oldGuest = try await pool.reserveVM(1, forJob: false)
        #expect(oldGuest != nil)
        defer { withExtendedLifetime(oldGuest) {} }
        let requested = Mutex((valid: true, checks: 0))
        let protected = AsyncStream<Void>.makeStream()
        defer { protected.continuation.finish() }
        let waiting = Task {
            try await pool.reserveVMForMaintenance(1, whileRequested: {
                requested.withLock { state in
                    state.checks += 1
                    if state.checks == 2 { protected.continuation.yield() }
                    return state.valid
                }
            })
        }
        defer { waiting.cancel() }
        for await _ in protected.stream { break }
        requested.withLock { $0.valid = false }
        #expect(try await waiting.value == nil)
        #expect(oldGuest != nil)
        // Invalidation returns without retiring the old guest. Normal admission waits for actual kernel lock release.
        oldGuest = nil
        try await pool.withSlot {
            let status = try await pool.status()
            #expect(status?.sharedVMJobs == 0)
        }
    }

    @Test func protectedVMCapacityCannotBeTakenByAnotherWarmGuest() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 2, shareSimulatorSlots: true))
        let pending = try #require(try await pool.reserveVM(2, forJob: true))
        defer { withExtendedLifetime(pending) {} }
        #expect(try await pool.reserveVM(1, forJob: false) == nil)
        #expect(try await pool.reserveAvailableSlot() == nil)
    }

    @Test func concurrentPartialUpdatesPreserveBothSettings() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 4)

        async let capacity = pool.configure(maximumConcurrentJobs: 2)
        async let retention = pool.configure(simulatorRetention: .forever)
        _ = try await (capacity, retention)

        let reopened = HostExecutionPool(directory: root)
        #expect(try reopened.configuration() == HostExecutionPool.Configuration(
            maximumConcurrentJobs: 2, simulatorRetention: .forever
        ))
    }

    @Test func onlyTheCurrentGitHubJobCanReuseItsSlot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 1)
        let previous = try await pool.withLocalSlot { slot in
            try await HostExecutionPool.withGitHubJob(slot: slot) { token in
                let isActive = try pool.hasGitHubJob(token)
                #expect(isActive)
                return token
            }
        }
        try await pool.withLocalSlot { slot in
            let previousIsActive = try pool.hasGitHubJob(previous)
            #expect(!previousIsActive)
            try await HostExecutionPool.withGitHubJob(slot: slot) { token in
                let previousIsActive = try pool.hasGitHubJob(previous)
                #expect(!previousIsActive)
                let isActive = try pool.hasGitHubJob(token)
                #expect(isActive)
            }
        }
    }

    @Test func invalidUpdatesPreserveTheSavedConfiguration() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        let initial = try await pool.configure(maximumConcurrentJobs: 2, simulatorRetention: .forever)

        do {
            try await pool.configure(simulatorRetention: .idleTimeout(minutes: 0))
            Issue.record("An invalid timeout was saved.")
        } catch HostExecutionPool.ConfigurationError.invalidSimulatorRetention { }
        #expect(try pool.configuration() == initial)
    }
}
