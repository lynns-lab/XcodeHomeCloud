import Foundation
import ParameterStoreKit
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

enum SimulatorRuntimeRequest: Codable, Sendable {
    case list(available: Bool, xcode: String? = nil)
    case install(SimulatorRuntimeVersion, developerDirectory: String? = nil)
    case status(UUID)
    case installations
}

enum SimulatorRuntimeReply: Codable, Sendable {
    case list(RuntimeInventory)
    case installation(RuntimeInstallation)
    case installations([RuntimeInstallation])
}

struct RuntimeInventory: Codable, Sendable {
    let mac: String
    let xcode: String
    let developerDirectory: String
    let installed: [InstalledSimulatorRuntime]
    var available: [RuntimeDownload]?
    var catalogError: String?
    let installations: [RuntimeInstallation]
}

struct RuntimeDownload: Codable, Identifiable, Sendable {
    let release: SimulatorRuntimeVersion
    /// Smallest matching download. Xcode chooses the build and architecture at install time.
    let minimumBytes: Int64
    var id: SimulatorRuntimeVersion { release }
}

struct RuntimeInstallation: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let release: SimulatorRuntimeVersion
    let developerDirectory: String
    var finished = false
    var error: String?
    var progress: String?
}

/// The executing coordinator owns installations across client connections and sheet presentations.
@MainActor
final class SimulatorRuntimeManager {
    private final class Operation: Sendable {
        @MainActor var installation: RuntimeInstallation
        @MainActor init(installation: RuntimeInstallation) { self.installation = installation }
        let output = Mutex(Data())

        @MainActor var snapshot: RuntimeInstallation {
            var result = installation
            result.progress = output.withLock {
                String(decoding: $0, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
            }
            return result
        }
    }

    var activeCount: Int { active.count }
    private var active: [Operation] = []
    private var completed: [RuntimeInstallation] = []
    private var installations: [RuntimeInstallation] { completed + active.map(\.snapshot) }

    func answer(_ request: SimulatorRuntimeRequest, settings: HostSettingsModel) async throws -> SimulatorRuntimeReply {
        switch request {
        case .installations:
            return .installations(installations)
        case .status(let id):
            guard let installation = active.first(where: { $0.installation.id == id })?.snapshot ?? completed.first(where: { $0.id == id }) else {
                throw HostSettingsError("This runner has no record of installation \(id). Check its installed runtimes.")
            }
            return .installation(installation)
        case .install(let release, let expectedDirectory):
            guard try !settings.isUpdatingHost() else { throw HostAvailability.busy }
            let xcode = try await selectedXcode(settings)
            guard try !settings.isUpdatingHost() else { throw HostAvailability.busy }
            if let expectedDirectory, expectedDirectory != xcode.developerDirectory {
                throw HostSettingsError("The runner’s selected Xcode changed. Refresh its runtime list before installing.")
            }
            let tool = SimulatorTool(managingRuntimesAt: URL(filePath: xcode.developerDirectory))
            if let running = active.first(where: {
                $0.installation.release == release && $0.installation.developerDirectory == xcode.developerDirectory
            }) { return .installation(running.snapshot) }
            let installation = RuntimeInstallation(id: UUID(), release: release, developerDirectory: xcode.developerDirectory)
            let operation = Operation(installation: installation)
            active.append(operation)
            Task {
                do {
                    try await tool.install(release) { data in
                        operation.output.withLock { bytes in
                            bytes.append(data)
                            bytes = bytes.suffix(2048)
                        }
                    }
                } catch { operation.installation.error = error.localizedDescription }
                operation.installation.finished = true
                active.removeAll { $0 === operation }
                completed.append(operation.installation)
                if completed.count > 32 { completed.removeFirst() }
            }
            return .installation(installation)
        case .list(let available, let application):
            let xcode: RunnerEnvironment.Xcode
            if let application {
                guard let selected = settings.installedXcodes.first(where: { $0.applicationPath == application }) else {
                    throw HostSettingsError("Choose an installed Xcode app on the runner.")
                }
                xcode = .init(developerDirectory: selected.developerDirectory.path, version: selected.version, runtimes: [])
            } else {
                xcode = try await selectedXcode(settings)
            }
            let tool = SimulatorTool(managingRuntimesAt: URL(filePath: xcode.developerDirectory))
            let initialOperations = installations
            let installed = try await tool.installedRuntimes()
            var report = RuntimeInventory(mac: settings.management.name, xcode: xcode.version, developerDirectory: xcode.developerDirectory,
                                          installed: installed, installations: initialOperations)
            if available {
                do { report.available = try await RuntimeDownload.catalog(xcodeVersion: xcode.version) }
                catch { report.catalogError = error.localizedDescription }
            }
            return .list(report)
        }
    }

    private func selectedXcode(_ settings: HostSettingsModel) async throws -> RunnerEnvironment.Xcode {
        let jobXcode = try settings.optionsForJobs().values(for: .environment)["DEVELOPER_DIR"]
        guard let xcode = try await RunnerEnvironment.selectedXcode(for: settings.installation, jobXcode: jobXcode, includeRuntimes: false) else {
            throw HostSettingsError("Could not open the runner’s selected Xcode.")
        }
        return xcode
    }
}

extension RuntimeDownload {
    @concurrent static func catalog(xcodeVersion: String) async throws -> [Self] {
        let url = URL(string: "https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw HostSettingsError("Apple’s runtime catalog returned HTTP \(http.statusCode).")
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        var arm64: Int32 = 0
        var size = MemoryLayout.size(ofValue: arm64)
        let architecture = sysctlbyname("hw.optional.arm64", &arm64, &size, nil, 0) == 0 && arm64 != 0 ? "arm64" : "x86_64"
        #endif
        return try decodeCatalog(data, macOS: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                                 xcode: xcodeVersion, architecture: architecture)
    }

    static func decodeCatalog(_ data: Data, macOS: String, xcode: String, architecture: String) throws -> [Self] {
        struct Requirements: Decodable {
            let minHostVersion, maxHostVersion, minXcodeVersion, maxXcodeVersion: String?
            let excludedHostArchitectures: [String]?

            func allows(_ version: String, minimum: String?, maximum: String?) -> Bool {
                func components(_ value: String) -> [Int] {
                    var parts = value.split(separator: ".").compactMap { Int($0) }
                    while parts.last == 0 { parts.removeLast() }
                    return parts
                }
                let value = components(version)
                if let minimum, value.lexicographicallyPrecedes(components(minimum)) { return false }
                if let maximum, components(maximum).lexicographicallyPrecedes(value) { return false }
                return true
            }
        }
        struct Index: Decodable {
            struct Entry: Decodable {
                struct OS: Decodable { let version: String }
                let category, platform: String
                let simulatorVersion: OS?
                let fileSize: Int64
                let architectures: [String]?
                let hostRequirements: Requirements?
            }
            let downloadables: [Entry]
        }
        var sizes: [SimulatorRuntimeVersion: Int64] = [:]
        for entry in try PropertyListDecoder().decode(Index.self, from: data).downloadables {
            guard entry.category == "simulator", let os = entry.simulatorVersion,
                  let platform = SimulatorRuntimeVersion.Platform(catalogIdentifier: entry.platform),
                  platform != .visionOS || architecture == "arm64",
                  entry.architectures?.contains(architecture) != false else { continue }
            if let req = entry.hostRequirements {
                guard req.excludedHostArchitectures?.contains(architecture) != true,
                      req.allows(macOS, minimum: req.minHostVersion, maximum: req.maxHostVersion),
                      req.allows(xcode, minimum: req.minXcodeVersion, maximum: req.maxXcodeVersion) else { continue }
            }
            let release = SimulatorRuntimeVersion(platform: platform, version: os.version)
            sizes[release] = min(sizes[release] ?? entry.fileSize, entry.fileSize)
        }
        return sizes.map { Self(release: $0.key, minimumBytes: $0.value) }.sorted {
            if $0.release.platform != $1.release.platform { return $0.release.platform.rawValue < $1.release.platform.rawValue }
            return $0.release.version.compare($1.release.version, options: .numeric) == .orderedDescending
        }
    }
}

extension HostLinkReply {
    func runtimeReply() throws -> SimulatorRuntimeReply {
        switch self {
        case .simulatorRuntimes(let reply): return reply
        case .refused(let reason): throw HostLinkError.refused(reason)
        default: throw HostLinkError.unexpectedReply
        }
    }
}

extension HostSettingsModel {
    func answerRuntimes(_ request: SimulatorRuntimeRequest, mac: HostPairing.ID?) async -> HostLinkReply {
        do {
            if let mac { return .simulatorRuntimes(try await managedMacs.runtimes(request, on: mac)) }
            return .simulatorRuntimes(try await simulatorRuntimes.answer(request, settings: self))
        } catch { return .refused(error.localizedDescription) }
    }
}
