import Foundation

/// Only successful executions are kept. The key identifies comparable work across submissions.
@MainActor
final class JobDurations {
    enum Job: Codable, Hashable, Sendable {
        case direct(repository: String, directory: String, action: String, options: [String])
    }

    struct Sample: Codable, Sendable {
        let job: Job
        let mac: UUID
        let startedAt: Date
        let exitedAt: Date
    }

    struct Estimates {
        var seconds: [UUID: TimeInterval] = [:]
        var ratios: [UUID: Double] = [:]

        func ordered(_ runners: [PairedMac?], manager: UUID) -> [PairedMac?] {
            let times = seconds.isEmpty ? ratios : seconds
            let fastest = runners.compactMap { times[$0?.id ?? manager] }.min() ?? 0
            // Preserve the rotation among ties, including Macs with no basis for comparison.
            return runners.enumerated().sorted {
                (times[$0.element?.id ?? manager] ?? fastest, $0.offset) < (times[$1.element?.id ?? manager] ?? fastest, $1.offset)
            }.map(\.element)
        }
    }

    private let file: URL
    private var samples: [Job: [UUID: [Sample]]] = [:]
    private var readError: String?
    private var write: Task<String?, Never>?

    init(root: URL) {
        file = root.appending(path: "JobDurations.json")
        do {
            for sample in try JSONDecoder().decode([Sample].self, from: Data(contentsOf: file)) {
                insert(sample)
            }
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            readError = "The manager could not load job durations. New measurements will be available only until XcodeHomeRunner restarts."
        }
    }

    func warning() async -> String? {
        let warning = await write?.value
        return readError ?? warning
    }

    private func insert(_ sample: Sample) {
        var latest = samples[sample.job]?[sample.mac] ?? []
        latest.insert(sample, at: latest.firstIndex { $0.exitedAt <= sample.exitedAt } ?? latest.endIndex)
        samples[sample.job, default: [:]][sample.mac] = Array(latest.prefix(5))
    }

    /// An older measurement may predate an OS, Xcode or cache change on that Mac. A month still keeps a monthly job measured.
    private func discardOldSamples(at now: Date) {
        let cutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)
        samples = samples.compactMapValues { macs in
            let recent = macs.mapValues { $0.filter { $0.exitedAt >= cutoff } }.filter { !$0.value.isEmpty }
            return recent.isEmpty ? nil : recent
        }
    }

    func record(_ sample: Sample) {
        insert(sample)
        discardOldSamples(at: .now)
        guard readError == nil else { return }
        let previous = write
        write = Task.detached { [file, samples] in
            _ = await previous?.value
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                let records = samples.values.flatMap { $0.values.joined() }
                try JSONEncoder().encode(records).write(to: file, options: .atomic)
                return nil
            } catch {
                return "Could not save job durations. Check disk space and permissions on the manager."
            }
        }
    }

    func estimates(for job: Job? = nil, at now: Date = .now) -> Estimates {
        discardOldSamples(at: now)
        let durations = samples.mapValues { macs in
            macs.compactMapValues { runs in
                Self.median(runs.map { $0.exitedAt.timeIntervalSince($0.startedAt) }.filter { $0 > 0 })
            }
        }
        var comparisons: [UUID: Int] = [:]
        for times in durations.values where times.count > 1 {
            for id in times.keys { comparisons[id, default: 0] += 1 }
        }
        var estimates = Estimates(seconds: job.flatMap { durations[$0] } ?? [:])
        // Break ties independently of the runner rotation so retries use the same reference Mac.
        guard let reference = comparisons.max(by: {
            ($0.value, $0.key.uuidString) < ($1.value, $1.key.uuidString)
        })?.key else { return estimates }
        var ratios: [UUID: [Double]] = [:]
        for times in durations.values {
            guard let base = times[reference] else { continue }
            for (id, duration) in times { ratios[id, default: []].append(duration / base) }
        }
        estimates.ratios = ratios.compactMapValues(Self.median)
        let normalized = estimates.seconds.compactMap { id, seconds in
            estimates.ratios[id].map { seconds / $0 }
        }
        if let base = Self.median(normalized) {
            for (id, ratio) in estimates.ratios where estimates.seconds[id] == nil {
                estimates.seconds[id] = base * ratio
            }
        }
        return estimates
    }

    private nonisolated static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
