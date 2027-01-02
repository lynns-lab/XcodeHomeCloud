import Darwin
import Foundation
import IOKit

enum RunnerMacFamily: String, CaseIterable {
    case macBook = "MacBook"
    case macMini = "Mac mini"
    case macStudio = "Mac Studio"
    case macPro = "Mac Pro"
    case iMac = "iMac"

    // Recent model identifiers omit the family. Older Macs encode it in the model.
    static let current = read("product-name", at: "IODeviceTree:/product") ?? read("model", at: "IODeviceTree:/")

    private static func read(_ key: String, at path: String) -> Self? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        guard let data = IORegistryEntryCreateCFProperty(entry, key as CFString, nil, 0)?.takeRetainedValue() as? Data else { return nil }
        return Self(productName: String(decoding: data.prefix { $0 != 0 }, as: UTF8.self))
    }

    init?(productName: String) {
        let name = productName.replacingOccurrences(of: " ", with: "")
        guard let family = Self.allCases.first(where: {
            name.hasPrefix($0.rawValue.replacingOccurrences(of: " ", with: ""))
        }) else { return nil }
        self = family
    }
}

/// A mounted external volume on the runner. APFS volumes may share free space, so each reports its own capacity.
struct RunnerVolume: Codable, Equatable, Identifiable, Sendable {
    let mountPoint: URL
    let name: String
    let totalBytes: Int64?
    let availableBytes: Int64?
    let containsJobStorage: Bool

    var id: URL { mountPoint }

    @concurrent static func mountedExternalVolumes(storageDirectory: URL?) async -> [Self]? {
        let properties: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsInternalKey]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]
        ) else { return nil }
        let storageVolume = try? storageDirectory?.resourceValues(forKeys: [.volumeURLKey]).volume
        return urls.compactMap { url -> Self? in
            guard let location = try? url.resourceValues(forKeys: properties),
                  location.volumeIsLocal == true, location.volumeIsInternal == false else { return nil }
            let values = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey])
            return Self(
                mountPoint: url, name: values?.volumeLocalizedName ?? url.lastPathComponent,
                totalBytes: values?.volumeTotalCapacity.map(Int64.init),
                availableBytes: values?.volumeAvailableCapacity.map(Int64.init),
                containsJobStorage: url == storageVolume
            )
        }.sorted { $0.mountPoint.path < $1.mountPoint.path }
    }
}

/// Only the Mac reading the disk knows how long a filesystem call has been stalled.
struct RunnerStorageSample: Sendable {
    static let lowSpaceBytes: Int64 = 16_000_000_000
    static let interval = Duration.seconds(15)
    let startedAt: ContinuousClock.Instant
    let freeBytes: Int64
    let volumeUUID: String?
    var totalBytes: Int64?

    var recent: Self? {
        startedAt.duration(to: .now) < Self.interval * 2 ? self : nil
    }

    @concurrent static func read(in folder: URL) async -> Self? {
        let start = ContinuousClock.now
        var folder = folder
        folder.removeAllCachedResourceValues()
        guard let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey, .volumeUUIDStringKey]),
              let bytes = values.volumeAvailableCapacity else { return nil }
        return Self(startedAt: start, freeBytes: Int64(bytes), volumeUUID: values.volumeUUIDString,
                    totalBytes: values.volumeTotalCapacity.map(Int64.init))
    }
}

/// One sample from the runner. CPU fractions include all its processors.
struct RunnerMetricSample: Codable, Equatable, Sendable {
    struct CPU: Codable, Equatable, Sendable {
        let user: Double
        let system: Double
    }

    struct Memory: Codable, Equatable, Sendable {
        let load: Double
        let pressure: Int32
    }

    struct SampleClock: Codable, Equatable, Sendable {
        let session: UUID
        let elapsed: TimeInterval
    }

    let time: Date
    let clock: SampleClock?
    var plotTime: TimeInterval { clock?.elapsed ?? time.timeIntervalSinceReferenceDate }
    let cpu: CPU?
    let memory: Memory?
}

struct RunnerMetricHistory {
    static let duration: TimeInterval = 120
    private(set) var samples: [RunnerMetricSample] = []

    func samples(after clock: RunnerMetricSample.SampleClock?) -> [RunnerMetricSample] {
        guard let clock, samples.last?.clock?.session == clock.session else { return samples }
        return Array(samples.drop { $0.plotTime <= clock.elapsed })
    }

    mutating func append(_ sample: RunnerMetricSample) {
        if let last = samples.last {
            if last.clock?.session != sample.clock?.session { samples.removeAll() }
            else if sample.plotTime <= last.plotTime { return }
        }
        samples.removeAll { sample.plotTime - $0.plotTime > Self.duration }
        samples.append(sample)
    }
}

struct RunnerMetricSampler {
    static let interval = Duration.seconds(1)
    private let session = UUID()
    private let start = ContinuousClock.now
    private var previousCPU: host_cpu_load_info_data_t?

    mutating func sample() -> RunnerMetricSample {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var ticks = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: ticks) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &ticks) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        var cpu: RunnerMetricSample.CPU?
        if status == KERN_SUCCESS {
            if let previousCPU {
                let now = ticks.cpu_ticks
                let before = previousCPU.cpu_ticks
                let user = Double(now.0 &- before.0) + Double(now.3 &- before.3)
                let system = Double(now.1 &- before.1)
                let total = user + system + Double(now.2 &- before.2)
                if total > 0 { cpu = .init(user: user / total, system: system / total) }
            }
            previousCPU = ticks
        } else {
            previousCPU = nil
        }

        // Activity Monitor plots the inverse kernel memory-status level. The VM pressure level selects the color.
        var memory: RunnerMetricSample.Memory?
        if let free = Self.kernelValue("kern.memorystatus_level"), (0...100).contains(free),
           let pressure = Self.kernelValue("kern.memorystatus_vm_pressure_level") {
            memory = .init(load: Double(100 - free) / 100, pressure: pressure)
        }
        let elapsed = start.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        return RunnerMetricSample(time: .now, clock: .init(session: session, elapsed: seconds), cpu: cpu, memory: memory)
    }

    private static func kernelValue(_ name: String) -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout.size(ofValue: value)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout.size(ofValue: value) else { return nil }
        return value
    }
}
