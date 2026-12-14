import XcodeRunnerKit

/// A Mac's reported capacity for a new Xcode job. A job's Xcode and destination are checked at dispatch.
public struct RunnerSlots: Codable, Equatable, Sendable {
    public struct Workload: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let limit: Int
        public let active: Int
        public let waiting: Int

        public var name: String {
            switch RunnerWorkload(rawValue: id) {
            case .simulator: "Simulator"
            case .macOS: "macOS"
            case .checks: "Short checks"
            case nil: id
            }
        }

        public var summary: String { Self.summary(limit: limit, active: active, waiting: waiting) }

        package static func summary(limit: Int, active: Int, waiting: Int) -> String {
            let capacity = limit == 0 ? "Disabled" : "\(active) of \(limit) in use"
            let running = limit == 0 && active > 0 ? " · \(active) running" : ""
            return "\(capacity)\(running) · \(waiting) waiting"
        }
    }
    public private(set) var workloads: [Workload]?

    public var activity: String {
        guard state == "available" || state == "busy" || state == "paused" else { return summary }
        var parts: [String] = []
        if state == "paused" { parts.append("Paused") }
        if let active, active > 0 || (waiting ?? 0) > 0 {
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
        switch state {
        case "available":
            if let available { return "\(available) free" }
        case "busy":
            if limit == 0 { return "Disabled" }
        case "unavailable", "unknown":
            if let reason { return reason }
        default: break
        }
        return state.capitalized
    }
    public let state: String
    public let available: Int?
    public let limit: Int?
    public let active: Int?
    public let waiting: Int?
    public let reason: String?

    package init(state: String, available: Int? = 0, limit: Int? = nil, active: Int? = nil, waiting: Int? = nil, reason: String? = nil, workloads: [Workload]? = nil) {
        self.state = state
        self.available = available
        self.limit = limit
        self.active = active
        self.waiting = waiting
        self.reason = reason
        self.workloads = workloads
    }

    package init(pool: HostExecutionPool.Status?, additional: [RunnerWorkload: HostExecutionPool.Status] = [:], poolError: String?, storageError: String?) {
        let workloads = pool.map { [$0] + Array(additional.values) }
        let limit = workloads?.reduce(0) { $0 + $1.configuration.maximumConcurrentJobs }
        let active = workloads?.reduce(0) { $0 + $1.activeJobCount }
        let waiting = workloads?.reduce(0) { $0 + $1.waitingJobCount }
        if let storageError {
            self.init(state: "unavailable", limit: limit, active: active, waiting: waiting, reason: storageError)
        } else if let workloads {
            let free = workloads.reduce(0) { count, status in
                count + max(0, max(0, status.configuration.maximumConcurrentJobs - status.activeJobCount) - status.waitingJobCount)
            }
            self.init(state: free > 0 ? "available" : "busy", available: free, limit: limit, active: active, waiting: waiting)
        } else {
            self.init(state: "unknown", available: nil, reason: poolError ?? "No pool status.")
        }
        if let pool, !additional.isEmpty {
            self.workloads = RunnerWorkload.allCases.compactMap { kind in
                guard let status = kind == .simulator ? pool : additional[kind] else { return nil }
                return Workload(id: kind.rawValue, limit: status.configuration.maximumConcurrentJobs,
                                active: status.activeJobCount, waiting: status.waitingJobCount)
            }
        }
    }
}
