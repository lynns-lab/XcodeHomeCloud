#if arch(arm64)
import AppKit
import Darwin
import Foundation
import OSLog
import XcodeRunnerHostProtocol

// Keep the existing integer timestamp and service array encodings for older hosts and guests.
enum VMClockCommand: Decodable, Sendable {
    case synchronize(Int)
    case install([VMEgress.Service])

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let time = try? value.decode(Int.self) { self = .synchronize(time) }
        else { self = .install(try value.decode([VMEgress.Service].self)) }
    }
}

@MainActor final class VMClockConnection {
    private enum Connection {
        case ready(VMWire)
        case exchanging(Task<Void, any Error>)
        case closed
    }
    private var connection: Connection

    private enum WakeUpdates {
        case awaitingJob(awake: SuspendingClock.Instant, elapsed: ContinuousClock.Instant)
        case needsRefresh
        case monitoring(AsyncStream<Void>.Continuation, Task<Void, Never>)
        case stopped
    }
    private var updates = WakeUpdates.needsRefresh
    private let notifications: NotificationCenter
    private let supportsWakeClock: Bool
    private var observer: NotificationCenter.ObservationToken?
    private let elapsedNow: @Sendable () -> ContinuousClock.Instant

    init(wire: VMWire, wakeNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         supportsWakeClock: Bool, elapsedNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        connection = .ready(wire)
        notifications = wakeNotifications
        self.supportsWakeClock = supportsWakeClock
        self.elapsedNow = elapsedNow
    }

    func resume() async throws {
        // Until dispatch, a wake must invalidate readiness synchronously. A background
        // task could otherwise run after the worker has already sent the job.
        observer = notifications.addObserver(of: NSWorkspace.self, for: .didWake) { [weak self] _ in
            guard let self else { return }
            switch updates {
            case .awaitingJob: updates = .needsRefresh
            case .monitoring(let sink, _): sink.yield()
            case .needsRefresh, .stopped: break
            }
        }
        try await synchronizeForJob()
        try await confirmClock()
    }

    private func synchronizeForJob() async throws {
        updates = .awaitingJob(awake: .now, elapsed: elapsedNow())
        try await synchronize()
    }

    private func needsRefresh() throws -> Bool {
        switch updates {
        case .awaitingJob(let awake, let elapsed):
            // A wake notification may still be queued between socket writes. Take
            // the elapsed samples inside the awake interval so reading the clocks
            // cannot itself look like sleep.
            return elapsed.duration(to: elapsedNow()) > awake.duration(to: .now)
        case .needsRefresh: return true
        case .monitoring, .stopped: throw CancellationError()
        }
    }

    func confirmClock() async throws {
        while try needsRefresh() {
            guard supportsWakeClock else {
                throw HostSettingsError("The Mac woke before dispatch and the guest cannot refresh its clock.")
            }
            try await synchronizeForJob()
        }
        // One-shot agents close this socket after their resume reply.
        // A monitoring agent closes it if a clock correction fails.
        guard supportsWakeClock else { return }
        guard case .ready(let wire) = connection, wire.isWaiting else {
            throw HostSettingsError("The guest clock disconnected before dispatch.")
        }
    }

    func jobSent() {
        guard supportsWakeClock else {
            observer = nil
            updates = .stopped
            return
        }
        let (wakes, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates = .monitoring(sink, Task { [weak self] in
            for await _ in wakes {
                guard let self, !Task.isCancelled else { return }
                do { try await synchronize() }
                catch {
                    if !Task.isCancelled {
                        Logger(subsystem: "lynnpd.xcodehomerunner", category: "VM")
                            .error("Could not resynchronize the guest clock after wake: \(error.localizedDescription)")
                    }
                    return
                }
            }
        })
    }

    func stop() async {
        observer = nil
        let previous = updates
        updates = .stopped
        if case .monitoring(let sink, let monitor) = previous {
            sink.finish()
            monitor.cancel()
        }
        let current = connection
        connection = .closed
        if case .exchanging(let request) = current {
            request.cancel()
            _ = await request.result
        }
        if case .monitoring(_, let monitor) = previous { await monitor.value }
    }

    // The guest acknowledges one message at a time. Keep the active exchange within
    // reach of stop() even when a wake arrives during route installation.
    private func request(_ perform: @escaping @Sendable (VMWire) async throws -> Void) async throws {
        while case .exchanging(let active) = connection { try await active.value }
        guard case .ready(let wire) = connection else { throw CancellationError() }
        try Task.checkCancellation()
        let task = Task {
            do {
                try await perform(wire)
                if case .exchanging = connection { connection = .ready(wire) }
            } catch {
                // A partial frame cannot be reused for the next exchange.
                connection = .closed
                throw error
            }
        }
        connection = .exchanging(task)
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    // A second sleep can interrupt an exchange. Count only time the Mac is awake
    // for both kinds of acknowledgement on this socket.
    private func synchronize() async throws {
        try await request { wire in
            let now = Int(Date().timeIntervalSince1970)
            try await wire.send(now, clock: .suspending)
            guard try await wire.receive(Int.self, timeout: .seconds(10), clock: .suspending) == now else {
                throw HostSettingsError("The guest did not confirm the updated clock.")
            }
        }
    }

    func install(_ routes: [VMEgress.Service]) async throws {
        try await request { wire in
            try await wire.send(routes, clock: .suspending)
            guard try await wire.receive(Bool.self, timeout: .seconds(15), clock: .suspending) else {
                throw HostSettingsError("The guest did not confirm its native connections.")
            }
        }
    }
}

/// Each guest uses the host's timestamp until the next synchronization or shutdown.
actor GuestClock {
    private let notifications: NotificationCenter
    private let sample: @Sendable () -> (instant: ContinuousClock.Instant, wall: Date)
    private let setTime: @Sendable (timeval) throws -> Void
    private var reference: (seconds: Int, instant: ContinuousClock.Instant)?

    init(notifications: NotificationCenter, sample: @escaping @Sendable () -> (ContinuousClock.Instant, Date),
         setTime: @escaping @Sendable (timeval) throws -> Void) {
        self.notifications = notifications
        self.sample = sample
        self.setTime = setTime
    }

    func synchronize(to seconds: Int) throws {
        let (instant, wall) = sample()
        try adjust(timeval(tv_sec: seconds, tv_usec: 0), wall: wall)
        reference = (seconds, instant)
    }

    private func adjust(_ time: timeval, wall: Date) throws {
        let expected = Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
        // The host sends whole seconds. Avoid rewinding a running guest by a fraction
        // of a second on wake or reacting to our own clock adjustments.
        if reference == nil || abs(wall.timeIntervalSince1970 - expected) >= 1 {
            try setTime(time)
        }
    }

    private func correctClock() throws {
        guard let reference else { return }
        let (instant, wall) = sample()
        let (seconds, attoseconds) = reference.instant.duration(to: instant).components
        let (whole, overflow) = reference.seconds.addingReportingOverflow(Int(seconds))
        guard !overflow else { throw POSIXError(.EOVERFLOW) }
        let microseconds = Int32(attoseconds / 1_000_000_000_000)
        try adjust(timeval(tv_sec: whole, tv_usec: microseconds), wall: wall)
    }

    func maintain<T: Sendable>(_ hostTime: Int, while work: @escaping @Sendable () async throws -> T) async throws -> T {
        let (changes, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = notifications.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: nil) { _ in
            sink.yield()
        }
        defer {
            notifications.removeObserver(observer)
            sink.finish()
        }
        try synchronize(to: hostTime)
        return try await withThrowingTaskGroup(of: T.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                for await _ in changes {
                    try Task.checkCancellation()
                    try await self.correctClock()
                }
                throw CancellationError()
            }
            group.addTask(operation: work)
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }
}
#endif
