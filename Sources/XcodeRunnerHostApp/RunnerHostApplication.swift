import AppKit
import ArgumentParser
import Darwin
import CompilerCacheKit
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
        abstract: "Manage GitHub Actions runners, run jobs, or connect a dashboard to a manager."
    )

    @Option(help: .hidden) var homeDirectory: String?
    /// Runs the XcodeHomeRunner service. The installed LaunchAgent passes this; opening the app without it shows a dashboard.
    @Flag(help: .hidden) var host = false
    @Flag(help: .hidden) var settingsService = false
    /// The embedded app has access to its pairing in the Keychain. The CLI needs only the manager's ID.
    @Option(help: .hidden) var jobOptionsOwner: String?
    @Option(help: .hidden) var fetchPackage: String?
    @Option(help: .hidden) var packageManager: String?
    @Option(help: .hidden) var packageRoot: String?
    @Option(help: .hidden) var deleteObsoleteCompilationCache: String?

    @Option(help: .hidden) var serviceDirectory: String?
    @Option(help: .hidden) var parentProcessID: Int32?
    @Option(help: .hidden) var ownershipDescriptor: Int32?
    @Option(help: .hidden) var jobSlotDescriptor: Int32?

    /// Sends the checkout through the dashboard's pairing, which belongs to the signed app.
    @Flag(help: .hidden) var runOnHost = false
    /// This Mac's folder for the operation's log and result bundle.
    @Option(help: .hidden) var outputDirectory: String?
    @Option(help: .hidden) var repositoryEnvironment: String?
    /// Additional checkout paths sent by the dashboard, alongside Git's file selection.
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
        // A LaunchAgent written before dashboards passes only this flag. Starting a dashboard for it would leave the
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
    /// `--service-directory`, a build or test through the paired manager when launched with `--run-on-host`, and a command
    /// that reads or changes a service when launched with `--control`. Opened without them, the app starts the service that
    /// the installer set up on this Mac, or opens the dashboard for its paired manager when this Mac has none.
    @MainActor public static func main() {
        main(authorization: nil, transport: { try await URLSession.shared.data(for: $0) })
    }

    package typealias Authorization = @MainActor @Sendable (Int, GitHubRunnerAccess) async throws -> GitHubRunnerScaleSet.Grant?
    package typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    @MainActor package static func main(authorization: Authorization?, transport: @escaping Transport) {
        do {
            let options = try HostOptions.parse(HostOptions.ownArguments(in: Array(CommandLine.arguments.dropFirst())))
            if let json = options.fetchPackage {
                guard let id = options.packageManager, let manager = UUID(uuidString: id), let root = options.packageRoot else {
                    throw ValidationError("A package fetch requires a manager and an XcodeHomeRunner installation.")
                }
                let fetch = try JSONDecoder().decode(PackageFetch.self, from: Data(json.utf8))
                Task {
                    do {
                        try await fetch.run(manager: manager, root: URL(filePath: root), input: .standardInput, output: .standardOutput)
                        Darwin.exit(EXIT_SUCCESS)
                    } catch { HostOptions.exit(withError: error) }
                }
                dispatchMain()
            }
            if let root = options.jobOptionsOwner {
                let store = KeychainSecretStore.managingHost(hostRoot: URL(filePath: root))
                let pairing = try store.read().map { try JSONDecoder().decode(HostManagement.Record.self, from: $0) }
                try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(pairing?.manager?.id))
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
                        try CompilationCacheMaintenance(directory: storage.compilationCacheDirectory, storage: storage).deleteStaged()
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
                let service = RunnerService(directory: URL(filePath: directory), parent: parent, ownership: ownership, slot: slot)
                service.start()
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
                        repositoryEnvironment: options.repositoryEnvironment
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
            if !options.host {
                guard let label = Bundle.main.bundleIdentifier, hasInstalledHost(label, in: installation) else {
                    let application = NSApplication.shared
                    // Only the pairings are kept, in the Keychain: a dashboard creates nothing under the service's folders.
                    let dashboard = Dashboard(pairing: PairedMacs(dashboardOf: installation))
                    application.delegate = dashboard
                    withExtendedLifetime(dashboard) { application.run() }
                    return
                }
                // The service process handles AppKit launch and notifications. If launchd cannot
                // start it, this process takes over without the settings service.
                if startInstalledHost(label) {
                    if options.homeDirectory == nil { DashboardLogin.retireLoginItemForHost() }
                    return
                }
            }
            if options.settingsService, options.homeDirectory == nil { DashboardLogin.retireLoginItemForHost() }
            let application = NSApplication.shared
            let host = try RunnerHost(installation: installation, settingsService: options.settingsService, authorization: authorization, transport: transport)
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

private extension Subprocess.PlatformOptions {
    mutating func inheritOwnership(_ descriptors: Int32...) {
        preSpawnProcessConfigurator = { _, actions in
            for descriptor in descriptors {
                let code = posix_spawn_file_actions_addinherit_np(&actions, descriptor)
                if code != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            }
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

    func start() {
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
                options.inheritOwnership(ownership, slot)
                options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(35))]
                let serviceOptions = options
                let directory = self.directory
                let result = try await HostExecutionPool.withGitHubJob(slot: slot) { job in
                    try await Subprocess.run(
                        .path("/bin/bash"),
                        arguments: .init([directory.appending(path: "runsvc.sh").path]),
                        environment: .inherit.updating(["ACTIONS_RUNNER_SVC": "1", "XCODE_RUNNER_GITHUB_JOB": .init(job)]),
                        workingDirectory: .init(directory.path(percentEncoded: false)),
                        platformOptions: serviceOptions,
                        output: .currentStandardOutput,
                        error: .currentStandardError
                    ).terminationStatus
                }
                if case .exited(let code) = result { status = code }
                print("Official runner service ended with \(result).")
            } catch {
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

/// The manager supplies the same repository backlog to each Mac. Only a Mac with an eligible
/// pool waiter advertises a slot for a known job. GitHub chooses the eventual worker assignment.
@MainActor @Observable final class GitHubJobCapacity {
    private(set) var offered: Set<String> = []
    private(set) var eligibleSlots = 0
    var labels: [String: Set<String>] = [:]
    var queues: [Int: [GitHubQueuedJob]] = [:] {
        didSet {
            let queuedIDs = Set(queues.values.flatMap { $0.map(\.id) })
            retries = retries.filter { queuedIDs.contains($0.key) }
        }
    }
    struct Candidate {
        let job: GitHubQueuedJob
        let waiter: HostExecutionPool.WaitingJob
        let priorityAt: Date
        var advertisedAt: ContinuousClock.Instant?
    }
    private(set) var candidates: [String: Candidate] = [:]
    var waits: [String: GitHubRunnerScaleSet.Waits] = [:]

    // REST IDs differ from scale set request IDs. Match the same run and name as takeCandidate,
    // even when the snapshot predicted another listener for this offer.
    private func held(_ job: GitHubQueuedJob) -> Bool {
        waits.values.contains { $0.contains(job) }
    }

    func withdrawHeldJobs(for name: String) {
        candidates = candidates.filter { !held($0.value.job) }
        if discoveryTurn?.name == name { discoveryTurn = nil }
    }

    // A failed offer goes behind work already waiting. Keep this rank across REST refreshes
    // while the same job remains queued, including when several sets cannot receive it.
    private var retries: [Int64: (at: Date, listener: String)] = [:]
    private var admitting: Set<String> = []
    private(set) var discoveryTurn: (name: String, waiter: HostExecutionPool.WaitingJob, requestedAt: Date)?
    private var probeStarted: ContinuousClock.Instant?
    private var nextProbe = ContinuousClock.now
    private var previousProbe: String?

    func takeDiscoveryTurn(for name: String) -> (waiter: HostExecutionPool.WaitingJob, requestedAt: Date)? {
        guard let turn = discoveryTurn, turn.name == name else { return nil }
        discoveryTurn = nil
        return (turn.waiter, turn.requestedAt)
    }

    func takeCandidate(for name: String, runID: Int64? = nil, jobName: String? = nil) -> Candidate? {
        offered.remove(name)
        admitting.insert(name)
        guard let candidate = candidates.removeValue(forKey: name),
              runID == nil || runID == candidate.job.runID, jobName == nil || jobName == candidate.job.name else { return nil }
        retries[candidate.job.id] = (Date(), name)
        return candidate
    }

    func finishedSession(_ name: String) {
        admitting.remove(name)
        offered.remove(name)
    }

    func disconnected(_ name: String) {
        if discoveryTurn?.name == name { discoveryTurn = nil }
        labels[name] = nil
        candidates[name] = nil
        admitting.remove(name)
        offered.remove(name)
    }

    private func priority(_ job: GitHubQueuedJob) -> Date { max(job.requestedAt, retries[job.id]?.at ?? job.requestedAt) }

    private func precedes(_ first: GitHubQueuedJob, _ second: GitHubQueuedJob) -> Bool {
        let lhs = priority(first), rhs = priority(second)
        return lhs == rhs ? GitHubQueuedJob.oldestFirst(first, second) : lhs < rhs
    }

    /// Keep older jobs in the matching when a more constrained sibling needs their listener.
    private func match(_ jobs: [GitHubQueuedJob], to names: [String]) -> [String: GitHubQueuedJob] {
        var selected: [String: GitHubQueuedJob] = [:]
        func place(_ job: GitHubQueuedJob, visiting: inout Set<String>) -> Bool {
            let required = Set(job.labels.map { $0.lowercased() })
            var matching = names.filter { required.isSubset(of: labels[$0, default: []]) }
            if let previous = retries[job.id]?.listener, let index = matching.firstIndex(of: previous) {
                matching = Array(matching.dropFirst(index + 1) + matching.prefix(index + 1))
            }
            if let free = matching.first(where: { selected[$0] == nil }) {
                selected[free] = job
                return true
            }
            for name in matching where visiting.insert(name).inserted {
                if let previous = selected[name], place(previous, visiting: &visiting) {
                    selected[name] = job
                    return true
                }
            }
            return false
        }
        for job in jobs.sorted(by: { precedes($0, $1) }) {
            if selected.count == names.count { break }
            var visiting: Set<String> = []
            _ = place(job, visiting: &visiting)
        }
        return selected
    }

    func withdrawOffers() {
        candidates.removeAll()
        discoveryTurn = nil
        discovery = []
        eligibleSlots = 0
        offered = []
    }

    func schedule(listening: [Int: [String]], occupied: [Int: [String]] = [:], pool: HostExecutionPool, freeSlots: Int, waitingJobs: Int, enabled: Bool,
                  now: ContinuousClock.Instant = .now) async throws {
        guard enabled else { withdrawOffers(); return }
        for (name, candidate) in candidates {
            if let start = candidate.advertisedAt, now - start >= .seconds(10) {
                retries[candidate.job.id] = (Date(), name)
            }
        }
        var selected: [String: GitHubQueuedJob] = [:]
        for repo in Set(listening.keys).union(occupied.keys) {
            var names = listening[repo, default: []].filter { labels[$0] != nil && !admitting.contains($0) }.sorted()
            if freeSlots <= 0 {
                // Queue the next run before this worker releases its slot to a younger local caller.
                names += occupied[repo, default: []].filter { labels[$0] != nil }.sorted()
            }
            selected.merge(match(queues[repo, default: []].filter { !held($0) }, to: names)) { _, new in new }
        }
        candidates = candidates.filter { name, candidate in
            selected[name]?.id == candidate.job.id && candidate.priorityAt == priority(candidate.job)
        }
        for (name, job) in selected.sorted(by: { precedes($0.value, $1.value) }) where candidates[name] == nil {
            let priorityAt = priority(job)
            let waiter = try await pool.enqueue(requestedAt: priorityAt)
            guard labels[name] != nil, !held(job) else { continue }
            candidates[name] = Candidate(job: job, waiter: waiter, priorityAt: priorityAt)
        }
        // A snapshot may be unavailable, or a job may have queued since it was read. Give other
        // listeners a turn ahead of a failed candidate's retry or a later local submission.
        let discoverable = listening.values.flatMap { $0 }
            .filter { labels[$0] != nil && !admitting.contains($0) && candidates[$0] == nil && waits[$0]?.deadline == nil }.sorted()
        if let turn = discoveryTurn,
           !discoverable.contains(turn.name) || (probeStarted.map { now - $0 >= .seconds(6) } ?? false) {
            discoveryTurn = nil
            nextProbe = now.advanced(by: .seconds(6))
        }
        if discoveryTurn == nil, (waitingJobs > 0 || !candidates.isEmpty || freeSlots <= 0), !discoverable.isEmpty, now >= nextProbe {
            let name = previousProbe.flatMap { last in discoverable.first { $0 > last } } ?? discoverable[0]
            let date = Date()
            let waiter = try await pool.enqueue(requestedAt: date)
            if labels[name] != nil, !admitting.contains(name), waits[name]?.deadline == nil {
                discoveryTurn = (name, waiter, date)
                previousProbe = name
                probeStarted = nil
            }
        }
        let eligible = candidates.isEmpty && discoveryTurn == nil && waitingJobs == 0 ? [] : try await pool.eligibleWaitingJobs()
        var known: Set<String> = []
        for (name, candidate) in candidates {
            if !admitting.contains(name), eligible.contains(candidate.waiter.identifier) {
                known.insert(name)
                candidates[name]?.advertisedAt = candidate.advertisedAt ?? now
            } else { candidates[name]?.advertisedAt = nil }
        }
        if let turn = discoveryTurn, eligible.contains(turn.waiter.identifier) {
            known.insert(turn.name)
            probeStarted = probeStarted ?? now
        }
        let unranked = listening.mapValues { names in
            names.filter { labels[$0] != nil && candidates[$0] == nil && $0 != discoveryTurn?.name && !admitting.contains($0) }
        }
        update(listening: unranked, freeSlots: max(0, freeSlots - eligible.count), now: now)
        eligibleSlots += known.count
        offered = discovery.union(known)
    }

    private var discovery: Set<String> = []
    private var nextName: String?
    private var rotateAt = ContinuousClock.now

    func update(listening: [Int: [String]], freeSlots: Int, now: ContinuousClock.Instant = .now) {
        eligibleSlots = max(0, freeSlots)
        let repositories = listening.keys.sorted().map { listening[$0, default: []].sorted() }
        let names = (0..<(repositories.map(\.count).max() ?? 0)).flatMap { index in
            repositories.compactMap { $0.indices.contains(index) ? $0[index] : nil }
        }
        let count = min(max(0, freeSlots), names.count)
        if count == 0 { discovery = []; offered = []; return }
        if now < rotateAt, discovery.count == count, discovery.isSubset(of: names) { offered = discovery; return }
        let index = nextName.flatMap { names.firstIndex(of: $0) } ?? 0
        let round = names[index...] + names[..<index]
        discovery = Set(round.prefix(count))
        offered = discovery
        nextName = names[(index + count) % names.count]
        rotateAt = now.advanced(by: .seconds(6))
    }
}

extension GitHubRunnerScaleSet {
    @MainActor func runNativeJob(
        name: String, workFolder: String, registered: (Int) -> Void,
        beginActivity: RunActivity.Begin = RunActivity.begin, launch: (String, Int) async throws -> Void
    ) async throws {
        let endActivity = beginActivity()
        defer { endActivity() }
        let configuration = try await configuration(name: name, workFolder: workFolder)
        registered(configuration.runner.id)
        do {
            try await launch(configuration.encodedJITConfig, configuration.runner.id)
        } catch {
            let original = error
            do { try await Task { try await removeRunner(configuration.runner.id) }.value }
            catch { throw HostSettingsError("\(original.localizedDescription) Could not remove the GitHub job runner: \(error.localizedDescription)") }
            throw original
        }
        try await removeRunner(configuration.runner.id)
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
    private let logs: URL
    private let githubTimeline: GitHubJobTimeline
    private let lockDescriptor: Int32
    private let executable: URL
    private let installation: HostInstallation
    private var environment: [String: String] = [:]
    private struct HostedRunner {
        let task: Task<Void, Never>
        let registration: RunnerDirectory.JobRegistration
        var state: RunnerServiceState
        var problem: String?
    }
    private var runners: [URL: HostedRunner] = [:]
    private var serviceGroups: [String: Int32] = [:]
    private var githubCapacity: [RunnerWorkload: GitHubJobCapacity] { settings.githubCapacity }
    private let authorization: RunnerHostApplication.Authorization
    private let transport: RunnerHostApplication.Transport
    private let settings: HostSettingsModel
    private var settingsServer: HostSettingsServer?
    private var statusItem: NSStatusItem?
    private let poolMenuItem = NSMenuItem(title: "Checking execution pool…", action: nil, keyEquivalent: "")
    private var windowController: NSWindowController?
    private var statusObservation: PortableObservationTracking.Token?
    private let dashboardPairing: PairedMacs
    private var monitoring: Task<Void, Never>?
    private var virtualMachines: Task<Void, Never>?
    private var vmShutdown: AsyncStream<Void>?
    private var queueReads: [Int: Task<Void, Never>] = [:]
    private var nextQueueRead: [Int: ContinuousClock.Instant] = [:]
    private var poolMonitoring: Task<Void, Never>?
    private var simulatorMaintenance: Task<Void, Never>?
    private var resourceMonitoring: Task<Void, Never>?
    private var jobStorageMonitoring: Task<Void, Never>?
    private var volumeMonitoring: Task<Void, Never>?
    private var githubMonitoring: Task<Void, Never>?
    private var remoteOperationMaintenance: Task<Void, Never>?
    private var compilationCacheMaintenance: Task<Void, Never>?
    private var storagePreparation: (task: Task<Void, Never>, completion: AsyncStream<Void>)?
    private var storageWarning: Task<Void, Never>?
    private var signals: [any DispatchSourceSignal] = []
    private var stopping = false
    private var restartsAfterStopping = false
    private var stopped = false
    private var terminationReplyPending = false
    private var quitRequested = false

    init(installation: HostInstallation, settingsService: Bool, authorization: RunnerHostApplication.Authorization?, transport: @escaping RunnerHostApplication.Transport) throws {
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
        self.transport = transport
        self.authorization = authorization ?? { id, access in
            switch try await settings.github.runnerAdmission(repositoryID: id, access: access) {
            case .runnerGrant(let grant): return grant
            case .completed where access != .connect: return nil
            default: throw HostLinkError.unexpectedReply
            }
        }
        dashboardPairing = PairedMacs(dashboardOf: installation)
        settings.management.attachDashboard(dashboardPairing)
        super.init()
        // Recover unfinished submissions as soon as this process holds the installation lock.
        _ = settings.operations.history
        settings.github.queueTimeline = githubTimeline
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
        RunNotifications.install(for: dashboardPairing)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStatusItem()
        settingsServer?.start()
        settings.management.start()
        settings.managedMacs.start()
        dashboardPairing.dashboardJobs.notifications?.didFinishLaunching { [weak self] in self?.openRun($0) }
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
            self, selector: #selector(dashboardHostChanged(_:)), name: HostControl.dashboardHostChangedNotification,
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
                await settings.github.preparePackageAccess()
                try Task.checkCancellation()
                let storage = try await waitForStorageForLaunch()
                try Task.checkCancellation()
                environment = installation.environment(for: storage, hostExecutable: executable)
                root = installation.runnersRoot(for: storage).resolvingSymlinksInPath()
                settings.storageDidBecomeAvailable(storage)
                settings.hostState = .running
                startRunnerMonitoring()
                jobStorageMonitoring = Task {
                    while !Task.isCancelled {
                        settings.jobStorage = await RunnerStorageSample.read(in: storage.directory)
                        do { try await Task.sleep(for: RunnerStorageSample.interval) } catch { return }
                    }
                }
                let cache = storage.compilationCacheDirectory
                let maintenance = CompilationCacheMaintenance(directory: cache, storage: storage)
                compilationCacheMaintenance = Task {
                    async let staging: Void = maintenance.watchForObsoleteGenerations()
                    async let deletion: Void = deleteObsoleteCompilationCache(in: cache)
                    _ = await (staging, deletion)
                }
                remoteOperationMaintenance = Task {
                    while !Task.isCancelled {
                        await settings.sharedCompilerCache.cleanIfNeeded()
                        await settings.operations.recoverLeftovers()
                        await settings.distribution.maintain()
                        do { try await Task.sleep(for: .seconds(300)) } catch { break }
                    }
                }
                githubMonitoring = Task {
                    await settings.github.restore()
                    while !Task.isCancelled {
                        await settings.github.preparePackageAccess()
                        guard !Task.isCancelled else { break }
                        if !settings.isApplyingPoolConfiguration { await settings.github.synchronize() }
                        do { try await Task.sleep(for: .seconds(300)) }
                        catch { break }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                settings.storagePreparationFailed(error)
                print("Runner storage preparation failed: \(error)")
                showWindow { $0.model.showThisMac() }
            }
        }
        storagePreparation = (prepareStorage, storageCompletion)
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
            var previousOffers: [String: GitHubJobTimeline.Entry] = [:]
            var lastRecorded: [RunnerWorkload: (GitHubJobTimeline.PoolSample, ContinuousClock.Instant)] = [:]
            while !Task.isCancelled {
                await settings.refreshPoolStatus()
                for (kind, offers) in githubCapacity {
                    var listening: [Int: [String]] = [:]
                    var occupied: [Int: [String]] = [:]
                    for runner in runners.values where (runner.registration.workloadLabel.flatMap(RunnerWorkload.init(rawValue:)) ?? .simulator) == kind {
                        let registration = runner.registration
                        if runner.state == .listening { listening[registration.repositoryID, default: []].append(registration.name) }
                        if runner.state == .running { occupied[registration.repositoryID, default: []].append(registration.name) }
                    }
                    let status = kind == .simulator ? settings.poolStatus : settings.additionalPoolStatus[kind.rawValue]
                    let freeSlots: Int
                    if let status, !settings.isPaused {
                        freeSlots = status.freeSlots
                    } else { freeSlots = 0 }
                    for repo in Set(listening.keys).union(occupied.keys) { refreshQueue(repo) }
                    var unreadable = settings.poolError != nil
                    do {
                        try await offers.schedule(listening: listening, occupied: occupied, pool: kind.pool(in: settings.pool), freeSlots: freeSlots,
                            waitingJobs: status?.waitingJobCount ?? 0, enabled: !settings.isPaused && (status?.configuration.maximumConcurrentJobs ?? 0) > 0)
                    } catch {
                        // A fresh pool inspection is required before advertising another slot.
                        offers.withdrawOffers()
                        unreadable = true
                        print("Could not read waiting jobs for \(kind.rawValue): \(error.localizedDescription)")
                    }
                    for (repo, names) in listening {
                        for name in names {
                            guard offers.offered.contains(name) else { previousOffers[name] = nil; continue }
                            let ticket = offers.candidates[name]
                            let candidate = ticket?.job
                            let probe = offers.discoveryTurn
                            let reason: String
                            if let ticket { reason = ticket.priorityAt == ticket.job.requestedAt ? "oldestEligible" : "retryAfterUnmatched" }
                            else { reason = probe?.name == name ? "discoveryTurn" : "idleDiscovery" }
                            let previous = previousOffers[name]
                            guard previous?.candidateJobID != candidate?.id || previous?.prioritySource != reason else { continue }
                            let entry = GitHubJobTimeline.Entry(event: .capacityOffered, workload: kind.rawValue,
                                repositoryID: repo, listener: .init(name: name), workflowRunID: candidate?.runID,
                                requestedAt: candidate?.requestedAt ?? (probe?.name == name ? probe?.requestedAt : nil),
                                priorityAt: ticket?.priorityAt, prioritySource: reason, candidateJobID: candidate?.id, queueTime: candidate?.queuedAt)
                            githubTimeline.record(entry)
                            previousOffers[name] = entry
                        }
                    }
                    let state: GitHubJobTimeline.PoolSample.State
                    if settings.isPaused { state = .paused }
                    else if unreadable { state = .unreadable }
                    else if let status {
                        if status.configuration.maximumConcurrentJobs == 0 { state = .disabled }
                        else if status.waitingJobCount > 0 { state = .queuedWork }
                        else if freeSlots <= 0 { state = .full }
                        else { state = .available }
                    } else { state = .unconfigured }
                    let sample = GitHubJobTimeline.PoolSample(
                        state: state, maximumSlots: status?.configuration.maximumConcurrentJobs,
                        activeSlots: status?.usedSlots, waitingJobs: status?.waitingJobCount,
                        freeSlots: status?.freeSlots,
                        eligibleSlots: offers.eligibleSlots, listeningScaleSets: listening.values.reduce(0) { $0 + $1.count },
                        selectedScaleSets: offers.offered.count
                    )
                    let now = ContinuousClock.now
                    if let (previous, sampledAt) = lastRecorded[kind], previous == sample, now - sampledAt < .seconds(60) { continue }
                    lastRecorded[kind] = (sample, now)
                    githubTimeline.record(.init(event: .poolSample, workload: kind.rawValue, pool: sample))
                }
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
        return try await installation.waitForStorageForLaunch(onRetry: { @MainActor in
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

    private func refreshQueue(_ repository: Int) {
        guard queueReads[repository] == nil, nextQueueRead[repository].map({ $0 <= .now }) ?? true else { return }
        queueReads[repository] = Task {
            var delay = Duration.seconds(90)
            defer {
                nextQueueRead[repository] = .now.advanced(by: delay)
                queueReads[repository] = nil
            }
            do {
                guard case .queuedJobs(let jobs, let refreshAfter) = try await settings.github.runnerAdmission(repositoryID: repository, access: .queuedJobs)
                else { throw HostLinkError.unexpectedReply }
                if let refreshAfter { delay = min(delay, .seconds(refreshAfter)) }
                let previous = Set((githubCapacity.values.first?.queues[repository] ?? []).map(\.id))
                for job in jobs where !previous.contains(job.id) {
                    githubTimeline.record(.init(event: .queueObserved, workload: "all", repositoryID: repository,
                        workflowRunID: job.runID, requestedLabels: job.labels, requestedAt: job.requestedAt,
                        candidateJobID: job.id, queueTime: job.queuedAt))
                }
                for capacity in githubCapacity.values { capacity.queues[repository] = jobs }
            } catch {
                for capacity in githubCapacity.values { capacity.queues[repository] = nil }
                var entry = GitHubJobTimeline.Entry(event: .queueUnavailable, workload: "all", repositoryID: repository)
                if case GitHubError.response(let status, _) = error { entry.httpStatus = status }
                if case GitHubError.queueAccessDenied(let status) = error { entry.httpStatus = status }
                if case GitHubError.queueReadPaused(let until) = error {
                    // The manager owns the quota. Check for an account switch at the normal cadence.
                    delay = min(delay, .seconds(max(0, until.timeIntervalSinceNow)))
                    entry.retryAt = until
                }
                githubTimeline.record(entry)
            }
        }
    }

    private func startRunnerMonitoring() {
        monitoring = Task {
            while !Task.isCancelled {
                do {
                    try await reconcile()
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
        if let button = item.button { statusObservation = dashboardPairing.observeStatusButton(button) }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(poolMenuItem)
        dashboardPairing.runMenu.addItems(to: menu, target: self, action: #selector(showMenuRun(_:)))
        menu.addItem(.separator())
        dashboardPairing.dashboardJobs.notifications?.addMenu(to: menu)
        menu.addItem(withTitle: "Open XcodeHomeRunner…", action: #selector(openWindow(_:)), keyEquivalent: "").target = self
        menu.addItem(.separator())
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

    private func showWindow(_ select: ((DashboardSplitViewController) -> Void)? = nil) {
        if windowController == nil {
            dashboardPairing.reload()
            dashboardPairing.start()
            let model = DashboardWindowModel(pairing: dashboardPairing, service: settings)
            windowController = makePaneWindowController(content: DashboardSplitViewController(model: model), autosaveName: model.autosaveName)
        }
        if let content = windowController?.contentViewController as? DashboardSplitViewController { select?(content) }
        NSApplication.shared.activate()
        windowController?.showWindow(nil)
    }

    @objc private func showMenuRun(_ sender: NSMenuItem) {
        openRun(sender.representedObject as? HostRun.ID)
    }

    func openRun(_ id: HostRun.ID?) {
        showWindow { $0.openRun(id) }
    }

    @objc private func dashboardHostChanged(_ notification: Notification) {
        dashboardPairing.reload()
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
            githubJobs: runners.values.count { $0.state == .running }, dashboardJobs: dashboardPairing.dashboardJobs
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
        settings.hostState = .stopping
        settingsServer?.stop()
        virtualMachines?.cancel()
        monitoring?.cancel()
        poolMonitoring?.cancel()
        for task in queueReads.values { task.cancel() }
        simulatorMaintenance?.cancel()
        resourceMonitoring?.cancel()
        jobStorageMonitoring?.cancel()
        volumeMonitoring?.cancel()
        githubMonitoring?.cancel()
        remoteOperationMaintenance?.cancel()
        compilationCacheMaintenance?.cancel()
        storagePreparation?.task.cancel()
        storageWarning?.cancel()
        Task {
            for runner in runners.values { runner.task.cancel() }
            // Registration and management requests can both be waiting for a read from a managed runner.
            async let stopManagedMacs: Void = settings.managedMacs.shutDown()
            if let completion = vmShutdown {
                do {
                    try await HostLink.within(.seconds(10)) {
                        for await _ in completion {}
                    }
                } catch {
                    // Leave the registration records intact for the next launch if the manager is unreachable.
                    print("VM cleanup did not finish before the service stopped.")
                }
            }
            await settings.distribution.shutdown()
            await settings.github.shutDown()
            await settings.management.shutDown()
            await settings.managedMacsRelay.shutDown()
            await stopManagedMacs
            await dashboardPairing.shutDown()
            if let completion = storagePreparation?.completion {
                do {
                    try await HostLink.within(.seconds(5)) {
                        for await _ in completion {} // The startup task closes the stream when it finishes.
                    }
                } catch {
                    // A synchronous filesystem call can survive cancellation. The service keeps its locks until
                    // exit, and the next launch can recover an interrupted migration from its journal.
                    print("Runner storage preparation did not finish during shutdown.")
                }
            }
            await monitoring?.value
            await poolMonitoring?.value
            await simulatorMaintenance?.value
            await githubMonitoring?.value
            await remoteOperationMaintenance?.value
            await compilationCacheMaintenance?.value
            for runner in runners.values { await runner.task.value }
            await githubTimeline.flush()
            await settings.operations.history.flush()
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

    private func deleteObsoleteCompilationCache(in cache: URL) async {
        var options = Subprocess.PlatformOptions()
        options.createSession = true
        options.teardownSequence = [.send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero)]
        while !Task.isCancelled {
            do {
                let result = try await Subprocess.run(.path(.init(executable.path)),
                    arguments: ["--delete-obsolete-compilation-cache", cache.path, "--parent-process-id", String(getpid()),
                                "--home-directory", installation.homeDirectory.path],
                    platformOptions: options, output: .discarded, error: .currentStandardError
                )
                if !Task.isCancelled, !result.terminationStatus.isSuccess {
                    CompilationCacheMaintenance.log("Cache deletion helper exited with \(result.terminationStatus).")
                }
            } catch {
                if !Task.isCancelled {
                    CompilationCacheMaintenance.log("Could not run cache deletion helper (1 error): \(error.localizedDescription).")
                }
            }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func requireJobStorage() async throws {
        guard let storage = settings.operations.storage else { throw HostSettingsError("Runner storage is unavailable.") }
        try await RemoteOperations.requireStorage(storage)
    }

    private func reconcile() async throws {
        settings.refreshPause()
        guard let root else { return }
        try await requireJobStorage()
        let scan = try RunnerDirectory.scan(root)
        if let unreadable = scan.unreadable.first { throw unreadable.error }
        let removed = try scan.directories.filter { try $0.isRemoved() }
        let requested = try scan.directories.filter { try $0.isHosted() && $0.hasRegistration() && !removed.contains($0) }
        var registrations: [URL: RunnerDirectory.JobRegistration] = [:]
        var registeredEnvironmentLabels: Set<String> = []
        var disabled: Set<URL> = []
        var problems: [URL: String] = [:]
        let limits = try settings.pool.configuration()
        for runner in requested {
            do {
                if let registration = try runner.jobRegistration() {
                    registeredEnvironmentLabels.formUnion(registration.labels.filter(RunnerEnvironment.isVersionLabel))
                    let kind = registration.workloadLabel.flatMap(RunnerWorkload.init(rawValue:)) ?? .simulator
                    if limits?.limit(for: kind) == 0 { disabled.insert(runner.url) }
                    else { registrations[runner.url] = registration }
                }
            }
            catch { problems[runner.url] = error.localizedDescription }
        }
        for (directory, runner) in runners where settings.isPaused || registrations[directory] != runner.registration || runner.state == .stopped {
            // A job includes checkout and post-job cleanup, even when Runner.Worker is not present yet.
            if settings.github.reservations.contains(directory) { continue }
            runner.task.cancel()
            await runner.task.value
            runners[directory] = nil
        }
        try Task.checkCancellation()
        // The service of a removed runner stopped above, so its folder is no longer in use.
        for directory in removed where runners[directory.url] == nil {
            try await requireJobStorage()
            guard try directory.isRemoved() else { continue }
            try FileManager.default.removeItem(at: directory.url)
            print("Removed \(directory.name).")
        }
        // Read after the waits above, during which the Mac can be paused or resumed.
        let isPaused = settings.isPaused
        var individual: Set<URL> = []
        for runner in requested where runners[runner.url] == nil {
            if try runner.hasIndividualService() {
                if !isPaused { print("Skipped \(runner.name): uninstall its individual service before opting in.") }
                individual.insert(runner.url)
            } else if !isPaused, let registration = registrations[runner.url] {
                runners[runner.url] = HostedRunner(task: Task { await listen(runner, registration: registration) }, registration: registration, state: .starting)
            }
        }
        settings.runnerScanError = nil
        settings.registeredEnvironmentLabels = registeredEnvironmentLabels.sorted()
        settings.runners = requested.sorted { $0.name < $1.name }.map { runner in
            let state: RunnerServiceState = if isPaused, settings.github.reservations.contains(runner.url) {
                .finishing
            } else if problems[runner.url] != nil {
                .failed
            } else if let hosted = runners[runner.url] {
                hosted.state
            } else {
                individual.contains(runner.url) ? .individualService : (isPaused || disabled.contains(runner.url) ? .paused : .starting)
            }
            var problem = problems[runner.url] ?? runners[runner.url]?.problem
            if state == .starting, registrations[runner.url] == nil, settings.management.manager != nil {
                problem = "Waiting for GitHub runner configuration. Update the manager to a version that supports job reservations."
            }
            var row = RunnerSettingsRow.read(runner, state: state, problem: problem)
            row.jobName = registrations[runner.url]?.name
            row.jobRepositoryID = registrations[runner.url]?.repositoryID
            return row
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

    private struct GitHubXcodeChanged: Error {}

    private func githubXcode(for registration: RunnerDirectory.JobRegistration) async throws -> RunnerEnvironment.Xcode? {
        guard registration.labels.contains(where: RunnerEnvironment.requiresSelectedXcode) else { return nil }
        let includeRuntimes = registration.labels.contains(where: RunnerEnvironment.isSimulatorLabel)
        do {
            if let directory = registration.developerDirectory {
                return try await RunnerEnvironment.probeXcode(in: directory, includeRuntimes: includeRuntimes)
            }
            // Registrations made before Xcode was saved with the labels can use only labels verified on this Mac.
            let jobXcode = try settings.optionsForJobs().values(for: .environment)["DEVELOPER_DIR"]
            return try await RunnerEnvironment.selectedXcode(for: installation, jobXcode: jobXcode, includeRuntimes: includeRuntimes)
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func listen(_ directory: RunnerDirectory, registration: RunnerDirectory.JobRegistration) async {
        let kind = registration.workloadLabel.flatMap(RunnerWorkload.init(rawValue:)) ?? .simulator
        let capacity = githubCapacity[kind]
        capacity?.waits[registration.name] = GitHubRunnerScaleSet.Waits { [github = settings.github] offer in
            try await github.jobWait(for: offer)
        }
        defer { capacity?.waits[registration.name] = nil }
        while !Task.isCancelled && !settings.isPaused {
            let trace = GitHubJobTimeline.Context(timeline: githubTimeline, repositoryID: registration.repositoryID,
                                                  workload: kind, listener: .init(name: registration.name))
            trace.record(.listenerConnecting)
            do {
                try await requireJobStorage()
                struct WorkSettings: Decodable { let workFolder: String }
                let work = try directory.registration(as: WorkSettings.self).workFolder
                let workFolder = URL(filePath: work, relativeTo: directory.url).standardizedFileURL.path(percentEncoded: false)
                let renew: @MainActor @Sendable () async throws -> GitHubRunnerScaleSet.Grant = {
                    guard let grant = try await self.authorization(registration.repositoryID, .connect) else {
                        throw HostLinkError.unexpectedReply
                    }
                    return grant
                }
                let grant = try await renew()
                let name = registration.name
                let initialEnvironment = settings.runnerEnvironment
                let xcode = try await githubXcode(for: registration)
                let supported = xcode?.routingLabels ?? []
                let labels = registration.labels.filter {
                    $0.lowercased() != PublicRunnerStatus.label && (!RunnerEnvironment.requiresSelectedXcode($0) || supported.contains($0))
                }
                let advertisedXcodeLabels = Set(labels.filter(RunnerEnvironment.requiresSelectedXcode))
                let registeredXcodeLabels = Set(registration.labels.filter(RunnerEnvironment.requiresSelectedXcode))
                let pinnedDeveloperDirectory = advertisedXcodeLabels.isEmpty ? nil : xcode?.developerDirectory
                let validateXcode: @MainActor @Sendable () async throws -> Void = {
                    let current = try await self.githubXcode(for: registration)
                    if registeredXcodeLabels.intersection(current?.routingLabels ?? []) != advertisedXcodeLabels
                        || (pinnedDeveloperDirectory != nil && current?.developerDirectory != pinnedDeveloperDirectory) {
                        throw GitHubXcodeChanged()
                    }
                }
                let set: GitHubRunnerScaleSet
                do {
                    // Unlinking must drain an in-flight creation before looking up and deleting its scale set.
                    try Task.checkCancellation()
                    try settings.github.reservations.begin(directory, installation: installation)
                    defer { settings.github.reservations.finish(directory.url) }
                    set = try await GitHubRunnerScaleSet.connect(grant: grant, name: name, labels: labels,
                                                               owner: name, sessionFile: directory.url.appending(path: ".xcode-home-runner-session.json"),
                                                               renewGrant: renew, sessionStorage: settings.operations.storage, transport: transport)
                }
                capacity?.labels[name] = set.needsLabelRefresh ? nil : Set((set.labels + [name]).map { $0.lowercased() })
                runners[directory.url]?.state = .listening
                runners[directory.url]?.problem = nil
                do {
                    try await set.listen(pool: kind.pool(in: settings.pool), trace: trace, hasCapacity: {
                        capacity?.offered.contains(name) == true
                    }, jobCapacity: capacity, stopWhenIdle: {
                        // A sync can restore a temporarily unavailable label without changing the registration file.
                        self.settings.runnerEnvironment?.changesRouting(
                            since: initialEnvironment, directory: registration.developerDirectory,
                            registered: registeredXcodeLabels, advertised: advertisedXcodeLabels
                        ) == true
                    }, workerIsRunning: {
                        guard let group = self.serviceGroups[directory.name] else { return false }
                        return try Self.jobWorker(inGroup: group) != nil
                    }, whileAuthorized: { access in
                        try Task.checkCancellation()
                        guard !self.installation.isPaused(), try !directory.isRemoved(),
                              try directory.unregisteringRepository() == nil else { throw CancellationError() }
                        _ = try await self.authorization(registration.repositoryID, access)
                        if access == .acceptJob { try await validateXcode() }
                        try await self.requireJobStorage()
                        try Task.checkCancellation()
                    }, begin: {
                        guard try directory.jobRegistration() == registration else { throw CancellationError() }
                        try self.settings.github.reservations.begin(directory, installation: self.installation)
                        self.runners[directory.url]?.state = .running
                    }, finish: {
                        self.settings.github.reservations.finish(directory.url)
                        capacity?.finishedSession(name)
                        self.runners[directory.url]?.state = .listening
                    }, run: { slot, registered, launched in
                        try await set.runNativeJob(name: name, workFolder: workFolder, registered: registered) { configuration, runner in
                            try await self.requireJobStorage()
                            let runtime = try await Self.jobRuntime(in: directory.url, pinsXcode: pinnedDeveloperDirectory != nil, installation: self.installation)
                            if pinnedDeveloperDirectory != nil { try await validateXcode() }
                            let id = registration.repositoryID
                            let cache = self.settings.sharedCompilerCache
                            let session = CompilerJobSession { run in
                                let job = CompilerJobID(run: run, runner: runner, name: name)
                                return await cache.open(repository: id, isPublic: false, job: job)
                            }
                            let service = await session.serve(repository: id, storage: self.settings.operations.storage)
                            defer {
                                withExtendedLifetime(service) {}
                                Task { await session.finish() }
                            }
                            try await self.launchJob(runtime, name: directory.name, configuration: configuration,
                                                     slot: slot, cache: service, pinnedDeveloperDirectory: pinnedDeveloperDirectory, launched: launched)
                        }
                    })
                } catch {
                    let original = error
                    do { try await Task { try await set.close() }.value }
                    catch { print("Could not close the GitHub session for \(directory.name): \(error.localizedDescription)") }
                    throw original
                }
                try await set.close()
                capacity?.finishedSession(name)
            } catch is GitHubXcodeChanged {
                githubCapacity[kind]?.disconnected(registration.name)
                // Reconnect with the labels that the saved Xcode still supports.
                trace.record(.listenerUnavailable) { $0.outcome = .labelsChanged }
                continue
            } catch {
                githubCapacity[kind]?.disconnected(registration.name)
                if Task.isCancelled || settings.isPaused { break }
                trace.record(.listenerUnavailable) { $0.outcome = .failed }
                if runners[directory.url]?.state != .failed {
                    print("Could not take GitHub jobs for \(directory.name): \(error.localizedDescription)")
                }
                runners[directory.url]?.state = .failed
                runners[directory.url]?.problem = error.localizedDescription
                do { try await Task.sleep(for: .seconds(15)) } catch { break }
            }
        }
        githubCapacity[kind]?.disconnected(registration.name)
        runners[directory.url]?.state = .stopped
    }

    /// The official run script keeps its self-updates here. JIT credentials must never replace the registration
    /// that the manager uses to identify this work directory.
    @concurrent private static func jobRuntime(in directory: URL, pinsXcode: Bool, installation: HostInstallation) async throws -> URL {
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
                if pinsXcode, name == ".env" {
                    // Runner.Listener loads .env after inheriting the service's environment.
                    data = removingDeveloperDirectory(from: data)
                }
                try data.write(to: target, options: .atomic)
            }
            catch CocoaError.fileReadNoSuchFile {
                do { try files.removeItem(at: target) } catch CocoaError.fileNoSuchFile { }
            }
        }
        return runtime
    }

    private nonisolated static func removingDeveloperDirectory(from data: Data) -> Data {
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
        guard let key = "DEVELOPER_DIR=".data(using: encoding),
              let lf = "\n".data(using: encoding), let cr = "\r".data(using: encoding) else { return data }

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
                result.append(line.starts(with: key) ? data[cursor..<end] : line)
                lineStart = end
            }
            cursor = end
        }
        let tail = data[lineStart...]
        if !tail.starts(with: key) { result.append(tail) }
        return result
    }

    private func launchJob(_ directory: URL, name: String, configuration: String, slot: Int32, cache: CompilerService?, pinnedDeveloperDirectory: String?,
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
        options.inheritOwnership(lockDescriptor, slot)
        options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(50))]
        var jobEnvironment = environment
        if let cache, jobEnvironment["ACTIONS_RUNNER_HOOK_JOB_STARTED"] == nil,
           ProcessInfo.processInfo.environment["ACTIONS_RUNNER_HOOK_JOB_STARTED"] == nil {
            jobEnvironment[CompilerService.variable] = cache.socket.path
            jobEnvironment["ACTIONS_RUNNER_HOOK_JOB_STARTED"] = cache.startHook.path
        }
        installation.configureGitTransport(in: &jobEnvironment)
        if let pinnedDeveloperDirectory {
            jobEnvironment["DEVELOPER_DIR"] = pinnedDeveloperDirectory
            jobEnvironment["XCODE_RUNNER_GITHUB_XCODE_PINNED"] = "1"
        } else {
            // A shell job can still run when saved Xcode settings are unreadable.
            let jobXcode = try? settings.optionsForJobs().values(for: .environment)["DEVELOPER_DIR"]
            jobEnvironment["DEVELOPER_DIR"] = jobXcode ?? (try? installation.developerDirectory()?.path(percentEncoded: false))
        }
        jobEnvironment["ACTIONS_RUNNER_INPUT_JITCONFIG"] = configuration
        defer { serviceGroups[name] = nil }
        let result = try await Subprocess.run(
            .path(.init(executable.path(percentEncoded: false))),
            arguments: .init([
                "--service-directory", directory.path(percentEncoded: false),
                "--parent-process-id", String(getpid()),
                "--ownership-descriptor", String(lockDescriptor),
                "--job-slot-descriptor", String(slot),
            ]),
            environment: .inherit.updating(Dictionary(uniqueKeysWithValues: jobEnvironment.map {
                (Subprocess.Environment.Key(stringLiteral: $0.key), Optional($0.value))
            })),
            workingDirectory: .init(directory.path(percentEncoded: false)),
            platformOptions: options,
            input: .none,
            output: .fileDescriptor(.init(rawValue: descriptor), closeAfterSpawningProcess: false),
            error: .fileDescriptor(.init(rawValue: descriptor), closeAfterSpawningProcess: false)
        ) { execution in
            let group = execution.processIdentifier.value
            self.serviceGroups[name] = group
            launched()
            try await Self.cleanUpServiceGroupAfterExit(group)
        }
        guard result.terminationStatus == .exited(0) else {
            throw HostSettingsError("GitHub runner \(name) ended with \(result.terminationStatus). See \(log.path).")
        }
    }
}
