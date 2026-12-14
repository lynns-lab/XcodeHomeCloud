import Foundation

struct ActionJobLayout {
    enum Placeholder: String {
        case notStarted = "Not started"
        case unmatched = "Jobs not matched"
    }

    enum Target: Hashable {
        case job(ActionJob.ID)
        case matrix(String)
        case placeholder(String, Placeholder)
    }

    struct Box: Identifiable {
        let id: Target
        let jobs: [ActionJob]
        let needs: [String]

        func contains(_ selection: ActionJob.ID?) -> Bool {
            jobs.contains { $0.id == selection }
        }

        var statusJob: ActionJob? {
            func priority(_ job: ActionJob) -> Int {
                switch job.state {
                case .failed: 0
                case .interrupted where job.conclusion == "cancelled" || job.conclusion == "stale": 1
                case .running: 2
                case .queued: 3
                case .interrupted: 4
                case .succeeded: 6
                default: 5
                }
            }
            return jobs.min { priority($0) < priority($1) }
        }

        var summary: String {
            var counts: [String: Int] = [:]
            for job in jobs {
                let label: String = switch job.state {
                case let state? where state != .interrupted: state.rawValue
                default: (job.conclusion ?? job.status).replacingOccurrences(of: "_", with: " ")
                }
                counts[label, default: 0] += 1
            }
            var parts: [String] = []
            if let failed = counts.removeValue(forKey: "failed") { parts.append("\(failed) failed") }
            for (label, count) in counts.sorted(by: { $0.key < $1.key }) {
                parts.append("\(count) \(label)")
            }
            return parts.joined(separator: " · ")
        }
    }

    struct Edge: Equatable {
        let from: Target
        let to: Target

        func touches(_ target: Target) -> Bool { from == target || to == target }
    }

    let columns: [[Box]]
    let edges: [Edge]
    let unmatched: [ActionJob]

    init?(graph: ActionJobGraph?, jobs: [ActionJob]) {
        guard let graph, graph.jobs.contains(where: { !$0.needs.isEmpty }) else { return nil }

        // Assign a whole level at a time, including definitions still waiting for a run job.
        var remaining: [String: Int] = [:]
        var dependents: [String: [String]] = [:]
        var ready: [String] = []
        for job in graph.jobs {
            remaining[job.id] = job.needs.count
            if job.needs.isEmpty { ready.append(job.id) }
            for id in job.needs { dependents[id, default: []].append(job.id) }
        }
        var depth: [String: Int] = [:]
        var level = 0
        while !ready.isEmpty {
            let current = ready
            ready = []
            for id in current {
                depth[id] = level
                for next in dependents[id] ?? [] {
                    remaining[next, default: 0] -= 1
                    if remaining[next] == 0 { ready.append(next) }
                }
            }
            level += 1
        }
        guard depth.count == graph.jobs.count else { return nil }

        var byID = Dictionary(jobs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var matched: [String: [ActionJob]] = [:]
        for definition in graph.jobs {
            matched[definition.id] = definition.jobIDs?.sorted().compactMap { byID.removeValue(forKey: $0) }
        }
        guard matched.values.contains(where: { !$0.isEmpty }) else { return nil }

        func target(for id: String) -> Target {
            guard let group = matched[id] else { return .placeholder(id, .unmatched) }
            guard let first = group.first else { return .placeholder(id, .notStarted) }
            return group.count == 1 ? .job(first.id) : .matrix(id)
        }

        var columns = Array(repeating: [Box](), count: level)
        var edges: [Edge] = []
        for definition in graph.jobs {
            guard let column = depth[definition.id] else { return nil }
            let id = target(for: definition.id)
            let names = definition.needs.flatMap { id in
                guard let jobs = matched[id], !jobs.isEmpty else { return [id] }
                return jobs.map(\.name)
            }
            columns[column].append(Box(id: id, jobs: matched[definition.id] ?? [], needs: names))
            for need in definition.needs {
                edges.append(Edge(from: target(for: need), to: id))
            }
        }
        self.columns = columns
        self.edges = edges
        unmatched = byID.values.sorted { $0.id < $1.id }
    }

    func connected(to target: Target) -> Set<Target> {
        var result: Set<Target> = [target]
        for edge in edges where edge.touches(target) {
            result.insert(edge.from)
            result.insert(edge.to)
        }
        return result
    }
}
