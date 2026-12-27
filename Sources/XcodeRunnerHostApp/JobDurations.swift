import Foundation

/// Only successful executions are kept. The key identifies comparable work across submissions.
@MainActor
final class JobDurations {
    enum GitHubRoute: String, Codable, Sendable {
        case runner, publicVM
    }

    enum Job: Codable, Hashable, Sendable {
        case direct(repository: String, directory: String, action: String, options: [String])
        case github(route: GitHubRoute, repository: Int, workflow: String, name: String)
    }

    struct Sample: Codable, Equatable, Sendable {
        let job: Job
        let mac: UUID
        let startedAt: Date
        let exitedAt: Date
    }

    struct Estimates {
        var seconds: [UUID: TimeInterval] = [:]
        var ratios: [UUID: Double] = [:]
        var sampleCounts: [UUID: Int] = [:]
        var comparisons: [UUID: Int] = [:]

        var times: [UUID: TimeInterval] { seconds.isEmpty ? ratios : seconds }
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
            readError = "The coordinator could not load job durations. New measurements will be available only until XcodeHomeRunner restarts."
        }
    }

    func warning() async -> String? {
        let warning = await write?.value
        return readError ?? warning
    }

    private static let sampleLimit = 5

    @discardableResult private func insert(_ sample: Sample) -> Bool {
        var latest = samples[sample.job]?[sample.mac] ?? []
        let index = latest.firstIndex { $0.exitedAt <= sample.exitedAt } ?? latest.endIndex
        guard index < Self.sampleLimit, !latest.contains(sample) else { return false }
        latest.insert(sample, at: index)
        samples[sample.job, default: [:]][sample.mac] = Array(latest.prefix(Self.sampleLimit))
        return true
    }

    /// An older measurement may predate an OS, Xcode or cache change on that Mac. A month still keeps a monthly job measured.
    static func cutoff(at now: Date) -> Date {
        now.addingTimeInterval(-30 * 24 * 60 * 60)
    }

    private func discardOldSamples(at now: Date) {
        let cutoff = Self.cutoff(at: now)
        samples = samples.compactMapValues { macs in
            let recent = macs.mapValues { $0.filter { $0.exitedAt >= cutoff } }.filter { !$0.value.isEmpty }
            return recent.isEmpty ? nil : recent
        }
    }

    func record(_ sample: Sample) {
        record([sample])
    }

    func record(_ measurements: [Sample], removing ambiguous: [Sample] = []) {
        var changed = false
        for sample in ambiguous {
            if let index = samples[sample.job]?[sample.mac]?.firstIndex(of: sample) {
                samples[sample.job]?[sample.mac]?.remove(at: index)
                changed = true
            }
        }
        for sample in measurements {
            if insert(sample) { changed = true }
        }
        guard changed else { return }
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
                return "Could not save job durations. Check disk space and permissions on the coordinator."
            }
        }
    }

    func estimates(for job: Job? = nil, route: GitHubRoute? = nil, at now: Date = .now) -> Estimates {
        discardOldSamples(at: now)
        let comparable = route.map { route in
            samples.filter { key, _ in
                if case .github(let kind, _, _, _) = key { return kind == route }
                return false
            }
        } ?? samples
        let durations = comparable.mapValues { macs in
            macs.compactMapValues { runs in
                Self.median(runs.map { $0.exitedAt.timeIntervalSince($0.startedAt) }.filter { $0 > 0 })
            }
        }
        var comparisons: [UUID: Int] = [:]
        for times in durations.values where times.count > 1 {
            for id in times.keys { comparisons[id, default: 0] += 1 }
        }
        var estimates = Estimates(seconds: job.flatMap { durations[$0] } ?? [:])
        if let job {
            estimates.sampleCounts = samples[job]?.mapValues { $0.count { $0.exitedAt > $0.startedAt } } ?? [:]
        }
        // Break ties independently of the runner rotation so retries use the same reference Mac.
        guard let reference = comparisons.max(by: {
            ($0.value, $0.key.uuidString) < ($1.value, $1.key.uuidString)
        })?.key else { return estimates }
        var ratios: [UUID: [Double]] = [:]
        for (key, times) in durations {
            guard let base = times[reference] else { continue }
            for (id, duration) in times {
                ratios[id, default: []].append(duration / base)
                if job == nil, let runs = comparable[key]?[id] {
                    estimates.sampleCounts[id, default: 0] += runs.count { $0.exitedAt > $0.startedAt }
                }
            }
        }
        estimates.ratios = ratios.compactMapValues(Self.median)
        estimates.comparisons = ratios.mapValues(\.count)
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

/// Rank only the candidates offered by the caller. Admission and retry decisions stay with each queue.
struct RunnerRanking {
    let rotation: [UUID]
    let estimates: JobDurations.Estimates
    let jobsPerMac: [UUID: Int]
    let fallback: Double

    init(_ rotation: [UUID], estimates: JobDurations.Estimates, jobsPerMac: [UUID: Int]) {
        self.rotation = rotation
        self.estimates = estimates
        self.jobsPerMac = jobsPerMac
        // An unmeasured Mac stays in the rotation. With no measurements, compare the job counts alone.
        fallback = rotation.compactMap { estimates.times[$0] }.min() ?? 1
    }

    func cost(_ mac: UUID) -> Double {
        (estimates.times[mac] ?? fallback) * Double(1 + jobsPerMac[mac, default: 0])
    }

    var orderedIndices: [Int] {
        rotation.indices.sorted { cost(rotation[$0]) < cost(rotation[$1]) }
    }
}
