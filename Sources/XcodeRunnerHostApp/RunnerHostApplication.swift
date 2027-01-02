import AppKit
import ArgumentParser
import Darwin
import CompilerCacheKit
import DistributionKit
import Foundation
import Observation
import ObservationBridge
import ParameterStoreKit
import SecretsManagerKit
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

struct HostOptions: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "XcodeHomeRunner",
        abstract: "Manage GitHub Actions runners, run jobs, or connect a paired Mac to a coordinator."
    )

    @Option(help: .hidden) var homeDirectory: String?
    /// Runs the XcodeHomeRunner service. The installed LaunchAgent passes this; opening the app without it shows a paired Mac.
    @Flag(help: .hidden) var host = false
    @Flag(help: .hidden) var settingsService = false
    /// The embedded app has access to its pairing in the Keychain. The CLI needs only the coordinator's ID.
    @Option(help: .hidden) var jobOptionsOwner: String?
    @Option(help: .hidden) var warmCacheSocket: String?
    @Option(help: .hidden) var fetchPackage: String?
    @Option(help: .hidden) var packageCoordinator: String?
    @Option(help: .hidden) var packageRoot: String?
    @Option(help: .hidden) var deleteObsoleteCompilationCache: String?

    @Option(help: .hidden) var serviceDirectory: String?
    @Option(help: .hidden) var parentProcessID: Int32?
    @Option(help: .hidden) var ownershipDescriptor: Int32?
    @Option(help: .hidden) var jobSlotDescriptor: Int32?
    @Option(help: .hidden) var listenerStatusDescriptor: Int32?

    /// Sends the checkout through the paired Mac's pairing, which belongs to the signed app.
    @Flag(help: .hidden) var runOnHost = false
    @Option(name: .customLong("submission-id"), help: .hidden, transform: { value in
        guard let id = UUID(uuidString: value) else { throw ValidationError("Invalid submission ID.") }
        return id
    }) var submissionID: UUID?
    /// This Mac's folder for the operation's log and result bundle.
    @Option(help: .hidden) var outputDirectory: String?
    @Option(help: .hidden) var repositoryEnvironment: String?
    /// Additional checkout paths sent by the paired Mac, alongside Git's file selection.
    @Option(help: .hidden) var includePath: [String] = []
    /// Reads or changes a service as `operation` says. `xcode-runner host` starts the app with this for the commands that
    /// send a service what its window sends it.
    @Flag(help: .hidden) var control = false
    /// An `xcode-runner` command and its options, after `--`.
    @Argument(parsing: .postTerminator, help: .hidden) var operation: [String] = []

    var installation: HostInstallation {
        HostInstallation(homeDirectory: homeDirectory.map { URL(filePath: $0) } ?? HostInstallation.defaultHomeDirectory)
    }

    /// The arguments for the options above. AppKit reads the others itself as user defaults, each a name with one
    /// dash and its value, such as the `-NSDocumentRevisionsDebugMode YES` that Xcode adds when it runs the app.
    static func ownArguments(in arguments: [String]) -> [String] {
        var own: [String] = []
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            // What follows the terminator is the operation, with its own options.
            if argument == "--" { return own + arguments[index...] }
            if argument.hasPrefix("-"), !argument.hasPrefix("--") {
                index += 2
            } else {
                own.append(argument)
                index += 1
            }
        }
        return own
    }

    func validate() throws {
        // A LaunchAgent written before clients passes only this flag. Starting a paired Mac for it would leave the
        // Mac's runners stopped without an error.
        if settingsService && !host {
            throw ValidationError("--settings-service requires --host. Run the installer in this app to update the LaunchAgent.")
        }
        if control {
            guard !runOnHost, outputDirectory == nil, !operation.isEmpty else {
                throw ValidationError("--control takes a command after -- and neither --run-on-host nor --output-directory.")
            }
        } else if runOnHost != !operation.isEmpty || runOnHost != (outputDirectory != nil) {
            throw ValidationError("--run-on-host requires --output-directory and a command after --.")
        }
    }
}

/// The app's entry point. The app target calls `main()` from its `main.swift`.
public enum RunnerHostApplication {
    /// Runs the XcodeHomeRunner service when launched with `--host`, a runner service helper when launched with
    /// `--service-directory`, a build or test through the paired coordinator when launched with `--run-on-host`, and a command
    /// that reads or changes a service when launched with `--control`. Opened without them, the app starts the service that
    /// the installer set up on this Mac, or opens the paired Mac for its paired coordinator when this Mac has none.
    @MainActor public static func main() {
        main(probe: nil)
    }

    package typealias Authorization = @MainActor @Sendable (Int, Bool) async throws -> GitHubRunnerScaleSet.Grant?
    package typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    package typealias Probe = (authorize: Authorization, transport: Transport, waitForRetry: @Sendable (Int) async throws -> Void)

    @MainActor package static func main(probe: Probe?) {
        do {
            let options = try HostOptions.parse(HostOptions.ownArguments(in: Array(CommandLine.arguments.dropFirst())))
            if let json = options.fetchPackage {
                guard let id = options.packageCoordinator, let coordinator = UUID(uuidString: id), let root = options.packageRoot else {
                    throw ValidationError("A package fetch requires a coordinator and an XcodeHomeRunner installation.")
                }
                let fetch = try JSONDecoder().decode(PackageFetch.self, from: Data(json.utf8))
                Task {
                    do {
                        try await fetch.run(coordinator: coordinator, root: URL(filePath: root), input: .standardInput, output: .standardOutput)
                        Darwin.exit(EXIT_SUCCESS)
                    } catch { HostOptions.exit(withError: error) }
                }
                dispatchMain()
            }
            if let socket = options.warmCacheSocket {
                Task {
                    do {
                        let path = try await CompilerService.warmCache(at: socket)
                        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(path))
                        Darwin.exit(EXIT_SUCCESS)
                    } catch { HostOptions.exit(withError: error) }
                }
                dispatchMain()
            }
            if let root = options.jobOptionsOwner {
                let store = KeychainSecretStore.managingHost(hostRoot: URL(filePath: root))
                let pairing = try store.read().map { try JSONDecoder().decode(HostManagement.Record.self, from: $0) }
                try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(pairing?.coordinator?.id))
                return
            }
            if let cache = options.deleteObsoleteCompilationCache {
                let installation = options.installation
                guard let parent = options.parentProcessID, parent == getppid() else {
                    throw ValidationError("The compilation cache deletion helper requires the service’s process ID.")
                }
                let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
                source.setEventHandler { _exit(EXIT_SUCCESS) }
                source.resume()
                guard parent == getppid() else { return }
                DispatchQueue.global(qos: .utility).async {
                    do {
                        guard setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE) == 0 else {
                            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                            throw ValidationError("Could not throttle deletion I/O: \(error.localizedDescription)")
                        }
                        let storage = try installation.storage()
                        guard let storage, storage.compilationCacheDirectory.path == cache else {
                            throw ValidationError("The active compilation cache changed.")
                        }
                        let maintenance = CompilationCacheMaintenance(directory: storage.compilationCacheDirectory, storage: storage)
                        if try maintenance.deleteStaged(reclaimIfNeeded: true) {
                            try FileHandle.standardOutput.write(contentsOf: Data("continue".utf8))
                        }
                        Darwin.exit(EXIT_SUCCESS)
                    } catch {
                        CompilationCacheMaintenance.log("Cache deletion helper failed (1 error): \(error.localizedDescription).")
                        Darwin.exit(EXIT_FAILURE)
                    }
                }
                withExtendedLifetime(source) { dispatchMain() }
            }
            if let directory = options.serviceDirectory {
                guard let parent = options.parentProcessID, let ownership = options.ownershipDescriptor,
                      let slot = options.jobSlotDescriptor, getpgrp() == getpid() else {
                    throw ValidationError("Service helpers require a parent PID, an ownership descriptor, and their own process group.")
                }
                guard fcntl(ownership, F_GETFD) >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                try HostExecutionPool.SlotInheritance.localOnly.apply(to: slot)
                let service = RunnerService(directory: URL(filePath: directory), parent: parent, ownership: ownership, slot: slot)
                service.start(reportingTo: options.listenerStatusDescriptor)
                withExtendedLifetime(service) { dispatchMain() }
            }
            if options.control {
                let command = Task {
                    // A command that fails prints why and ends the process itself.
                    await HostControl.main(options.operation)
                    Darwin.exit(EXIT_SUCCESS)
                }
                // An interrupted command ends what it started on the service, such as a pairing, before it exits.
                let signals = [SIGINT, SIGTERM].map { number in
                    signal(number, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                    source.setEventHandler {
                        command.cancel()
                        // A request that the service has not answered does not end with its task.
                        let grace = options.operation.first == "vm" ? 60 : 3
                        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(grace)) { Darwin.exit(128 + number) }
                    }
                    source.resume()
                    return source
                }
                withExtendedLifetime(signals) { dispatchMain() }
            }
            let installation = options.installation
            if let outputDirectory = options.outputDirectory {
                let command = Task {
                    await RemoteOperationClient.run(
                        options.operation, installation: installation,
                        outputDirectory: URL(filePath: outputDirectory), includePaths: options.includePath,
                        repositoryEnvironment: options.repositoryEnvironment, submissionID: options.submissionID ?? UUID()
                    )
                }
                let signals = [SIGINT, SIGTERM].map { number in
                    signal(number, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                    source.setEventHandler { command.cancel() }
                    source.resume()
                    return source
                }
                Task { Darwin.exit(await command.value) }
                withExtendedLifetime(signals) { dispatchMain() }
            }
            do { try DevelopmentIdentity.recoverRegistrations() }
            catch { FileHandle.standardError.write(Data("Development identity import cleanup: \(error.localizedDescription)\n".utf8)) }
            if !options.host {
                guard let label = Bundle.main.bundleIdentifier, hasInstalledHost(label, in: installation) else {
                    let application = NSApplication.shared
                    // Only the pairings are kept, in the Keychain: a paired Mac creates nothing under the service's folders.
                    let client = Client(pairing: PairedMacs(clientOf: installation))
                    application.delegate = client
                    withExtendedLifetime(client) { application.run() }
                    return
                }
                // The service process handles AppKit launch and notifications. If launchd cannot
                // start it, this process takes over without the settings service.
                if startInstalledHost(label) {
                    if options.homeDirectory == nil { ClientLogin.retireLoginItemForHost() }
                    return
                }
            }
            if options.settingsService, options.homeDirectory == nil { ClientLogin.retireLoginItemForHost() }
            let application = NSApplication.shared
            let host = try RunnerHost(installation: installation, settingsService: options.settingsService, probe: probe)
            application.setActivationPolicy(.accessory)
            application.delegate = host
            withExtendedLifetime(host) { application.run() }
        } catch {
            HostOptions.exit(withError: error)
        }
    }
}

/// Whether the installer set up a service for this user, which it does by writing the service's LaunchAgent.
func hasInstalledHost(_ label: String, in installation: HostInstallation) -> Bool {
    let agent = installation.homeDirectory.appending(path: "Library/LaunchAgents/\(label).plist")
    return FileManager.default.fileExists(atPath: agent.path(percentEncoded: false))
}

/// Asks launchd to start the installed service.
private func startInstalledHost(_ label: String) -> Bool {
    let launchctl = Process()
    launchctl.executableURL = URL(filePath: "/bin/launchctl")
    launchctl.arguments = ["kickstart", "gui/\(getuid())/\(label)"]
    do { try launchctl.run() } catch { return false }
    launchctl.waitUntilExit()
    return launchctl.terminationStatus == 0
}

// The helper exits with EXIT_FAILURE for both signals and marker release errors.
// Preserve each observation independently on its private datagram socket.
enum ListenerReport {
    case launched
    case exited(Int32)
    case signaled(Int32)
    case cleanupFailed

    // Both processes read uptime on the same Mac. The parent can drain this
    // datagram after cleanup without charging time spent releasing locks to the job.
    private struct Message {
        var uptime: TimeInterval
        var value: Int64
    }

    func send(to descriptor: Int32, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let value: Int32 = switch self {
        case .exited(let code): code
        case .signaled(let signal): -signal
        case .cleanupFailed: .max
        case .launched: .min
        }
        var message = Message(uptime: time, value: Int64(value))
        _ = Darwin.send(descriptor, &message, MemoryLayout<Message>.size, MSG_DONTWAIT)
    }

    @MainActor static func read(from descriptor: Int32, into audit: RunnerAudit) {
        var message = Message(uptime: 0, value: 0)
        while recv(descriptor, &message, MemoryLayout<Message>.size, MSG_DONTWAIT) == MemoryLayout<Message>.size {
            guard let value = Int32(exactly: message.value) else { continue }
            if value == .max { audit.cleanupFailed = true; continue }
            if value == .min { audit.launched(at: message.uptime); continue }
            audit.listenerStopped(at: message.uptime)
            if value < 0 { audit.signal = -value }
            else { audit.exitStatus = value }
        }
    }
}

@MainActor
private final class RunnerService {
    private let directory: URL
    private let parent: Int32
    private let ownership: Int32
    private let slot: Int32
    private var task: Task<Void, Never>?
    private var parentExit: (any DispatchSourceProcess)?
    private var signals: [any DispatchSourceSignal] = []

    init(directory: URL, parent: Int32, ownership: Int32, slot: Int32) {
        self.directory = directory
        self.parent = parent
        self.ownership = ownership
        self.slot = slot
    }

    func start(reportingTo descriptor: Int32?) {
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { self.task?.cancel() }
            source.resume()
            signals.append(source)
        }
        let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
        source.setEventHandler { self.task?.cancel() }
        source.resume()
        parentExit = source
        task = Task {
            var status: Int32 = EXIT_FAILURE
            do {
                try Task.checkCancellation()
                var options = Subprocess.PlatformOptions()
                let slot = self.slot
                options.inheritHostDescriptors(ownership)
                options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(35))]
                let serviceOptions = options
                let directory = self.directory
                let pool = try HostInstallation.hostedPoolDirectory() ?? HostInstallation().poolDirectory
                let result = try await HostExecutionPool.withGitHubJob(slot: slot) { job in
                    let environment = HostExecutionContext.slot(kind: .gitHub, token: job, poolDirectory: pool)
                        .adding(to: ["ACTIONS_RUNNER_SVC": "1"])
                    let listener = Subprocess.Configuration(
                        executable: .path("/bin/bash"),
                        arguments: .init([directory.appending(path: "runsvc.sh").path]),
                        environment: .inherit.updating(Dictionary(uniqueKeysWithValues: environment.map { (.init(stringLiteral: $0.key), .init($0.value)) })),
                        workingDirectory: .init(directory.path(percentEncoded: false)),
                        platformOptions: serviceOptions
                    )
                    let result = try await listener.run(
                        inheritingSlot: slot, input: .none, output: .currentStandardOutput, error: .currentStandardError
                    ) { _ in
                        if let descriptor { ListenerReport.launched.send(to: descriptor) }
                    }.terminationStatus
                    if let descriptor {
                        switch result {
                        case .exited(let code): ListenerReport.exited(code).send(to: descriptor)
                        case .signaled(let signal): ListenerReport.signaled(signal).send(to: descriptor)
                        }
                    }
                    return result
                }
                if case .exited(let code) = result { status = code }
                print("Official runner service ended with \(result).")
            } catch {
                if let descriptor, error is HostExecutionCleanupFailure {
                    ListenerReport.cleanupFailed.send(to: descriptor)
                }
                print("Official runner service ended: \(error)")
            }
            // The service reaps this helper and cleans its group. If the service died, this helper owns cleanup.
            fflush(nil)
            if getppid() != parent { kill(-getpgrp(), SIGKILL) }
            Darwin.exit(status)
        }
        // Cover the interval between spawning this helper and registering the exit notification.
        if getppid() != parent { task?.cancel() }
    }
}

/// A folder can change labels without losing the official runner's work directory.
struct NativeRunnerFolder: Equatable, Sendable {
    struct Failure {
        let message: String
        let failedAt: ContinuousClock.Instant?
    }

    let directory: RunnerDirectory
    let registration: RunnerDirectory.JobRegistration
    let labels: Set<String>
    let pinnedDeveloperDirectory: String?
    let target: RunnerTarget
    var workload: RunnerWorkload { registration.workload }

    static func enabled(_ registration: RunnerDirectory.JobRegistration, limits: HostExecutionPool.Configuration?,
                        access: XcodeStorageAccess) -> Bool {
        let workload = registration.workload
        return (limits?.limit(for: workload) ?? 0) > 0 && access.allowsGitHubJobs(workload)
    }

    init(_ directory: RunnerDirectory, registration: RunnerDirectory.JobRegistration, xcode: RunnerEnvironment.Xcode?) throws {
        struct WorkSettings: Decodable { let workFolder: String }
        let work = try directory.registration(as: WorkSettings.self).workFolder
        target = RunnerTarget(name: registration.name,
                              workFolder: URL(filePath: work, relativeTo: directory.url).standardizedFileURL.path(percentEncoded: false))
        self.directory = directory
        self.registration = registration
        let supported = xcode?.routingLabels ?? []
        labels = Set(registration.labels.map { $0.lowercased() }.filter {
            $0 != PublicRunnerStatus.label && (!RunnerEnvironment.requiresSelectedXcode($0) || supported.contains($0))
        })
        pinnedDeveloperDirectory = labels.contains(where: RunnerEnvironment.requiresSelectedXcode) ? xcode?.developerDirectory : nil
    }

    /// The official run script keeps its self-updates here. JIT credentials must never replace the registration
    /// that the coordinator uses to identify this work directory.
    @concurrent func jobRuntime(installation: HostInstallation, jobBin: String?, swiftBuild: SwiftBuildRelease?) async throws -> URL {
        let directory = self.directory.url
        let files = FileManager.default
        let runtime = directory.appending(path: ".xcode-home-runner-job")
        if !files.fileExists(atPath: runtime.path) {
            let staging = directory.appending(path: ".xcode-home-runner-installing")
            if files.fileExists(atPath: staging.path) { try files.removeItem(at: staging) }
            try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                for component in ["bin", "externals"] {
                    try Task.checkCancellation()
                    let source = directory.appending(path: component).resolvingSymlinksInPath()
                    try files.copyItem(at: source, to: staging.appending(path: component))
                }
                try files.copyItem(at: staging.appending(path: "bin/runsvc.sh"), to: staging.appending(path: "runsvc.sh"))
                try files.moveItem(at: staging, to: runtime)
            } catch {
                let original = error
                do { try files.removeItem(at: staging) }
                catch { throw HostSettingsError("\(original.localizedDescription) Could not clean up the runner installation: \(error.localizedDescription)") }
                throw original
            }
        }
        for name in [".path", ".env"] {
            let target = runtime.appending(path: name)
            do {
                var data = try Data(contentsOf: directory.appending(path: name))
                if name == ".path", FileManager.default.fileExists(atPath: installation.packageGitConfiguration.path) {
                    let front = installation.hostRoot.appending(path: "package-git-bin").path(percentEncoded: false)
                    data.insert(contentsOf: (front + ":").utf8, at: data.startIndex)
                }
                if name == ".path", let jobBin {
                    data.insert(contentsOf: (jobBin + ":").utf8, at: data.startIndex)
                }
                if name == ".env", pinnedDeveloperDirectory != nil || swiftBuild != nil {
                    // Runner.Listener loads .env after inheriting the service's environment.
                    var keys = pinnedDeveloperDirectory != nil ? ["DEVELOPER_DIR"] : []
                    if swiftBuild != nil { keys += ["SWBBUILDSERVICE_PATH", "XCBBUILDSERVICE_PATH", "XCODE_RUNNER_SWIFT_BUILD"] }
                    data = Self.removing(keys, from: data)
                }
                try data.write(to: target, options: .atomic)
            }
            catch CocoaError.fileReadNoSuchFile {
                do { try files.removeItem(at: target) } catch CocoaError.fileNoSuchFile { }
            }
        }
        return runtime
    }

    private static func removing(_ names: [String], from data: Data) -> Data {
        // .NET's reader accepts these BOMs and defaults to UTF-8. Match encoded keys and
        // line endings so that the listener still decodes every other value itself.
        let formats: [(bom: [UInt8], encoding: String.Encoding, unitSize: Int)] = [
            ([0xff, 0xfe, 0, 0], .utf32LittleEndian, 4),
            ([0, 0, 0xfe, 0xff], .utf32BigEndian, 4),
            ([0xff, 0xfe], .utf16LittleEndian, 2),
            ([0xfe, 0xff], .utf16BigEndian, 2),
            ([0xef, 0xbb, 0xbf], .utf8, 1),
        ]
        let (bom, encoding, unitSize) = formats.first { data.starts(with: $0.bom) } ?? ([], .utf8, 1)
        let keys = names.compactMap { ($0 + "=").data(using: encoding) }
        guard let lf = "\n".data(using: encoding), let cr = "\r".data(using: encoding) else { return data }

        var result = Data(bom)
        var lineStart = data.startIndex + bom.count
        var cursor = lineStart
        while cursor + unitSize <= data.endIndex {
            var end = cursor + unitSize
            let unit = data[cursor..<end]
            if unit == lf || unit == cr {
                if unit == cr, end + unitSize <= data.endIndex, data[end..<(end + unitSize)] == lf {
                    end += unitSize
                }
                let line = data[lineStart..<end]
                // Keep the line break so that removing the first key cannot turn a later BOM
                // into the file's encoding marker.
                result.append(keys.contains { line.starts(with: $0) } ? data[cursor..<end] : line)
                lineStart = end
            }
            cursor = end
        }
        let tail = data[lineStart...]
        if !keys.contains(where: { tail.starts(with: $0) }) { result.append(tail) }
        return result
    }
}

extension NativeReport {
    init(service: UUID, folders: some Sequence<NativeRunnerFolder>) {
        var labels: [RunnerWorkload: [Int: Set<String>]] = [:]
        for folder in folders {
            let id = folder.registration.repositoryID
            let existing = labels[folder.workload]?[id]
            labels[folder.workload, default: [:]][id] = existing?.intersection(folder.labels) ?? folder.labels
        }
        self.init(service: service, labels: labels)
    }
}

/// One outstanding offer per free pool slot, shared by all repositories with an idle folder.
@MainActor final class NativeRunnerSlot {
    let offer: NativeOffer
    private let request = RunnerOffer()
    let coordinator: HostPairing?
    let folders: [Int: NativeRunnerFolder]
    private(set) var selected: NativeRunnerFolder?
    private(set) var jobStorage: HostInstallation.Storage?
    private var reservation: HostExecutionPool.Reservation?
    var task: Task<Void, Never>?
    var finishing = false
    private(set) var workerObserved = false

    init(service: UUID, workload: RunnerWorkload, number: Int, coordinator: HostPairing?, folders: [Int: NativeRunnerFolder]) {
        self.coordinator = coordinator
        self.folders = folders
        offer = NativeOffer(service: service, workload: workload, number: number, repositories: Set(folders.keys))
    }

    static func choices(_ folders: [NativeRunnerFolder], status: HostExecutionPool.Status?,
                        failures: [URL: NativeRunnerFolder.Failure], now: ContinuousClock.Instant = .now) -> [[Int: NativeRunnerFolder]] {
        guard let status else { return [] }
        let free = status.availableSlots
        let eligible = folders.filter { folder in
            guard let failedAt = failures[folder.directory.url]?.failedAt else { return true }
            return now >= failedAt.advanced(by: .seconds(60))
        }
        let choices = Dictionary(grouping: eligible.sorted { $0.directory.name < $1.directory.name }) { $0.registration.repositoryID }
        let count = min(free, choices.values.map(\.count).max() ?? 0)
        return (0..<count).map { index in
            choices.compactMapValues { index < $0.count ? $0[index] : nil }
        }
    }

    func claim(_ id: Int, on host: HostSettingsModel) async throws -> RunnerTarget {
        guard try !host.isUpdatingHost(), let folder = folders[id], !host.installation.isPaused(for: offer.workload),
              let slot = try await offer.workload.pool(in: host.pool).reserveAvailableSlot() else { throw CancellationError() }
        try Task.checkCancellation()
        let directory = folder.directory
        let mounted = offer.workload == .macOS ? host.macOSStorage : nil
        if let mounted {
            try await RemoteOperations.requireStorage(mounted)
            try Task.checkCancellation()
            guard mounted.volumeUUID == host.macOSStorage?.volumeUUID else { throw CancellationError() }
        }
        guard try !host.isUpdatingHost(), host.xcodeStorageAccess.allowsGitHubJobs(offer.workload),
              try directory.jobRegistration() == folder.registration,
              !host.github.reservations.contains(directory.url) else { throw CancellationError() }
        try host.github.reservations.begin(directory, workload: offer.workload, installation: host.installation)
        selected = folder
        reservation = slot
        if let mounted {
            jobStorage = mounted
            return RunnerTarget(name: folder.target.name, workFolder: mounted.workDirectory.appending(component: directory.name).path)
        }
        return folder.target
    }

    func release(on host: HostSettingsModel) {
        if let selected { host.github.reservations.finish(selected.directory.url) }
        selected = nil
        jobStorage = nil
        reservation = nil
    }

    func release(on host: HostSettingsModel, after error: any Error, failures: inout [URL: NativeRunnerFolder.Failure]) {
        _ = recordFailure(error, in: &failures)
        release(on: host)
    }

    func recordFailure(_ error: any Error, in failures: inout [URL: NativeRunnerFolder.Failure]) -> NativeRunnerFolder.Failure? {
        guard let selected, !(error is CancellationError) else { return nil }
        let failure = NativeRunnerFolder.Failure(message: error.localizedDescription, failedAt: .now)
        failures[selected.directory.url] = failure
        return failure
    }

    func reconcile(_ plan: NativePlan, requestedAt: ContinuousClock.Instant) {
        request.reconcile(slot: offer.number, registered: plan.registeredSlots?[offer.workload], requestedAt: requestedAt)
    }

    func receive(on host: HostSettingsModel, validate: @escaping @MainActor @Sendable (NativeRunnerFolder) async throws -> Void) async throws -> GitHubRunnerJob {
        let intake = host.installation.intake
        let workload = offer.workload
        let beforeReceipt: @Sendable () throws -> Void = {
            guard !intake.isPaused(for: workload) else { throw CancellationError() }
        }
        let prepare: @MainActor @Sendable (Int) async throws -> RunnerTarget = { id in
            let target = try await self.claim(id, on: host)
            if let folder = self.selected { try await validate(folder) }
            try beforeReceipt()
            return target
        }
        if let coordinator {
            return try await HostLink.exchange(with: coordinator.coordinatorEndpoint, key: coordinator.coordinatorKey,
                                               identity: coordinator.id.uuidString, forOperation: true) { link in
                try await self.receive(over: link, root: host.installation.hostRoot, beforeReceipt: beforeReceipt, prepare: prepare)
            }
        }
        let location = GitHubJobDispatch.Slot(mac: host.management.hostID, number: offer.number)
        return try await host.github.native[offer.workload]!.offer(location, pinned: nil, native: offer, prepare: prepare) { _ in try beforeReceipt() }
    }

    func receive(over link: HostLink.Exchange, root: URL = HostInstallation().hostRoot,
                 beforeReceipt: @escaping @Sendable () throws -> Void = {}, prepare: @MainActor (Int) async throws -> RunnerTarget) async throws -> GitHubRunnerJob {
        guard case .prepareNative(let repository) = try await request.send(.nativeReady(offer), over: link) else {
            throw HostLinkError.unexpectedReply
        }
        let target = try await prepare(repository)
        return try await HostLink.within(PairedMacs.changeTimeout) {
            try await link.send(.nativePrepared(target))
            guard case .runnerJob(let job) = try await link.receiveJobReply() else { throw HostLinkError.unexpectedReply }
            try await job.acknowledge(over: link, root: root, beforeReceipt: beforeReceipt)
            return job
        }
    }

    func run(audit: RunnerAudit? = nil, withdrawn: @escaping @MainActor () -> Bool,
             worker: @escaping @MainActor () throws -> Bool, observed: @escaping @MainActor () -> Void,
             launch: @escaping @MainActor @Sendable (Int32) async throws -> Void) async throws {
        do {
            guard let reservation else { throw CancellationError() }
            try await reservation.withDescriptor { slot in
                try await reservation.waitUntilReady()
                try await Self.monitor(withdrawn: {
                    let decision = withdrawn()
                    if decision { audit?.withdrew() }
                    return decision
                }, worker: {
                    if let audit, let descriptor = audit.statusDescriptor {
                        ListenerReport.read(from: descriptor, into: audit)
                    }
                    return try worker()
                }, observed: {
                    self.workerObserved = true
                    audit?.workerObserved()
                    observed()
                }) {
                    try await launch(slot)
                }
            }
            audit?.ended(failed: false, withdrawn: withdrawn(), cancelled: Task.isCancelled)
        } catch {
            let failure: (any Error)?
            if let cleanup = error as? HostExecutionCleanupFailure {
                audit?.cleanupFailed = true
                failure = cleanup.operationError
            } else { failure = error }
            audit?.ended(failed: failure != nil, withdrawn: withdrawn(),
                         cancelled: Task.isCancelled || failure is CancellationError)
            throw error
        }
    }

    private static func monitor(withdrawn: @escaping @MainActor () -> Bool, worker: @escaping @MainActor () throws -> Bool,
                                observed: @escaping @MainActor () -> Void,
                                launch: @escaping @MainActor () async throws -> Void) async throws {
        let process = Task { try await launch() }
        var started = false
        let monitor = Task {
            while !Task.isCancelled {
                do {
                    if try worker() {
                        started = true
                        observed()
                        return
                    }
                    if withdrawn() { process.cancel(); return }
                } catch {
                    // A process inspection failure cannot establish that the runner is idle.
                    FileHandle.standardError.write(Data("Runner inspection: \(error.localizedDescription)\n".utf8))
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        defer { monitor.cancel() }
        try await withTaskCancellationHandler { try await process.value } onCancel: { process.cancel() }
        if !started && !Task.isCancelled && !withdrawn() {
            throw HostSettingsError("The GitHub runner exited while a job was still awaiting pickup. See the runner log.")
        }
    }

    func finish(_ job: GitHubRunnerJob, error: String?, usage: CompilationCacheUsage? = nil, on host: HostSettingsModel,
                releasingSlot: @MainActor () -> Void = {},
                send: @escaping @MainActor (HostLinkRequest) async throws -> HostLinkReply) async throws {
        host.nativeFinishingJobs[job.id] = .pending
        defer { host.nativeFinishingJobs[job.id] = nil }
        releasingSlot()
        guard coordinator != nil else {
            try await host.github.finishNative(.init(mac: host.management.hostID, number: offer.number),
                                               workload: offer.workload, id: job.id, error: error, usage: usage)
            return
        }
        let message = HostLinkRequest.nativeFinished(workload: offer.workload, slot: offer.number, id: job.id, error: error, usage: usage)
        while host.management.coordinator == coordinator {
            let reply: HostLinkReply
            do { reply = try await send(message) }
            catch {
                host.nativeFinishingJobs[job.id] = .init(retrying: error)
                try await HostLink.clock.sleep(for: PairedMacs.settingsInterval)
                continue
            }
            if case .refused(let reason) = reply { throw HostSettingsError(reason) }
            guard case .completed = reply else { throw HostLinkError.unexpectedReply }
            return
        }
    }
}

extension NSApplication {
    func confirmQuit(message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Quit XcodeHomeRunner?"
        alert.informativeText = message
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        alert.addButton(withTitle: "Quit").hasDestructiveAction = true
        activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
}

@MainActor
func hostQuitCommand() -> NSMenuItem {
    let item = NSMenuItem(title: "Quit XcodeHomeRunner", action: #selector(RunnerHost.requestQuit(_:)), keyEquivalent: "q")
    item.target = NSApplication.shared.delegate
    return item
}

@MainActor
private final class RunnerHost: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// The runner installations of the prepared storage. Runner monitoring starts after it is set.
    private var root: URL?
    private var jobImage: XcodeJobImage?
    private let logs: URL
    private var auditMaintenance: Task<Void, Never>?
    private let githubTimeline: GitHubJobTimeline
    private let lockDescriptor: Int32
    private let executable: URL
    private let installation: HostInstallation
    private var environment: [String: String] = [:]
    private var serviceGroups: [String: Int32] = [:]
    private let nativeService = UUID()
    private var folders: [URL: NativeRunnerFolder] = [:]
    private var slots: [RunnerWorkload: [Int: NativeRunnerSlot]] = [:]
    private var failures: [URL: NativeRunnerFolder.Failure] = [:]
    private var lastEnvironment: RunnerEnvironment.Detection?
    private var scanned = false
    private var reported: NativeReport?
    private var reportedCoordinator: HostPairing?
    private var nextReport = ContinuousClock.now
    private var reporting: Task<Void, Never>?
    private var plan = NativePlan()
    private var connectionProblem: String?
    private let settings: HostSettingsModel
    private var settingsServer: HostSettingsServer?
    private var statusItem: NSStatusItem?
    private let poolMenuItem = NSMenuItem(title: "Checking execution pool…", action: nil, keyEquivalent: "")
    private var windowController: NSWindowController?
    private var statusObservation: PortableObservationTracking.Token?
    private let clientPairing: PairedMacs
    private lazy var localCaches = LocalCompilerServices(locations: .init(installation: installation))
    private var monitoring: Task<Void, Never>?
    private var virtualMachines: Task<Void, Never>?
    private var vmShutdown: AsyncStream<Void>?
    private var poolMonitoring: Task<Void, Never>?
    private var simulatorMaintenance: Task<Void, Never>?
    private var resourceMonitoring: Task<Void, Never>?
    private var volumeMonitoring: Task<Void, Never>?
    private var jobListeners: Task<Void, Never>?
    private var githubMonitoring: Task<Void, Never>?
    private var idleJobs: Task<Void, Never>?
    private var remoteOperationMaintenance: Task<Void, Never>?
    private var compilationCacheMaintenance: Task<Void, Never>?
    private var storageTask: (task: Task<Void, Never>, completion: AsyncStream<Void>)?
    private var storageWarning: Task<Void, Never>?
    private var signals: [any DispatchSourceSignal] = []
    private var stopping = false
    private var restartsAfterStopping = false
    private var stopped = false
    private var terminationReplyPending = false
    private var quitRequested = false

    init(installation: HostInstallation, settingsService: Bool, probe: RunnerHostApplication.Probe?) throws {
        let logs = installation.logsDirectory
        self.logs = logs
        self.installation = installation
        guard let executable = Bundle.main.executableURL else {
            throw ValidationError("Cannot locate the XcodeHomeRunner executable.")
        }
        self.executable = executable
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let lock = installation.ownershipLock
        lockDescriptor = open(lock.path(percentEncoded: false), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockDescriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(lockDescriptor)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
                NSLocalizedDescriptionKey: "Another XcodeHomeRunner service already uses \(installation.hostRoot.path(percentEncoded: false))."
            ])
        }
        let settings = HostSettingsModel(installation: installation)
        githubTimeline = settings.operations.timeline
        self.settings = settings
        settings.github.probe = probe
        clientPairing = PairedMacs(clientOf: installation)
        settings.management.attachClient(clientPairing)
        super.init()
        // Recover unfinished submissions as soon as this process holds the installation lock.
        _ = settings.operations.history
        settings.github.enablePackageAccess(on: installation)
        if settingsService {
            settingsServer = HostSettingsServer(settings: settings)
            // Only the installed LaunchAgent enables the settings service. If XcodeHomeRunner exits
            // unsuccessfully, launchd starts it again.
            settings.restartHost = { [weak self] in
                guard let self else { return }
                restartsAfterStopping = true
                beginShutdown()
            }
        }
    }

    deinit { close(lockDescriptor) }

    func applicationWillFinishLaunching(_ notification: Notification) {
        RunNotifications.install(for: clientPairing)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStatusItem()
        settings.github.startRestoring()
        settingsServer?.start()
        settings.management.start()
        localCaches.start(clientPairing, settings: settings)
        settings.bindAuditDestination()
        settings.managedMacs.start()
        auditMaintenance = Task { [settings] in await settings.audit.maintain() }
        jobListeners = Task {
            await settings.github.listenForJobs(timeline: githubTimeline)
        }
        clientPairing.clientJobs.notifications?.didFinishLaunching { [weak self] in self?.openRun($0) }
        #if arch(arm64)
        if #available(macOS 27, *) {
            let (completion, finished) = AsyncStream<Void>.makeStream()
            vmShutdown = completion
            virtualMachines = Task {
                defer { finished.finish() }
                await VMDeployment.monitor(settings)
            }
        }
        #endif
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(clientHostChanged(_:)), name: HostControl.clientHostChangedNotification,
            object: nil
        )
        settings.hostState = .preparingStorage
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { self.beginShutdown() }
            source.resume()
            signals.append(source)
        }
        let (storageCompletion, storageFinished) = AsyncStream<Void>.makeStream()
        let prepareStorage = Task {
            defer { storageFinished.finish() }
            do {
                try await settings.recoverDevelopmentSigningFiles()
                await settings.github.preparePackageAccess()
                try Task.checkCancellation()
                let storage = try await waitForStorageForLaunch()
                jobImage = XcodeJobImage(storage: storage, installation: installation)
                await settings.refreshXcodeStorageAccess(in: storage)
                try Task.checkCancellation()
                environment = installation.environment(for: storage, hostExecutable: executable)
                root = installation.runnersRoot(for: storage).resolvingSymlinksInPath()
                settings.storageDidBecomeAvailable(storage)
                settings.hostState = .running
                startRunnerMonitoring()
                let cache = storage.compilationCacheDirectory
                let maintenance = CompilationCacheMaintenance(directory: cache, storage: storage)
                compilationCacheMaintenance = Task {
                    async let staging: Void = maintenance.watchForObsoleteGenerations()
                    async let deletion: Void = deleteObsoleteCompilationCache(in: cache)
                    async let publication: Void = publishMergedCompilerReviews()
                    _ = await (staging, deletion, publication)
                }
                remoteOperationMaintenance = Task {
                    while !Task.isCancelled {
                        await settings.operations.recoverLeftovers(macOSStorage: settings.mountedJobStorage)
                        await settings.distribution.maintain()
                        do { try await Task.sleep(for: .seconds(300)) } catch { break }
                    }
                }
                githubMonitoring = Task {
                    await settings.github.restore()
                    guard !Task.isCancelled else { return }
                    idleJobs = Task {
                        while !Task.isCancelled {
                            await settings.github.checkIdleJobs()
                            do { try await Task.sleep(for: .seconds(15)) } catch { break }
                        }
                    }
                    while !Task.isCancelled {
                        await settings.github.preparePackageAccess()
                        guard !Task.isCancelled else { break }
                        if !settings.isApplyingPoolConfiguration { await settings.github.synchronize() }
                        do { try await Task.sleep(for: .seconds(300)) }
                        catch { break }
                    }
                }
                while !Task.isCancelled {
                    settings.jobStorage = await RunnerStorageSample.read(in: storage.directory)
                    try await Task.sleep(for: RunnerStorageSample.interval)
                    await settings.refreshXcodeStorageAccess(in: storage)
                }
            } catch {
                guard !Task.isCancelled else { return }
                settings.storagePreparationFailed(error)
                print("Runner storage preparation failed: \(error)")
                showWindow { $0.model.showThisMac() }
            }
        }
        storageTask = (prepareStorage, storageCompletion)
        resourceMonitoring = Task {
            while !Task.isCancelled {
                settings.sampleResources()
                do { try await Task.sleep(for: RunnerMetricSampler.interval) } catch { return }
            }
        }
        volumeMonitoring = Task {
            while !Task.isCancelled {
                await settings.refreshExternalVolumes()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        simulatorMaintenance = Task {
            await settings.configureDefaultPool()
            while !Task.isCancelled {
                await settings.trimSimulatorPool()
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
        poolMonitoring = Task {
            while !Task.isCancelled {
                await settings.refreshPoolStatus()
                updateOffers()
                updatePoolMenuItem()
                do { try await Task.sleep(for: .seconds(2)) }
                catch { break }
            }
        }
        print("XcodeHomeRunner started for \(installation.hostRoot.path(percentEncoded: false)).")
    }

    private func waitForStorageForLaunch() async throws -> HostInstallation.Storage {
        startStorageWarning()
        defer { storageWarning?.cancel() }
        return try await installation.waitForStorageForLaunch(beforeMigration: { [operations = settings.operations] active in
            try await operations.prepareForMigration(active)
        }, onRetry: { @MainActor in
            self.startStorageWarning()
        }) { @MainActor error in
            self.storageWarning?.cancel()
            guard !self.stopping, !Task.isCancelled else { return }
            if self.settings.hostState != .waitingForStorage {
                print("Waiting for runner storage: \(error)")
            }
            self.settings.storageDidBecomeUnavailable(error)
        }
    }

    private func startStorageWarning() {
        storageWarning?.cancel()
        guard !stopping, !Task.isCancelled else { return }
        storageWarning = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard !stopping, !Task.isCancelled else { return }
            settings.storagePreparationIsTakingLonger()
            githubTimeline.record(.init(event: .storagePreparationDelayed, workload: "all"))
        }
    }

    private func startRunnerMonitoring() {
        monitoring = Task {
            while !Task.isCancelled {
                do {
                    await settings.retrySigningCleanup()
                    try await reconcile()
                    scanned = true
                    try await Task.sleep(for: .seconds(2))
                } catch is CancellationError {
                    break
                } catch {
                    print("XcodeHomeRunner could not scan runner folders: \(error)")
                    settings.runnerScanError = "Could not refresh runner services: \(error.localizedDescription)"
                    do { try await Task.sleep(for: .seconds(2)) }
                    catch { break }
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button { statusObservation = clientPairing.observeStatusButton(button) }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(poolMenuItem)
        clientPairing.runMenu.addItems(to: menu, target: self, action: #selector(showMenuRun(_:)))
        menu.addItem(.separator())
        clientPairing.clientJobs.notifications?.addMenu(to: menu)
        menu.addItem(withTitle: "Open XcodeHomeRunner…", action: #selector(openWindow(_:)), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",").target = self
        menu.addItem(hostQuitCommand())
    }

    private func updatePoolMenuItem() {
        if let counts = settings.poolStatus?.jobCounts(including: settings.additionalPoolStatus) {
            poolMenuItem.title = "\(counts.active) running · Limit \(counts.limit)"
        } else {
            poolMenuItem.title = settings.poolError == nil ? "Execution pool not configured" : "Execution pool unavailable"
        }
    }

    @objc private func openWindow(_ sender: Any?) { showWindow() }

    @objc private func openSettings(_ sender: Any?) {
        dashboard?.selectSettings(sender)
    }

    private var dashboard: ClientSplitViewController? {
        if windowController == nil {
            clientPairing.reload()
            clientPairing.start()
            let model = ClientWindowModel(pairing: clientPairing, service: settings)
            model.showDashboard = { [weak self] in self?.showWindow() }
            windowController = makePaneWindowController(content: ClientSplitViewController(model: model), autosaveName: model.autosaveName)
        }
        return windowController?.contentViewController as? ClientSplitViewController
    }

    private func showWindow(_ select: ((ClientSplitViewController) -> Void)? = nil) {
        if let dashboard { select?(dashboard) }
        NSApplication.shared.activate()
        windowController?.showWindow(nil)
    }

    @objc private func showMenuRun(_ sender: NSMenuItem) {
        openRun(sender.representedObject as? HostRun.ID)
    }

    func openRun(_ id: HostRun.ID?) {
        showWindow { $0.openRun(id) }
    }

    @objc private func clientHostChanged(_ notification: Notification) {
        clientPairing.reload()
        updatePoolMenuItem()
    }

    // Only our Quit command asks for confirmation. A system quit must be able to log out an unattended Mac.
    @objc func requestQuit(_ sender: Any?) {
        quitRequested = true
        defer { quitRequested = false }
        NSApplication.shared.terminate(sender)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if stopped { return .terminateNow }
        if quitRequested, !stopping, let message = settings.quitConsequence(
            githubJobs: slots.values.flatMap(\.values).count { $0.selected != nil }, clientJobs: clientPairing.clientJobs
        ) {
            quitRequested = false
            guard sender.confirmQuit(message: message) else { return .terminateCancel }
        }
        terminationReplyPending = true
        beginShutdown()
        return .terminateLater
    }

    private func beginShutdown() {
        guard !stopping else { return }
        stopping = true
        localCaches.stop()
        settings.hostState = .stopping
        settingsServer?.stop()
        virtualMachines?.cancel()
        monitoring?.cancel()
        poolMonitoring?.cancel()
        reporting?.cancel()
        simulatorMaintenance?.cancel()
        resourceMonitoring?.cancel()
        volumeMonitoring?.cancel()
        jobListeners?.cancel()
        githubMonitoring?.cancel()
        idleJobs?.cancel()
        remoteOperationMaintenance?.cancel()
        compilationCacheMaintenance?.cancel()
        storageTask?.task.cancel()
        storageWarning?.cancel()
        Task {
            for slot in slots.values.flatMap(\.values) { slot.task?.cancel() }
            // Registration and management requests can both be waiting for a read from a managed runner.
            async let stopManagedMacs: Void = settings.managedMacs.shutDown()
            if let completion = vmShutdown {
                do {
                    try await HostLink.within(.seconds(10)) {
                        for await _ in completion {}
                    }
                } catch {
                    // Leave the registration records intact for the next launch if the coordinator is unreachable.
                    print("VM cleanup did not finish before the service stopped.")
                }
            }
            await settings.distribution.shutdown()
            await jobListeners?.value
            await settings.github.shutDown()
            await settings.management.shutDown()
            await settings.managedMacsRelay.shutDown()
            await stopManagedMacs
            await clientPairing.shutDown()
            if let completion = storageTask?.completion {
                do {
                    try await HostLink.within(.seconds(5)) {
                        for await _ in completion {} // Includes any image attachment in the periodic check.
                    }
                } catch {
                    // A synchronous filesystem call can survive cancellation. The service keeps its locks until
                    // exit, and the next launch can recover an interrupted migration from its journal.
                    jobImage = nil
                    print("Runner storage checks did not finish during shutdown. Deferring disk cleanup to the next launch.")
                }
            }
            await monitoring?.value
            await poolMonitoring?.value
            await reporting?.value
            await simulatorMaintenance?.value
            await githubMonitoring?.value
            await idleJobs?.value
            await remoteOperationMaintenance?.value
            await compilationCacheMaintenance?.value
            for slot in slots.values.flatMap(\.values) { await slot.task?.value }
            if let jobImage {
                // Filesystem calls can outlive cancellation if the external disk stalls.
                let (completion, finished) = AsyncStream<Void>.makeStream()
                let eject = Task {
                    defer { finished.finish() }
                    do { try await jobImage.eject() }
                    catch { print("Could not eject the macOS job disk. The next launch can reuse it: \(error.localizedDescription)") }
                }
                do {
                    try await HostLink.within(.seconds(5)) { for await _ in completion {} }
                } catch {
                    eject.cancel()
                    print("Disk ejection did not finish. Deferring disk cleanup to the next launch.")
                }
            }
            await githubTimeline.flush()
            await settings.operations.history.flush()
            auditMaintenance?.cancel()
            await auditMaintenance?.value
            await settings.audit.flush()
            stopped = true
            if restartsAfterStopping {
                print("XcodeHomeRunner stopped for a restart.")
                fflush(nil)
                Darwin.exit(EXIT_FAILURE)
            }
            print("XcodeHomeRunner stopped.")
            if terminationReplyPending {
                NSApplication.shared.reply(toApplicationShouldTerminate: true)
            } else {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func publishMergedCompilerReviews() async {
        while !Task.isCancelled {
            await settings.sharedCompilerCache.publishMergedReviews()
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func deleteObsoleteCompilationCache(in cache: URL) async {
        var options = Subprocess.PlatformOptions()
        options.createSession = true
        options.teardownSequence = [.send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero)]
        while !Task.isCancelled {
            do {
                let result = try await Subprocess.run(.path(.init(executable.path)),
                    arguments: ["--delete-obsolete-compilation-cache", cache.path, "--parent-process-id", String(getpid()),
                                "--home-directory", installation.homeDirectory.path],
                    platformOptions: options, output: .string(limit: 64), error: .currentStandardError
                )
                if !Task.isCancelled, !result.terminationStatus.isSuccess {
                    CompilationCacheMaintenance.log("Cache deletion helper exited with \(result.terminationStatus).")
                }
                await settings.sharedCompilerCache.cleanIfNeeded(continuing: result.standardOutput == "continue")
            } catch {
                if !Task.isCancelled {
                    CompilationCacheMaintenance.log("Could not run cache deletion helper (1 error): \(error.localizedDescription).")
                }
            }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func requireJobStorage() async throws {
        if let problem = settings.developmentSigningCleanupError { throw HostSettingsError(problem) }
        guard let storage = settings.operations.storage else { throw HostSettingsError("Runner storage is unavailable.") }
        try await RemoteOperations.requireStorage(storage)
    }

    private func reconcile() async throws {
        do { try settings.refreshPause() }
        catch {
            // The saved policy is already enforced. Publication failures have their own pause
            // error and must not withdraw offers from unrelated native queues.
            print("XcodeHomeRunner could not update queued job visibility: \(error.localizedDescription)")
        }
        guard let root else { return }
        try await requireJobStorage()
        let scan = try RunnerDirectory.scan(root)
        if let unreadable = scan.unreadable.first { throw unreadable.error }
        let removed = try scan.directories.filter { try $0.isRemoved() }
        let requested = try scan.directories.filter { try $0.isHosted() && $0.hasRegistration() && !removed.contains($0) }
        var current: [URL: NativeRunnerFolder] = [:]
        var registeredEnvironmentLabels: Set<String> = []
        var disabled: Set<URL> = []
        var individual: Set<URL> = []
        var problems: [URL: String] = [:]
        let limits = try settings.pool.configuration()
        let environment = settings.runnerEnvironment
        for runner in requested {
            do {
                if try runner.hasIndividualService() { individual.insert(runner.url); continue }
                guard let registration = try runner.jobRegistration() else { continue }
                registeredEnvironmentLabels.formUnion(registration.labels.filter(RunnerEnvironment.isVersionLabel))
                if try !NativeRunnerFolder.enabled(registration, limits: limits, access: settings.xcodeStorageAccess)
                    || runner.unregisteringRepository() != nil {
                    disabled.insert(runner.url)
                    continue
                }
                if let previous = folders[runner.url], previous.registration == registration,
                   environment?.changesRouting(since: lastEnvironment, directory: registration.developerDirectory,
                        registered: Set(registration.labels.filter(RunnerEnvironment.requiresSelectedXcode)),
                        advertised: previous.labels.filter(RunnerEnvironment.requiresSelectedXcode)) != true {
                    current[runner.url] = previous
                } else {
                    current[runner.url] = try NativeRunnerFolder(runner, registration: registration, xcode: try await githubXcode(for: registration))
                }
            } catch { problems[runner.url] = error.localizedDescription }
        }
        try Task.checkCancellation()
        for directory in removed where !settings.github.reservations.contains(directory.url) {
            try await requireJobStorage()
            guard try directory.isRemoved() else { continue }
            try FileManager.default.removeItem(at: directory.url)
            print("Removed \(directory.name).")
        }
        lastEnvironment = environment
        failures = failures.filter { current[$0.key] == folders[$0.key] && current[$0.key] != nil }
        folders = current
        settings.runnerScanError = nil
        settings.registeredEnvironmentLabels = registeredEnvironmentLabels.sorted()
        settings.runners = requested.sorted { $0.name < $1.name }.map { runner in
            let running = settings.github.reservations.contains(runner.url)
            let folder = current[runner.url] ?? slots.values.flatMap(\.values).compactMap(\.selected).first { $0.directory == runner }
            var problem = problems[runner.url] ?? failures[runner.url]?.message
            let paused = folder.map { settings.installation.isPaused(for: $0.workload) } ?? settings.isPaused
            var state: RunnerServiceState = .starting
            if running {
                state = paused ? .finishing : .running
            } else if individual.contains(runner.url) { state = .individualService }
            else if paused || disabled.contains(runner.url) { state = .paused }
            else if let folder {
                let id = folder.registration.repositoryID
                problem = plan.errors[folder.workload]?[id] ?? connectionProblem ?? problem
                if plan.listening[folder.workload]?.contains(id) == true { state = .listening }
            } else if settings.management.coordinator != nil { problem = problem ?? "Waiting for GitHub runner configuration." }
            if !running && problem != nil { state = .failed }
            var row = RunnerSettingsRow.read(runner, state: state, problem: problem)
            row.jobName = folder?.registration.name
            row.jobRepositoryID = folder?.registration.repositoryID
            row.jobWorkload = folder?.workload.rawValue
            return row
        }
    }

    private func report(_ report: NativeReport, to coordinator: HostPairing?) async {
        defer { reporting = nil }
        do {
            if let coordinator {
                let requestedAt = HostLink.clock.now
                let reply = try await coordinator.sendToCoordinator(.nativeReport(report))
                if case .refused(let reason) = reply { throw HostSettingsError(reason) }
                guard case .nativePlan(let response) = reply else { throw HostLinkError.unexpectedReply }
                plan = response
                for group in slots.values {
                    for slot in group.values where slot.coordinator == coordinator {
                        slot.reconcile(plan, requestedAt: requestedAt)
                    }
                }
            } else {
                plan = try await settings.github.nativePlan(report, from: settings.management.hostID)
            }
            reportedCoordinator = coordinator
            reported = report
            connectionProblem = nil
            nextReport = .now.advanced(by: PairedMacs.settingsInterval)
            updateOffers()
        } catch {
            connectionProblem = error.localizedDescription
            withdrawOffers()
        }
    }

    private func updateOffers() {
        guard !stopping, !Task.isCancelled else { return }
        let coordinator = settings.management.coordinator
        let report = NativeReport(service: nativeService, folders: folders.values)
        guard settings.runnerScanError == nil, settings.poolError == nil, settings.developmentSigningCleanupError == nil, scanned else {
            withdrawOffers()
            return
        }
        // A slow status reply must not delay withdrawal when a direct submission claims a slot.
        let changed = coordinator != reportedCoordinator || report != reported
        if reporting == nil && (changed || .now >= nextReport) {
            reporting = Task { await self.report(report, to: coordinator) }
        }
        guard !changed, !settings.isPaused, connectionProblem == nil else {
            withdrawOffers()
            return
        }
        for kind in RunnerWorkload.allCases {
            let status = kind == .simulator ? settings.poolStatus : settings.additionalPoolStatus[kind.rawValue]
            let idle = folders.values.filter {
                $0.workload == kind && !settings.github.reservations.contains($0.directory.url)
            }
            let choices = settings.installation.isPaused(for: kind) ? [] : NativeRunnerSlot.choices(idle, status: status, failures: failures)
            var index = 0
            for number in 0..<(status?.configuration.maximumConcurrentJobs ?? 0) {
                let previous = slots[kind]?[number]
                if previous?.selected != nil || previous?.finishing == true { continue }
                let candidates = index < choices.count ? choices[index] : [:]
                index += 1
                if let previous {
                    if previous.folders != candidates { previous.task?.cancel() }
                } else if !candidates.isEmpty {
                    let slot = NativeRunnerSlot(service: nativeService, workload: kind, number: number, coordinator: coordinator, folders: candidates)
                    slots[kind, default: [:]][number] = slot
                    slot.task = Task {
                        defer { slots[kind]?[number] = nil }
                        await run(slot)
                    }
                }
            }
            for (number, slot) in slots[kind] ?? [:] where !slot.finishing && slot.selected == nil && number >= (status?.configuration.maximumConcurrentJobs ?? 0) {
                slot.task?.cancel()
            }
        }
    }

    private func withdrawOffers() {
        for group in slots.values {
            for slot in group.values where !slot.finishing && slot.selected == nil { slot.task?.cancel() }
        }
    }

    private func validate(_ folder: NativeRunnerFolder) async throws {
        try await requireJobStorage()
        let current = try await githubXcode(for: folder.registration)
        let updated = try NativeRunnerFolder(folder.directory, registration: folder.registration, xcode: current)
        guard updated == folder else {
            folders[folder.directory.url] = updated
            withdrawOffers()
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private func run(_ slot: NativeRunnerSlot) async {
        let job: GitHubRunnerJob
        do {
            job = try await slot.receive(on: settings, validate: validate)
        } catch {
            slot.release(on: settings, after: error, failures: &failures)
            return
        }
        guard let folder = slot.selected else { return }
        let directory = folder.directory
        let name = folder.registration.name
        let trace = GitHubJobTimeline.Context(timeline: githubTimeline, repositoryID: job.repositoryID,
                                             workload: folder.workload, listener: .init(name: name))
        let audit = RunnerAudit(job: job, slot: slot.offer.number, workload: folder.workload.rawValue,
                                coordinator: slot.coordinator?.id, installation: installation, settings: settings)
        let location = slot.coordinator?.id ?? settings.management.hostID
        @MainActor func record(_ event: GitHubJobTimeline.Event, _ outcome: GitHubJobTimeline.Outcome? = nil) {
            trace.record(event) {
                $0.dispatchID = job.id
                $0.macID = location
                $0.runnerID = job.runnerID
                $0.outcome = outcome
            }
        }
        failures[directory.url] = nil
        let endActivity = RunActivity.begin()
        var failure: NativeRunnerFolder.Failure?
        let measurements = GitHubBuildCache(runnerDirectory: directory.url)
        do {
            try await slot.run(audit: audit, withdrawn: { self.plan.withdrawn.contains(job.id) }, worker: {
                guard let group = self.serviceGroups[directory.name] else { return false }
                return try Self.jobWorker(inGroup: group) != nil
            }, observed: { record(.workerObserved) }) { descriptor in
                let pinned = folder.pinnedDeveloperDirectory
                try await self.requireJobStorage()
                let runtime = try await folder.jobRuntime(installation: self.installation, jobBin: measurements?.path,
                                                          swiftBuild: job.swiftBuild)
                if pinned != nil { try await self.validate(folder) }
                let cache = self.settings.sharedCompilerCache
                let session = CompilerJobSession { run in
                    let id = CompilerJobID(run: run, runner: job.runnerID, name: name)
                    return await cache.open(repository: job.repositoryID, isPublic: false, job: id)
                }
                let service = await session.serve(repository: job.repositoryID, storage: self.settings.operations.storage)
                defer {
                    withExtendedLifetime(service) {}
                }
                let signing = try? NativeSigningSocket()
                async let _: Void = signing?.serve(job: job, coordinator: slot.coordinator, settings: self.settings) ?? ()
                let development = folder.workload == .macOS && job.developmentSigning != nil ? try NativeSigningSocket() : nil
                async let _: Void = development?.serveDevelopment({
                    .actions(repository: job.repositoryID, runner: job.runnerID, dispatch: job.id, workerObserved: slot.workerObserved)
                }, on: self.settings, coordinator: slot.coordinator, runner: self.settings.management.name) ?? ()
                let launched: Result<Void, any Error>
                do {
                    try await self.launchJob(runtime, name: directory.name, configuration: job.jit, jobStorage: slot.jobStorage,
                                         slot: descriptor, cache: service, signing: signing?.path, development: try job.developmentSigning?.connection(to: development?.path),
                                         pinnedDeveloperDirectory: pinned,
                                         measurements: measurements, repository: job.repositoryID, swiftBatchCount: job.swiftBatchCount, swiftBuild: job.swiftBuild,
                                         audit: audit, launched: { record(.runnerLaunched) })
                    launched = .success(())
                } catch { launched = .failure(error) }
                await session.finish()
                try launched.get()
            }
            record(.admissionEnded, .finished)
        } catch {
            if !plan.withdrawn.contains(job.id) { failure = slot.recordFailure(error, in: &failures) }
            record(.admissionEnded, failure == nil ? .cancelled : .failed)
        }
        slot.finishing = true
        do {
            try await slot.finish(job, error: failure?.message, usage: measurements?.usage(), on: settings, releasingSlot: {
                slot.release(on: self.settings)
                endActivity()
                audit.cleanedUp()
            }) { request in
                guard let coordinator = slot.coordinator else { throw HostLinkError.unexpectedReply }
                return try await coordinator.sendToCoordinator(request, timeout: PairedMacs.changeTimeout)
            }
        } catch {
            if !Task.isCancelled {
                failures[directory.url] = .init(message: error.localizedDescription, failedAt: failures[directory.url]?.failedAt)
            }
        }
    }

    /// The worker process that the official runner in a service's process group started for the job that it runs.
    private nonisolated static func jobWorker(inGroup identifier: Int32) throws -> Int32? {
        try groupMembers(identifier).first { member in
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            // A worker that ended stays listed until the runner collects its status.
            guard proc_pidinfo(member, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size, info.pbsi_status != UInt32(SZOMB) else {
                return false
            }
            return withUnsafeBytes(of: info.pbsi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == "Runner.Worker"
        }
    }

    private nonisolated static func cleanUpServiceGroupAfterExit(_ identifier: Int32) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let source = DispatchSource.makeProcessSource(identifier: identifier, eventMask: .exit, queue: .global())
            source.setEventHandler {
                // Subprocess retains the zombie until this body returns, preventing PID/group reuse.
                let result = kill(-identifier, SIGKILL)
                let code = errno
                source.setEventHandler(handler: nil)
                source.cancel()
                do {
                    if result != 0 && code != ESRCH {
                        // macOS reports EPERM for a group containing only unreaped zombies.
                        if try code != EPERM || groupHasLiveProcesses(identifier) {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                        }
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            source.resume()
        }
    }

    private nonisolated static func groupHasLiveProcesses(_ identifier: Int32) throws -> Bool {
        for member in try groupMembers(identifier) {
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            let read = proc_pidinfo(member, PROC_PIDT_SHORTBSDINFO, 0, &info, size)
            if read == size {
                if info.pbsi_pgid == UInt32(identifier) && info.pbsi_status != UInt32(SZOMB) { return true }
            } else if errno != ESRCH {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        return false
    }

    /// The processes in a process group, with those that already exited and were not reaped.
    private nonisolated static func groupMembers(_ identifier: Int32) throws -> [Int32] {
        let estimatedBytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(identifier), nil, 0)
        guard estimatedBytes > 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var members = [Int32](repeating: 0, count: Int(estimatedBytes) / MemoryLayout<Int32>.stride)
        var count: Int32
        repeat {
            errno = 0
            count = members.withUnsafeMutableBytes {
                proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(identifier), $0.baseAddress, Int32($0.count))
            }
            guard count > 0 || errno == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if Int(count) < members.count * MemoryLayout<Int32>.stride { break }
            members += members
        } while true
        return Array(members.prefix(Int(count) / MemoryLayout<Int32>.stride))
    }

    private func githubXcode(for registration: RunnerDirectory.JobRegistration) async throws -> RunnerEnvironment.Xcode? {
        guard let directory = registration.developerDirectory,
              registration.labels.contains(where: RunnerEnvironment.requiresSelectedXcode) else { return nil }
        do {
            return try await RunnerEnvironment.probeXcode(
                in: directory, includeRuntimes: registration.labels.contains(where: RunnerEnvironment.isSimulatorLabel)
            )
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func launchJob(_ directory: URL, name: String, configuration: String, jobStorage: HostInstallation.Storage?,
                           slot: Int32, cache: CompilerService?, signing: String?, development: String?, pinnedDeveloperDirectory: String?,
                           measurements: GitHubBuildCache?, repository: Int, swiftBatchCount: Int?, swiftBuild: SwiftBuildRelease?, audit: RunnerAudit,
                           launched: @MainActor @Sendable () -> Void) async throws {
        try await requireJobStorage()
        let log = logs.appending(path: name + ".log")
        let descriptor = open(log.path(percentEncoded: false), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            print("Could not open log for \(name): \(NSError(domain: NSPOSIXErrorDomain, code: Int(errno))).")
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(descriptor) }
        var options = Subprocess.PlatformOptions()
        // The official updater searches for its Node process by the service's process group.
        options.processGroupID = 0
        // Helpers retain this same open-file lock until their services finish shutting down.
        var sockets: [Int32] = [-1, -1]
        let reporting = socketpair(AF_UNIX, SOCK_DGRAM, 0, &sockets) == 0
        defer {
            if reporting {
                audit.statusDescriptor = nil
                ListenerReport.read(from: sockets[0], into: audit)
                for socket in sockets { close(socket) }
            }
        }
        if reporting { audit.statusDescriptor = sockets[0] }
        options.inheritHostDescriptors(lockDescriptor, reporting ? sockets[1] : nil)
        options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(50))]
        var jobEnvironment = environment
        if let jobStorage {
            try await RemoteOperations.requireStorage(jobStorage)
            jobEnvironment = installation.environment(for: jobStorage, hostExecutable: executable, cacheStorage: settings.operations.storage)
        }
        if let swiftBuild {
            try swiftBuild.configure(&jobEnvironment, in: installation.hostRoot)
        }
        if let cache, jobEnvironment["ACTIONS_RUNNER_HOOK_JOB_STARTED"] == nil,
           ProcessInfo.processInfo.environment["ACTIONS_RUNNER_HOOK_JOB_STARTED"] == nil {
            jobEnvironment[CompilerService.variable] = cache.socket.path
            jobEnvironment["ACTIONS_RUNNER_HOOK_JOB_STARTED"] = cache.startHook.path
        }
        installation.configureGitTransport(in: &jobEnvironment)
        var lease: (handle: FileHandle, recordUse: @Sendable () -> Void)?
        if let measurements, let storage = settings.operations.storage {
            let directory = storage.compilationCacheDirectory.appending(component: String(repository))
            let maintenance = CompilationCacheMaintenance(directory: storage.compilationCacheDirectory, storage: storage)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                await maintenance.stageBeforeBuild(directory)
                lease = try maintenance.reserve(directory)
            } catch {
                CompilationCacheMaintenance.log("Could not lease the GitHub compilation cache: \(error.localizedDescription)")
            }
            jobEnvironment["XCODE_XCCONFIG_FILE"] = ProcessInfo.processInfo.environment["XCODE_XCCONFIG_FILE"]
            measurements.configure(&jobEnvironment, cache: lease == nil ? nil : directory,
                                   socket: jobEnvironment[CompilerService.variable] == nil ? nil : cache?.socket,
                                   swiftBatchCount: swiftBatchCount)
        }
        defer {
            if measurements?.usedManagedCache == true { lease?.recordUse() }
            withExtendedLifetime(lease) {}
        }
        if let pinnedDeveloperDirectory {
            jobEnvironment["DEVELOPER_DIR"] = pinnedDeveloperDirectory
            jobEnvironment["XCODE_RUNNER_GITHUB_XCODE_PINNED"] = "1"
        } else {
            // A shell job can still run when saved Xcode settings are unreadable.
            let jobXcode = try? settings.optionsForJobs().values(for: .environment)["DEVELOPER_DIR"]
            jobEnvironment["DEVELOPER_DIR"] = jobXcode ?? (try? installation.developerDirectory()?.path(percentEncoded: false))
        }
        jobEnvironment["XCODE_HOME_SIGNING_SOCKET"] = signing
        jobEnvironment[DevelopmentSigningStatus.variable] = development
        jobEnvironment["ACTIONS_RUNNER_INPUT_JITCONFIG"] = configuration
        defer { serviceGroups[name] = nil }
        let helper = Subprocess.Configuration(
            executable: .path(.init(executable.path(percentEncoded: false))),
            arguments: .init([
                "--service-directory", directory.path(percentEncoded: false),
                "--parent-process-id", String(getpid()),
                "--ownership-descriptor", String(lockDescriptor),
                "--job-slot-descriptor", String(slot),
            ] + (reporting ? ["--listener-status-descriptor", String(sockets[1])] : [])),
            environment: .inherit.updating(Dictionary(uniqueKeysWithValues: jobEnvironment.map {
                (Subprocess.Environment.Key(stringLiteral: $0.key), Optional($0.value))
            })),
            workingDirectory: .init(directory.path(percentEncoded: false)),
            platformOptions: options
        )
        let result = try await helper.run(
            inheritingSlot: slot, input: .none,
            output: .fileDescriptor(.init(rawValue: descriptor), closeAfterSpawningProcess: false),
            error: .fileDescriptor(.init(rawValue: descriptor), closeAfterSpawningProcess: false)
        ) { execution in
            let group = execution.processIdentifier.value
            self.serviceGroups[name] = group
            launched()
            do { try await Self.cleanUpServiceGroupAfterExit(group) }
            catch { audit.cleanupFailed = true; throw error }
        }
        switch result.terminationStatus {
        case .exited(let status): audit.helperStatus = status
        case .signaled(let signal): audit.helperSignal = signal
        }
        guard result.terminationStatus == .exited(0) else {
            throw HostSettingsError("GitHub runner \(name) ended with \(result.terminationStatus). See \(log.path).")
        }
    }
}
