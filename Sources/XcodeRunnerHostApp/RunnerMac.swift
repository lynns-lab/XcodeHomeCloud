import Darwin
import Foundation
import NeoSimulatorDeviceIO
import Subprocess
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

enum XcodeStorageAccess: Equatable, Sendable {
    case unknown
    case readable(storage: URL, developer: URL)
    case denied(volume: String)

    var deniedVolume: String? {
        if case .denied(let volume) = self { volume } else { nil }
    }

    func allowsGitHubJobs(_ workload: RunnerWorkload) -> Bool {
        workload != .macOS || deniedVolume == nil
    }

    static let instructions = """
        In System Settings → Privacy & Security → Files and Folders, turn on Removable Volumes for Xcode. \
        If Xcode isn’t listed, add it to Full Disk Access.
        """

    static func warning(volume: String?, pool: HostExecutionPool.Status?, duringSetup: Bool = false) -> String? {
        guard let volume, duringSetup || (pool?.configuration.macOSJobs ?? 0) > 0 else { return nil }
        return "Xcode can’t read “\(volume)”. Until you allow access, this Mac won’t take macOS jobs from GitHub or run macOS tests."
    }

    typealias Run = @Sendable (_ lipo: URL, _ file: URL, _ disclaim: Bool) async throws -> Subprocess.TerminationStatus

    @concurrent
    func checking(_ storage: HostInstallation.Storage, selection: URL?, run: Run) async -> Self {
        do {
            guard let developer = try await XcodeInstallationInspector().selectedDeveloperDirectory(
                selection: selection?.path(percentEncoded: false)
            ) else { return .unknown }
            let readable = Self.readable(storage: storage.directory, developer: developer)
            if self == readable { return self }
            try await RemoteOperations.requireStorage(storage)
            let lipo = developer.appending(path: "Toolchains/XcodeDefault.xctoolchain/usr/bin/lipo")
            // A fresh installation has no test bundle yet. Use a small Mach-O as data, without execute permissions.
            let file = storage.buildDirectory.appending(component: ".xcode-access-\(UUID().uuidString)")
            try Data(contentsOf: URL(filePath: "/usr/bin/true")).write(to: file, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: file) }
            guard try await run(lipo, file, false) == .exited(0),
                  case .exited(let status) = try await run(lipo, file, true),
                  !Task.isCancelled else { return .unknown }
            if status == 0 { return readable }
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .volumeLocalizedNameKey])
            guard values.isRegularFile == true else { return .unknown }
            return .denied(volume: values.volumeLocalizedName ?? storage.directory.path)
        } catch {
            return .unknown
        }
    }

    static func runLipo(_ lipo: URL, file: URL, disclaim: Bool) async throws -> Subprocess.TerminationStatus {
        var options = Subprocess.PlatformOptions()
        if disclaim {
            // macOS attributes xctest to Xcode. A normal child would inherit the runner's access instead.
            options.preSpawnProcessConfigurator = { attributes, _ in
                typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, CInt) -> CInt
                let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT in dlfcn.h
                guard let symbol = dlsym(defaultHandle, "responsibility_spawnattrs_setdisclaim") else {
                    throw POSIXError(.ENOSYS)
                }
                let code = unsafeBitCast(symbol, to: Disclaim.self)(&attributes, 1)
                if code != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            }
        }
        return try await Subprocess.run(.path(.init(lipo.path(percentEncoded: false))),
            arguments: ["-archs", file.path(percentEncoded: false)], platformOptions: options,
            output: .discarded, error: .discarded
        ).terminationStatus
    }
}

/// Version labels describe the software on the executing Mac.
enum RunnerEnvironment {
    final class Detection: Sendable {
        let labels: [String]
        let developerDirectory: String?
        let runtimeError: String?

        init(labels: [String], developerDirectory: String? = nil, runtimeError: String? = nil) {
            self.labels = labels
            self.developerDirectory = developerDirectory
            self.runtimeError = runtimeError
        }

        func changesRouting(since initial: Detection?, directory: String?, registered: Set<String>, advertised: Set<String>) -> Bool {
            // The manager updates the registration separately when it changes the selected Xcode.
            guard self !== initial, directory == nil || directory == developerDirectory else { return false }
            return registered.intersection(labels) != advertised
        }
    }

    struct Xcode {
        let developerDirectory: String
        let version: String
        let runtimes: [Runtime]
        var runtimeError: String?

        var routingLabels: Set<String> {
            RunnerEnvironment.labels(macOS: ProcessInfo.processInfo.operatingSystemVersion,
                selected: version, installed: [], runtimes: runtimes).filter(RunnerEnvironment.requiresSelectedXcode)
        }
    }

    struct Runtime: Sendable {
        let identifier: String
        let version: String
        let isAvailable: Bool
    }

    static let simulators = ["ios-simulator", "watchos-simulator", "tvos-simulator", "visionos-simulator"]
    static func isSimulatorLabel(_ label: String) -> Bool {
        label.hasPrefix("com.apple.coresimulator.simruntime.") || simulators.contains { isVersion(label, of: $0) }
    }

    static func isVersionLabel(_ label: String) -> Bool {
        requiresSelectedXcode(label) || isVersion(label, of: "macos") || isVersion(label, of: "xcode-installed")
    }

    static func requiresSelectedXcode(_ label: String) -> Bool {
        isVersion(label, of: "xcode") || isSimulatorLabel(label)
    }

    private static func isVersion(_ label: String, of prefix: String) -> Bool {
        guard label.hasPrefix(prefix + "-") else { return false }
        let version = label.dropFirst(prefix.count + 1)
        return !version.isEmpty && version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { Int($0) != nil }
    }

    static func labels(macOS: OperatingSystemVersion, selected: String?, installed: [String], runtimes: [Runtime]) -> Set<String> {
        var labels: Set<String> = []
        func add(_ prefix: String, _ version: String) {
            let components = version.split(separator: ".")
            guard !components.isEmpty, components.allSatisfy({ UInt($0) != nil }) else { return }
            for length in 1...components.count {
                labels.insert(prefix + "-" + components.prefix(length).joined(separator: "."))
            }
        }
        add("macos", "\(macOS.majorVersion).\(macOS.minorVersion).\(macOS.patchVersion)")
        for version in installed { add("xcode-installed", version) }
        if let selected {
            add("xcode", selected)
            add("xcode-installed", selected)
        }
        let platforms = ["iOS": "ios-simulator", "tvOS": "tvos-simulator", "watchOS": "watchos-simulator",
                         "xrOS": "visionos-simulator", "visionOS": "visionos-simulator"]
        let prefix = "com.apple.CoreSimulator.SimRuntime."
        for runtime in runtimes where runtime.isAvailable && runtime.identifier.hasPrefix(prefix) {
            let name = runtime.identifier.dropFirst(prefix.count).prefix { $0 != "-" }
            if let platform = platforms[String(name)] {
                add(platform, runtime.version)
                labels.insert(runtime.identifier.lowercased())
            }
        }
        return labels
    }

    static func detect(_ installation: HostInstallation, jobXcode: String? = nil) async throws -> Detection {
        let xcode = try await selectedXcode(for: installation, jobXcode: jobXcode, includeRuntimes: true)
        let installed = InstalledXcode.installed().map(\.version)
        return Detection(labels: labels(macOS: ProcessInfo.processInfo.operatingSystemVersion,
            selected: xcode?.version, installed: installed, runtimes: xcode?.runtimes ?? []).sorted(),
            developerDirectory: xcode?.developerDirectory, runtimeError: xcode?.runtimeError)
    }

    static func selectedXcode(for installation: HostInstallation, jobXcode: String?, includeRuntimes: Bool) async throws -> Xcode? {
        let selection = try jobXcode ?? installation.developerDirectory()?.path(percentEncoded: false)
        return try await selectedXcode(selection: selection, includeRuntimes: includeRuntimes)
    }

    static func selectedXcode(selection: String?, includeRuntimes: Bool) async throws -> Xcode? {
        guard let directory = try await XcodeInstallationInspector().selectedDeveloperDirectory(selection: selection) else { return nil }
        return try await probeXcode(in: directory.path, includeRuntimes: includeRuntimes)
    }

    static func probeXcode(in directory: String, includeRuntimes: Bool) async throws -> Xcode? {
        guard let version = try await XcodeInstallationInspector().version(in: URL(filePath: directory)) else { return nil }
        var runtimes: [Runtime] = []
        var runtimeError: String?
        if includeRuntimes {
            do {
                let interface = try await CoreSimulatorInterface.load()
                runtimes = try await interface.availableRuntimes(in: directory).map {
                    Runtime(identifier: $0.identifier, version: $0.version, isAvailable: true)
                }
            } catch {
                // Simulator discovery can fail independently of Xcode's native macOS support.
                try Task.checkCancellation()
                runtimeError = "Could not read Simulator runtimes: \(error.localizedDescription)"
            }
        }
        return Xcode(developerDirectory: directory, version: version, runtimes: runtimes, runtimeError: runtimeError)
    }
}

/// The Mac whose runner folders a provisioner reads and changes: this Mac, or a managed runner.
protocol RunnerMac: Sendable {
    /// The network name used for new GitHub runner registrations.
    func hostName() async throws -> String
    func runners() async throws -> RunnerInventory
    /// Downloads the official runner archive to the Mac, or reuses a verified earlier download.
    ///
    /// - Returns: The archive's location on the Mac.
    func prepareArchive(_ download: GitHubRunnerDownload) async throws -> URL
    func install(_ request: RunnerProvisioner.InstallationRequest) async throws
    func markUnregistering(_ runner: String, from repositoryID: Int) async throws -> Bool
    func configureJobRunner(_ runner: String, repositoryID: Int, labels: [String], developerDirectory: String?) async throws
    func didRetireScaleSet(_ name: String, in runner: String) async throws
    func retainRegistration(_ runner: String) async throws
    func markRemoved(_ runner: String) async throws
    /// Records the labels of the Mac's lists that its runners have, after the manager put them on the runners.
    func markLabelsApplied(_ labels: [String]) async throws
}

/// Owned by the runner. Admission and the decision to remove a registration run on the same actor.
@MainActor final class GitHubJobReservations {
    private var runners: Set<String> = []

    nonisolated init() {}

    func contains(_ directory: URL) -> Bool { runners.contains(directory.lastPathComponent) }
    func begin(_ directory: RunnerDirectory, installation: HostInstallation) throws {
        guard !installation.isPaused(), try directory.isHosted(), try !directory.isRemoved(),
              try directory.unregisteringRepository() == nil else { throw CancellationError() }
        runners.insert(directory.name)
    }
    func finish(_ directory: URL) { runners.remove(directory.lastPathComponent) }
}

/// A Mac's runner folders, read at once so that a Mac can send them to its manager.
struct RunnerInventory: Codable, Sendable {
    /// An entry in the runners root whose type could not be read.
    struct UnreadableEntry: Codable, Sendable {
        let registrationFile: String
        let reason: String
    }

    let folders: [RunnerFolder]
    let unreadable: [UnreadableEntry]
    /// Every entry name in the runners root, so that a new runner does not take one.
    let entryNames: Set<String>
    /// The labels that the Mac's runners get besides `xcode-runnerkit`.
    let labels: [String]
    /// The labels of the Mac's earlier lists that its runners can still have.
    let appliedLabels: [String]
    /// Absent on Macs that only admit jobs to their original execution pool.
    var additionalCapacity: [String: Int]? = nil
    var environmentLabels: [String]? = nil
    var environmentError: String? = nil
    var developerDirectory: String? = nil

    func folder(named name: String) -> RunnerFolder? { folders.first { $0.name == name } }
}

/// A runner folder's markers and registration settings. Each accessor throws the error that reading its file threw,
/// as `RunnerDirectory` does.
struct RunnerFolder: Codable, Sendable {
    /// The registration fields that the provisioner uses. Other fields stay unchecked.
    struct Registration: Codable, Sendable {
        let agentId: Int
        let agentName: String?
        let gitHubUrl: String?
        let serverUrl: String?

        var repositoryFullName: String? {
            guard let value = gitHubUrl ?? serverUrl, let url = URL(string: value),
                  url.host()?.lowercased() == "github.com" else { return nil }
            let name = url.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return name.split(separator: "/").count == 2 ? name : nil
        }
    }

    /// A file's contents, or the description of the error that reading it threw.
    private enum Reading<Value: Codable & Sendable>: Codable, Sendable {
        case value(Value)
        case failure(String)

        init(_ read: () throws -> Value) {
            do { self = .value(try read()) } catch { self = .failure(error.localizedDescription) }
        }

        func get() throws -> Value {
            switch self {
            case .value(let value): value
            case .failure(let description): throw ProvisioningError(description)
            }
        }
    }

    let name: String
    let path: String
    // Each marker keeps its own result, so a file that a decision does not need cannot hide the runner.
    private let hosted: Reading<Bool>
    private let individualService: Reading<Bool>
    private let registered: Reading<Bool>
    private let removed: Reading<Bool>
    private let unregistering: Reading<String?>
    private let installationOwner: Reading<String?>
    /// `nil` when the folder has no registration settings or their presence could not be read.
    private let registrationSettings: Reading<Registration>?
    private let jobSettings: Reading<RunnerDirectory.JobRegistration?>

    init(reading directory: RunnerDirectory) {
        jobSettings = Reading(directory.jobRegistration)
        name = directory.name
        path = directory.url.path(percentEncoded: false)
        hosted = Reading(directory.isHosted)
        individualService = Reading(directory.hasIndividualService)
        registered = Reading(directory.hasRegistration)
        removed = Reading(directory.isRemoved)
        unregistering = Reading(directory.unregisteringRepository)
        installationOwner = Reading(directory.incompleteInstallationOwner)
        if case .value(true) = registered {
            registrationSettings = Reading { try directory.registration(as: Registration.self) }
        } else {
            registrationSettings = nil
        }
    }

    var registrationFile: String { URL(filePath: path).appending(path: ".runner").path(percentEncoded: false) }

    func isHosted() throws -> Bool { try hosted.get() }
    func hasIndividualService() throws -> Bool { try individualService.get() }
    func hasRegistration() throws -> Bool { try registered.get() }
    func isRemoved() throws -> Bool { try removed.get() }
    func unregisteringRepository() throws -> String? { try unregistering.get() }
    func incompleteInstallationOwner() throws -> String? { try installationOwner.get() }

    func jobRegistration() throws -> RunnerDirectory.JobRegistration? { try jobSettings.get() }

    func registration() throws -> Registration {
        guard try registered.get(), let registrationSettings else {
            throw ProvisioningError("\(registrationFile) does not exist.")
        }
        return try registrationSettings.get()
    }
}

/// This Mac's runner folders, which the provisioner reads and changes directly.
struct LocalRunnerMac: RunnerMac {
    let installation: HostInstallation
    var reservations = GitHubJobReservations()
    let detectEnvironment: @Sendable (HostInstallation) async throws -> RunnerEnvironment.Detection
    let resolveHostName: @Sendable () -> String
    let prepare: @Sendable (GitHubRunnerDownload) async throws -> URL
    let installRunner: @Sendable (RunnerProvisioner.InstallationRequest) async throws -> Void

    func hostName() -> String { resolveHostName() }

    func runners() async throws -> RunnerInventory {
        let scan = try installation.runnerDirectories()
        var inventory = RunnerInventory(
            folders: scan.directories.map(RunnerFolder.init(reading:)),
            unreadable: scan.unreadable.map {
                .init(registrationFile: $0.directory.registrationFile.path(percentEncoded: false), reason: $0.error.localizedDescription)
            },
            entryNames: Set(scan.directories.map(\.name) + scan.unreadable.map(\.directory.name) + scan.otherEntries.map(\.lastPathComponent)),
            labels: try installation.runnerLabels().filter { $0.lowercased() != PublicRunnerStatus.label }, appliedLabels: try installation.appliedRunnerLabels(),
            additionalCapacity: try Dictionary(uniqueKeysWithValues: RunnerWorkload.allCases.compactMap { kind -> (String, Int)? in
                guard kind != .simulator,
                      let configuration = try kind.pool(in: HostExecutionPool(directory: installation.poolDirectory)).configuration() else { return nil }
                return (kind.rawValue, configuration.maximumConcurrentJobs)
            })
        )
        do {
            let detected = try await detectEnvironment(installation)
            inventory.environmentLabels = detected.labels
            inventory.developerDirectory = detected.developerDirectory
            inventory.environmentError = detected.runtimeError
        }
        catch is CancellationError { throw CancellationError() }
        catch {
            inventory.environmentLabels = RunnerEnvironment.labels(macOS: ProcessInfo.processInfo.operatingSystemVersion,
                selected: nil, installed: InstalledXcode.installed().map(\.version), runtimes: []).sorted()
            inventory.environmentError = error.localizedDescription
        }
        return inventory
    }

    func prepareArchive(_ download: GitHubRunnerDownload) async throws -> URL { try await prepare(download) }

    func install(_ request: RunnerProvisioner.InstallationRequest) async throws { try await installRunner(request) }

    @MainActor func markUnregistering(_ runner: String, from repositoryID: Int) throws -> Bool {
        let folder = try directory(named: runner)
        try folder.markUnregistering(from: repositoryID)
        return !reservations.contains(folder.url)
    }

    func configureJobRunner(_ runner: String, repositoryID: Int, labels: [String], developerDirectory: String?) throws {
        guard !labels.contains(where: { $0.lowercased() == PublicRunnerStatus.label }) else {
            throw HostSettingsError("The public runner label is reserved for isolated VMs.")
        }
        try directory(named: runner).configureJobRunner(repositoryID: repositoryID, labels: labels,
            workloadLabel: RunnerWorkload(labels: labels).rawValue, developerDirectory: developerDirectory)
    }

    func didRetireScaleSet(_ name: String, in runner: String) throws {
        try directory(named: runner).didRetireScaleSet(name)
    }

    func retainRegistration(_ runner: String) throws { try directory(named: runner).clearUnregistering() }

    func markRemoved(_ runner: String) throws { try directory(named: runner).markRemoved() }

    func markLabelsApplied(_ labels: [String]) throws { try installation.saveAppliedRunnerLabels(labels) }

    private func directory(named name: String) throws -> RunnerDirectory {
        guard let directory = try installation.runnerDirectories().directories.first(where: { $0.name == name }) else {
            throw ProvisioningError("This Mac has no runner folder named \(name).")
        }
        return directory
    }
}
