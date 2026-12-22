import CoreGraphics
import Foundation

struct ActionJobLayout {
    enum Placeholder: Hashable {
        case notStarted, unmatched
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
        var name: String?
        var environment: String?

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

    struct Card: Identifiable {
        let id: String
        var rows: [Box]
        var port: Target { rows[0].id }
    }

    let columns: [[Card]]
    let edges: [Edge]
    let connections: [Edge]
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

        var columns = Array(repeating: [(definition: String, box: Box)](), count: level)
        var edges: [Edge] = []
        for definition in graph.jobs {
            guard let column = depth[definition.id] else { return nil }
            let id = target(for: definition.id)
            let names = definition.needs.flatMap { id in
                guard let jobs = matched[id], !jobs.isEmpty else { return [id] }
                return jobs.map(\.name)
            }
            let box = Box(id: id, jobs: matched[definition.id] ?? [], needs: names,
                          name: definition.name, environment: definition.environment)
            columns[column].append((definition.id, box))
            for need in definition.needs {
                edges.append(Edge(from: target(for: need), to: id))
            }
        }
        self.edges = edges
        let links = Self.visibleLinks(edges, in: columns.joined().map(\.box.id))
        self.columns = columns.map { column in
            var cards: [Card] = []
            var indices: [Links: Int] = [:]
            for (definition, box) in column {
                let key = links[box.id, default: Links()]
                if let index = indices[key] {
                    cards[index].rows.append(box)
                } else {
                    indices[key] = cards.count
                    cards.append(Card(id: definition, rows: [box]))
                }
            }
            return cards
        }
        // Parallel rows have the same neighbors, so their first rows share one pair of ports.
        let ports = Set(self.columns.joined().map(\.port))
        connections = edges.filter {
            ports.contains($0.from) && ports.contains($0.to) && links[$0.to]?.inputs.contains($0.from) == true
        }
        unmatched = byID.values.sorted { $0.id < $1.id }
    }

    private struct Links: Hashable {
        var inputs: Set<Target> = []
        var outputs: Set<Target> = []
    }

    // Omit a line only when another input already depends on its source.
    // Keyboard navigation and accessibility still use every declared dependency.
    private static func visibleLinks(_ edges: [Edge], in targets: [Target]) -> [Target: Links] {
        let outgoing = Dictionary(grouping: edges, by: \.from)
        var inputs: [Target: [(index: Int, branches: IndexSet)]] = [:]
        var links: [Target: Links] = [:]
        for (index, target) in targets.enumerated() {
            // Columns are in dependency order. Visiting the latest inputs first lets us
            // skip earlier inputs already covered by a path through a later one.
            var covered = IndexSet()
            let incoming = inputs.removeValue(forKey: target) ?? []
            for input in incoming.reversed() where !covered.contains(input.index) {
                let source = targets[input.index]
                links[target, default: Links()].inputs.insert(source)
                links[source, default: Links()].outputs.insert(target)
                if covered.isEmpty { covered = input.branches }
                else { covered.formUnion(input.branches) }
            }
            // Only a job with multiple outgoing edges can also reach a dependent indirectly.
            guard let dependents = outgoing[target] else { continue }
            if dependents.count > 1 { covered.insert(index) }
            for edge in dependents {
                inputs[edge.to, default: []].append((index, covered))
            }
        }
        return links
    }

    func port(for row: Target) -> Target {
        columns.joined().first { card in card.rows.contains { $0.id == row } }?.port ?? row
    }

    func connected(to target: Target) -> Set<Target> {
        var result: Set<Target> = [target]
        for edge in connections where edge.touches(target) {
            result.insert(edge.from)
            result.insert(edge.to)
        }
        return result
    }
}

extension ActionJobLayout {
    /// Card frames stay in graph coordinates. Only the viewport changes while navigating.
    struct Viewport {
        var frames: [Target: CGRect] = [:]
        var content: CGSize = .zero {
            didSet { keepGraphVisible() }
        }
        var width: CGFloat = 0 {
            didSet { keepGraphVisible() }
        }
        private var manualScale: CGFloat?
        private(set) var offset: CGSize = .zero

        // Leave the workflow heading and zoom controls outside the fitted graph.
        var height: CGFloat { min(600, max(200, content.height + 75)) }
        private var area: CGRect { CGRect(x: 24, y: 37, width: max(1, width - 48), height: height - 75) }

        var minimumScale: CGFloat {
            guard content.width > 0, content.height > 0 else { return 1 }
            return min(1, area.width / content.width, area.height / content.height)
        }

        var scale: CGFloat { max(minimumScale, manualScale ?? minimumScale) }
        var isFitted: Bool { manualScale == nil && offset == .zero }
        var origin: CGPoint {
            let top = manualScale == nil ? area.midY - content.height * scale / 2 : area.minY
            return CGPoint(x: area.minX + offset.width, y: top + offset.height)
        }

        private mutating func keepGraphVisible() {
            let bounds = CGRect(origin: origin, size: CGSize(width: content.width * scale, height: content.height * scale))
            if !area.intersects(bounds) { fit() }
        }

        mutating func fit() {
            manualScale = nil
            offset = .zero
        }

        mutating func zoom(to proposed: CGFloat, at point: CGPoint? = nil) {
            let next = min(1, max(minimumScale, proposed))
            guard next != scale else { return }
            // The pointer can be in the empty space below a fitted, wide workflow.
            let anchor = point ?? area.origin
            let x = min(content.width, max(0, (anchor.x - origin.x) / scale))
            let y = min(content.height, max(0, (anchor.y - origin.y) / scale))
            // Keep the current origin when leaving fit mode, even if another job later changes height.
            offset = CGSize(width: origin.x - area.minX + x * (scale - next),
                            height: origin.y - area.minY + y * (scale - next))
            if point == nil, content.height * next <= area.height {
                offset.height = (area.height - content.height * next) / 2
            }
            manualScale = next
            keepJobVisible(near: point == nil ? nil : CGPoint(x: x, y: y))
        }

        private var visibleArea: CGRect {
            area.offsetBy(dx: -origin.x, dy: -origin.y)
                .applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        }

        var hasVisibleJob: Bool {
            frames.values.contains(where: visibleArea.intersects)
        }

        mutating func keepJobVisible(near anchor: CGPoint?) {
            // Keep a job under the pointer anchored. In empty space, a sliver of a card isn't enough.
            let visible = visibleArea
            let point = anchor ?? CGPoint(x: visible.midX, y: visible.midY)
            for frame in frames.values {
                if visible.contains(CGPoint(x: frame.midX, y: frame.midY)) { return }
                if frame.contains(point) && visible.intersects(frame) { return }
            }
            func distance(_ rect: CGRect) -> CGFloat {
                hypot(rect.midX - point.x, rect.midY - point.y)
            }
            if let nearest = frames.values.min(by: { distance($0) < distance($1) }) { reveal(nearest) }
        }

        mutating func scroll(by delta: CGSize) {
            // Bound each axis independently. A flick can cross empty space between branches
            // without jumping to another row when the finger lifts and momentum begins.
            guard !frames.isEmpty else { return pan(by: delta) }
            var centers = CGRect.null
            for frame in frames.values {
                centers = centers.union(CGRect(x: frame.midX, y: frame.midY, width: 0, height: 0))
            }
            let visible = visibleArea
            func limit(_ amount: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
                amount < 0 ? max(amount, min(0, lower * scale)) : min(amount, max(0, upper * scale))
            }
            pan(by: CGSize(width: limit(delta.width, lower: visible.minX - centers.maxX, upper: visible.maxX - centers.minX),
                           height: limit(delta.height, lower: visible.minY - centers.maxY, upper: visible.maxY - centers.minY)))
        }

        mutating func pan(by delta: CGSize) {
            offset.width += delta.width
            offset.height += delta.height
        }

        mutating func reveal(_ frame: CGRect) {
            let rect = frame.applying(CGAffineTransform(scaleX: scale, y: scale))
                .offsetBy(dx: origin.x, dy: origin.y)
            func adjustment(_ lower: CGFloat, _ upper: CGFloat, in visible: ClosedRange<CGFloat>) -> CGFloat {
                if upper - lower > visible.upperBound - visible.lowerBound {
                    return (visible.lowerBound + visible.upperBound - lower - upper) / 2
                }
                return max(0, visible.lowerBound - lower) + min(0, visible.upperBound - upper)
            }
            pan(by: CGSize(width: adjustment(rect.minX, rect.maxX, in: area.minX...area.maxX),
                           height: adjustment(rect.minY, rect.maxY, in: area.minY...area.maxY)))
        }
    }
}
