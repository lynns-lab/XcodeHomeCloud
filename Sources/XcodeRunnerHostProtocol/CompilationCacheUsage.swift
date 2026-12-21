import Foundation

/// Xcode's compilation cache totals. Only tasks that Xcode counts as cacheable contribute to the denominator.
package struct CompilationCacheUsage: Codable, Equatable, Sendable {
    package let hits: Int
    package let cacheableTasks: Int

    package var percent: String {
        (Double(hits) / Double(cacheableTasks)).formatted(.percent.precision(.fractionLength(0)))
    }

    package var summary: String { "\(percent) (\(hits)/\(cacheableTasks))" }

    package init?(hits: Int, cacheableTasks: Int) {
        guard cacheableTasks > 0, hits >= 0, hits <= cacheableTasks else { return nil }
        self.hits = hits
        self.cacheableTasks = cacheableTasks
    }

    package static func total(_ values: [Self]) -> Self? {
        var hits = 0
        var tasks = 0
        for value in values {
            guard value.hits >= 0, value.hits <= value.cacheableTasks, tasks <= Int.max - value.cacheableTasks else { return nil }
            tasks += value.cacheableTasks
            hits += value.hits
        }
        return Self(hits: hits, cacheableTasks: tasks)
    }
}

/// Reads complete Xcode summaries even when the subprocess splits one across buffers.
/// Individual compiler remarks and "Cache hit" lines describe the same tasks and must not be counted again.
package struct CompilationCacheNotes {
    private let timestamps: Bool

    package init(githubTimestamps: Bool = false) {
        timestamps = githubTimestamps
    }
    private var partial = Data()
    private var observations: [CompilationCacheUsage] = []

    package mutating func append(_ data: Data) {
        var remaining = data[...]
        while !remaining.isEmpty {
            let end = remaining.firstIndex(of: 10) ?? remaining.endIndex
            // Keep only a short prefix of long build commands. A summary contains just three numbers.
            partial.append(remaining[..<end].prefix(128 - partial.count))
            if end == remaining.endIndex { return }
            finishLine()
            remaining = remaining[remaining.index(after: end)...]
        }
    }

    package mutating func finish() -> CompilationCacheUsage? {
        finishLine()
        return CompilationCacheUsage.total(observations)
    }

    private mutating func finishLine() {
        defer { partial.removeAll(keepingCapacity: true) }
        guard partial.count < 128 else { return }
        var body = partial[...]
        if timestamps {
            guard let separator = body.firstIndex(of: 32), body[..<separator].last == 90 else { return }
            body = body[body.index(after: separator)...]
        }
        guard body.starts(with: "note: ".utf8) else { return }
        let line = String(decoding: body, as: UTF8.self)
        guard let match = line.wholeMatch(of: /note: ([0-9]+) hits? \/ ([0-9]+) cacheable tasks? \([0-9]+%\)\r?/),
              let hits = Int(match.1), let tasks = Int(match.2),
              let usage = CompilationCacheUsage(hits: hits, cacheableTasks: tasks) else { return }
        observations.append(usage)
    }
}
