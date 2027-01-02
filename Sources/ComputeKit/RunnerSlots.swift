import Foundation
import XcodeRunnerKit

/// A Mac's reported capacity for a new Xcode job. A job's Xcode and destination are checked at dispatch.
public struct RunnerSlots: Codable, Equatable, Sendable {
    package enum State: RawRepresentable, Codable, Equatable, Sendable {
        case available, busy, paused, nativePaused, unavailable, unknown, refreshing, stale
        case unrecognized(String)

        package init(rawValue: String) {
            self = switch rawValue {
            case "available": .available
            case "busy": .busy
            case "paused": .paused
            case "nativePaused": .nativePaused
            case "unavailable": .unavailable
            case "unknown": .unknown
            case "refreshing": .refreshing
            case "stale": .stale
            default: .unrecognized(rawValue)
            }
        }

        package var rawValue: String {
            switch self {
            case .available: "available"
            case .busy: "busy"
            case .paused: "paused"
            case .nativePaused: "nativePaused"
            case .unavailable: "unavailable"
            case .unknown: "unknown"
            case .refreshing: "refreshing"
            case .stale: "stale"
            case .unrecognized(let value): value
            }
        }

        package init(from decoder: any Decoder) throws {
            self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
        }

        package func encode(to encoder: any Encoder) throws {
            var value = encoder.singleValueContainer()
            try value.encode(rawValue)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case status = "state"
        case available, limit, active, waiting, waitingJobIDs, reason, workloads, sharedSimulatorLimit, lastAdmission, admissionReadError, hasClientWork
        case macFamily
    }

    public struct Workload: Codable, Equatable, Sendable, Identifiable {
        /// Whether queue policy permits new managed jobs when a slot is available.
        public enum Admission: RawRepresentable, Codable, Equatable, Sendable {
            case accepting, paused
            case unknown(String)

            public init(rawValue: String) {
                self = switch rawValue {
                case "accepting": .accepting
                case "paused": .paused
                default: .unknown(rawValue)
                }
            }

            public var rawValue: String {
                switch self {
                case .accepting: "accepting"
                case .paused: "paused"
                case .unknown(let value): value
                }
            }

            public init(from decoder: any Decoder) throws {
                self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
            }

            public func encode(to encoder: any Encoder) throws {
                var value = encoder.singleValueContainer()
                try value.encode(rawValue)
            }
        }

        public let id: String
        public let limit: Int
        public let active: Int
        public let waiting: Int
        /// Why the Mac cannot take some jobs even when this workload has free slots.
        public package(set) var reason: String?
        /// Missing in reports from older hosts. Pausing does not change the saved limit or running-job counts.
        public package(set) var admission: Admission?
        package var sharedVMJobs: Int?
        /// Queues using this same capacity when separate workload limits are not configured.
        public package(set) var sharedWorkloads: [String: Admission]?
        package var admissionWaiting: Int?

        package init(id: String, limit: Int, active: Int, waiting: Int, reason: String? = nil,
                     admission: Admission? = nil, sharedVMJobs: Int? = nil,
                     sharedWorkloads: [String: Admission]? = nil, admissionWaiting: Int? = nil) {
            self.id = id
            self.limit = limit
            self.active = active
            self.waiting = waiting
            self.reason = reason
            self.admission = admission
            self.sharedVMJobs = sharedVMJobs
            self.sharedWorkloads = sharedWorkloads
            self.admissionWaiting = admissionWaiting
        }

        package var available: Int {
            admission == .paused ? 0 : max(0, limit - active - (sharedVMJobs ?? 0) - (admissionWaiting ?? waiting))
        }

        public var name: String {
            sharedWorkloads == nil ? Self.name(for: id) : "Shared native jobs"
        }

        package static func name(for id: String) -> String {
            switch RunnerWorkload(rawValue: id) {
            case .simulator: "Simulator"
            case .macOS: "macOS"
            case .checks: "Short checks"
            case nil: id
            }
        }

        package var partialPauseSummary: String? {
            guard admission != .paused, let sharedWorkloads else { return nil }
            let names = sharedWorkloads.filter { $0.value == .paused }.keys.sorted().map(Self.name(for:))
            return names.isEmpty ? nil : "Paused queues: " + names.joined(separator: ", ")
        }

        public var summary: String {
            let usage = Self.summary(limit: limit, active: active, waiting: waiting, sharedVMJobs: sharedVMJobs)
            let counts: String = switch admission {
            case .paused: "Paused · \(usage)"
            case .unknown(let value): "\(value) · \(usage)"
            case .accepting, nil: usage
            }
            let policy = partialPauseSummary.map { "\(counts) · \($0)" } ?? counts
            return reason.map { "\(policy) · \($0)" } ?? policy
        }

        package static func summary(limit: Int, active: Int, waiting: Int, sharedVMJobs: Int? = nil) -> String {
            let used = active + (sharedVMJobs ?? 0)
            let capacity = limit == 0 ? "Disabled" : "\(used) of \(limit) in use"
            let running = limit == 0 && used > 0 ? " · \(used) running" : ""
            let shared = sharedVMJobs.map { " · \($0) used by VMs" } ?? ""
            return "\(capacity)\(running)\(shared) · \(waiting) waiting"
        }
    }
    public package(set) var workloads: [Workload]?
    /// A non-nil limit also applies to public VMs, including when it is zero.
    public package(set) var sharedSimulatorLimit: Int?

    public var activity: String { activity(includingSharedVMs: true) }

    package func activity(includingSharedVMs: Bool, includingWaiters: Bool = true) -> String {
        guard status == .available || status == .busy || status == .paused || status == .nativePaused else { return summary }
        var parts: [String] = []
        if status == .paused { parts.append("Paused") }
        if status == .nativePaused { parts.append("Native queues paused") }
        let waiting = includingWaiters ? self.waiting : nil
        if let active = includingSharedVMs ? occupiedSlots : active, active > 0 || (waiting ?? 0) > 0 {
            parts.append("\(active) running")
            if let limit, active > limit { parts.append("Limit \(limit)") }
        }
        if let waiting, waiting > 0 { parts.append("\(waiting) waiting") }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        if limit == 0 { return "Disabled" }
        if workloads?.first(where: { $0.id == RunnerWorkload.macOS.rawValue })?.limit == 0 { return "macOS disabled" }
        return "Idle"
    }

    public var summary: String {
        switch status {
        case .available:
            if let available { return "\(available) free" }
        case .busy:
            if limit == 0 { return "Disabled" }
        case .unavailable, .unknown, .refreshing, .stale:
            if let reason { return reason }
        case .paused: break
        case .nativePaused: return "Native queues paused"
        case .unrecognized(let value): return value
        }
        return state.capitalized
    }
    public var state: String { status.rawValue }
    package let status: State
    public let available: Int?
    public let limit: Int?
    public let active: Int?
    public let waiting: Int?
    package var waitingJobIDs: [UUID]?
    package var lastAdmission: Date?
    package var admissionReadError: String?
    package var hasClientWork: Bool?
    package var macFamily: String?
    package var occupiedSlots: Int? {
        let shared = workloads?.first(where: { $0.id == RunnerWorkload.simulator.rawValue })?.sharedVMJobs ?? 0
        return active.map { $0 + shared }
    }
    public let reason: String?

    package init(state: State, available: Int? = 0, limit: Int? = nil, active: Int? = nil, waiting: Int? = nil, reason: String? = nil, workloads: [Workload]? = nil, sharedSimulatorLimit: Int? = nil) {
        status = state
        self.available = available
        self.limit = limit
        self.active = active
        self.waiting = waiting
        self.reason = reason
        self.workloads = workloads
        self.sharedSimulatorLimit = sharedSimulatorLimit
    }

    package init(pool: HostExecutionPool.Status?, additional: [RunnerWorkload: HostExecutionPool.Status] = [:], poolError: String?, storageError: String?) {
        let workloads = pool.map { [$0] + Array(additional.values) }
        let limit = workloads?.reduce(0) { $0 + $1.configuration.maximumConcurrentJobs }
        let active = workloads?.reduce(0) { $0 + $1.activeJobCount }
        let waiting = workloads?.reduce(0) { $0 + $1.waitingJobCount }
        if let storageError {
            self.init(state: .unavailable, limit: limit, active: active, waiting: waiting, reason: storageError)
        } else if let workloads {
            let free = workloads.reduce(0) { count, status in
                count + status.availableSlots
            }
            self.init(state: free > 0 ? .available : .busy, available: free, limit: limit, active: active, waiting: waiting)
        } else {
            self.init(state: .unknown, available: nil, reason: poolError ?? "No pool status.")
        }
        if let workloads, let waiting, waiting > 0 {
            let ids = workloads.flatMap { $0.waitingJobIDs ?? [] }
            if ids.count == waiting { waitingJobIDs = ids }
        }
        if let pool {
            let shared: [String: Workload.Admission]? = additional.isEmpty
                ? Dictionary(uniqueKeysWithValues: RunnerWorkload.allCases.map { ($0.rawValue, .accepting) }) : nil
            self.workloads = RunnerWorkload.allCases.compactMap { kind in
                guard let status = kind == .simulator ? pool : additional[kind] else { return nil }
                return Workload(id: kind.rawValue, limit: status.configuration.maximumConcurrentJobs,
                                active: status.activeJobCount, waiting: status.waitingJobCount, sharedVMJobs: status.sharedVMJobs,
                                sharedWorkloads: shared, admissionWaiting: status.admissionWaitingJobCount)
            }
        }
        if let pool, pool.configuration.shareSimulatorSlots == true {
            sharedSimulatorLimit = pool.configuration.maximumConcurrentJobs
        }
    }
}
