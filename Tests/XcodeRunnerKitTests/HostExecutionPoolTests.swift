import Foundation
import Testing
@testable import XcodeRunnerKit

@Suite(.timeLimit(.minutes(1)))
struct HostExecutionPoolTests {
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
        // A process that another test starts holds a copy of the released slot's lock until it runs its program.
        try await waitUntil { try await pool.status()?.activeJobCount == 0 }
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
        let previous = try await pool.withSlotDescriptor { slot in
            try await HostExecutionPool.withGitHubJob(slot: slot) { token in
                let isActive = try pool.hasGitHubJob(token)
                #expect(isActive)
                return token
            }
        }
        try await pool.withSlotDescriptor { slot in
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
