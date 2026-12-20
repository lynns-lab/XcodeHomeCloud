import Darwin
import Dispatch
import Foundation
import OSLog
import XcodeRunnerKit

/// A local timeline of what XcodeHomeRunner observed on this Mac before a GitHub job started.
final class GitHubJobTimeline: Sendable {
    enum Event: String, Encodable, Sendable {
        case poolSample, queueObserved, queueRead, queueUnavailable, capacityOffered, availableJobsLookupFailed
        case listenerConnecting, listenerUnavailable, sessionOpened, sessionStopped
        case pollSent, pollResponded, pollInterrupted, messageUndecodable
        case offerReceived, assignmentReceived, jobStarted, jobCompleted
        case jobWaitAnswered, jobHeld
        case admissionQueued, slotAcquired, githubAcquireStarted, githubAcquireFinished
        case runnerLaunched, workerObserved, admissionEnded
        case dashboardOperationStopped, storagePreparationDelayed
    }

    enum Capacity: String, Encodable, Sendable {
        case selected, holdingSlot, workerRunning, notSelected, refreshingLabels

        var slots: Int {
            switch self {
            case .selected, .holdingSlot: 1
            case .notSelected, .refreshingLabels, .workerRunning: 0
            }
        }
    }

    struct PoolSample: Encodable, Equatable, Sendable {
        enum State: String, Encodable, Sendable {
            case paused, unreadable, unconfigured, disabled, full, queuedWork, available
        }

        let state: State
        let maximumSlots: Int?
        let activeSlots: Int?
        let waitingJobs: Int?
        let freeSlots: Int?
        let eligibleSlots: Int
        let listeningScaleSets: Int
        let selectedScaleSets: Int
    }

    struct Listener: Encodable, Sendable {
        let name: String
        var scaleSetID: Int?
        var sessionID: UUID?
        var labels: [String]?
    }

    enum AdmissionSource: String, Encodable, Sendable {
        case offer, assignment, assignmentCount, availableJobsLookup
    }

    enum Outcome: String, Encodable, Sendable { case finished, failed, cancelled, labelsChanged }

    enum QueueReadResult: String, Encodable, Sendable { case fetched, unchanged, failed }

    struct Entry: Encodable, Sendable {
        let event: Event
        let workload: String
        var timestamp = Date()
        var repositoryID: Int?
        var connectionID: UUID?
        var listener: Listener?
        var pool: PoolSample?
        var pollID: UUID?
        var capacity: Int?
        var capacityReason: Capacity?
        var httpStatus: Int?
        var queueReadResult: QueueReadResult?
        var retryAt: Date?
        var messageID: Int?
        var availableJobs: Int?
        var assignedJobs: Int?
        var runnerRequestID: Int64?
        var runnerID: Int?
        var workflowRunID: Int64?
        var jobID: UUID?
        var jobDisplayName: String?
        var requestedLabels: [String]?
        var requestedAt: Date?
        var priorityAt: Date?
        var prioritySource: String?
        var candidateJobID: Int64?
        var submissionID: UUID?
        var queueTime: Date?
        var requestingMac: String?
        var waitSeconds: TimeInterval?
        var estimatedSeconds: TimeInterval?
        var fastestSeconds: TimeInterval?
        var scaleSetAssignTime: Date?
        var runnerAssignTime: Date?
        var finishTime: Date?
        var source: AdmissionSource?
        var acquired: Bool?
        var outcome: Outcome?
        var reason: String?
    }

    struct Context: Sendable {
        let timeline: GitHubJobTimeline
        let repositoryID: Int
        let workload: RunnerWorkload
        let connectionID = UUID()
        var listener: Listener

        func record(_ event: Event, _ update: (inout Entry) -> Void = { _ in }) {
            timeline.record(entry(event, update))
        }

        func entry(_ event: Event, _ update: (inout Entry) -> Void = { _ in }) -> Entry {
            var entry = Entry(event: event, workload: workload.rawValue, repositoryID: repositoryID,
                              connectionID: connectionID, listener: listener)
            update(&entry)
            return entry
        }
    }

    private let queue = DispatchQueue(label: "GitHub job timeline", qos: .utility)
    private let writer: Writer

    init(logsDirectory: URL, maximumBytes: UInt64 = 16 * 1024 * 1024) {
        writer = Writer(directory: logsDirectory, maximumBytes: maximumBytes)
    }

    func record(_ entry: Entry) {
        queue.async { self.writer.append(entry) }
    }

    func record(_ entries: @escaping @Sendable () -> [Entry]) {
        queue.async {
            for entry in entries() { self.writer.append(entry) }
        }
    }

    /// Drain after the last listener and pool monitor stop.
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// The encoder, file appends, and rotation are used only on the timeline queue.
    private final class Writer: @unchecked Sendable {
        private let current: URL
        private let previous: URL
        private let maximumBytes: UInt64
        private let encoder = JSONEncoder()
        private let logger = Logger(subsystem: "lynnpd.xcodehomerunner", category: "GitHub job timeline")
        private var reportedError = false

        init(directory: URL, maximumBytes: UInt64) {
            current = directory.appending(path: "github-job-timeline.jsonl")
            previous = directory.appending(path: "github-job-timeline.previous.jsonl")
            self.maximumBytes = maximumBytes
            encoder.dateEncodingStrategy = .custom { date, encoder in
                var value = encoder.singleValueContainer()
                try value.encode(date.ISO8601Format(.init(includingFractionalSeconds: true)))
            }
        }

        func append(_ entry: Entry) {
            do {
                var line = try encoder.encode(entry)
                line.append(0x0a)
                let size = UInt64(line.count)
                guard size <= maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
                var (destination, bytes) = try openFile()
                while bytes > maximumBytes - size {
                    if try isCurrent(destination) {
                        guard rename(current.path(percentEncoded: false), previous.path(percentEncoded: false)) == 0 else {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                        }
                    }
                    (destination, bytes) = try openFile()
                }
                do { try destination.write(contentsOf: line) }
                catch {
                    try? destination.truncate(atOffset: bytes)
                    throw error
                }
                reportedError = false
            } catch {
                if !reportedError {
                    logger.error("Could not write the GitHub job timeline. Some events may be missing.")
                    reportedError = true
                }
            }
        }

        private func openFile() throws -> (FileHandle, UInt64) {
            // Open each time so archiving or removing the active file never strands later records.
            let descriptor = open(current.path(percentEncoded: false), O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let opened = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            let end = try opened.seekToEnd()
            let bytes = try Self.endOfLastLine(in: opened, before: end)
            if bytes < end { try opened.truncate(atOffset: bytes) }
            return (opened, bytes)
        }

        private func isCurrent(_ file: FileHandle) throws -> Bool {
            var opened = stat()
            guard fstat(file.fileDescriptor, &opened) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            var named = stat()
            guard lstat(current.path(percentEncoded: false), &named) == 0 else {
                if errno == ENOENT { return false }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
        }

        /// A process can exit after writing only part of the final record.
        private static func endOfLastLine(in file: FileHandle, before end: UInt64) throws -> UInt64 {
            guard end > 0 else { return 0 }
            var offset = end - 1
            try file.seek(toOffset: offset)
            if try file.read(upToCount: 1)?.first == 0x0a { return end }
            while offset > 0 {
                let length = Int(min(offset, 4096))
                offset -= UInt64(length)
                try file.seek(toOffset: offset)
                if let chunk = try file.read(upToCount: length), let newline = chunk.lastIndex(of: 0x0a) {
                    return offset + UInt64(newline - chunk.startIndex + 1)
                }
            }
            return 0
        }
    }
}
