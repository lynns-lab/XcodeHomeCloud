import AppKit
import ComputeKit
import DistributionKit
import Foundation
import Observation
import ParameterStoreKit
import SecretsManagerKit
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// The service state as shown in the app. Older clients display the name even for an unknown state.
enum HostState: RawRepresentable, Codable, Hashable, Sendable {
    case starting
    case preparingStorage
    case stillPreparingStorage
    case waitingForStorage
    case running
    case needsAttention
    case stopping
    case unknown(String)

    init(rawValue: String) {
        self = switch rawValue {
        case "Starting": .starting
        case "Preparing storage": .preparingStorage
        case "Still preparing storage": .stillPreparingStorage
        case "Waiting for storage": .waitingForStorage
        case "Running": .running
        case "Needs attention": .needsAttention
        case "Stopping": .stopping
        default: .unknown(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .starting: "Starting"
        case .preparingStorage: "Preparing storage"
        case .stillPreparingStorage: "Still preparing storage"
        case .waitingForStorage: "Waiting for storage"
        case .running: "Running"
        case .needsAttention: "Needs attention"
        case .stopping: "Stopping"
        case .unknown(let value): value
        }
    }

    init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// What a runner's service does, by the name that the Mac's pane shows. A Mac shows the state of a runner on a paired
/// Mac that runs a newer version by that name when it does not know the state.
enum RunnerServiceState: RawRepresentable, Codable, Hashable, Sendable {
    case starting
    case listening
    case running
    case stopped
    case failed
    case individualService
    /// The Mac is paused, so XcodeHomeRunner stopped the runner service or left it stopped.
    case paused
    /// The Mac is paused, and the runner's service stops after the job that it runs.
    case finishing
    case preparingVM
    case waitingForSlot
    case waitingForMemory
    case waitingForJob
    case waitingForCoordinator
    case startingJob
    case offline
    case movingStorage
    case off
    case waitingForRepositories
    case unknown(String)

    init(rawValue: String) {
        self = switch rawValue {
        case "Starting": .starting
        case "Listening for GitHub jobs": .listening
        case "Running": .running
        case "Stopped": .stopped
        case "Needs attention": .failed
        case "Individual service": .individualService
        case "Paused": .paused
        case "Finishing a job": .finishing
        case "Preparing VM": .preparingVM
        case "Waiting for a shared slot": .waitingForSlot
        case "Waiting for memory": .waitingForMemory
        case "Waiting for a job": .waitingForJob
        case "Waiting for coordinator": .waitingForCoordinator
        case "Starting job": .startingJob
        case "Offline": .offline
        case "Moving storage": .movingStorage
        case "Off": .off
        case "Waiting for repositories": .waitingForRepositories
        default: .unknown(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .starting: "Starting"
        case .listening: "Listening for GitHub jobs"
        case .running: "Running"
        case .stopped: "Stopped"
        case .failed: "Needs attention"
        case .individualService: "Individual service"
        case .paused: "Paused"
        case .finishing: "Finishing a job"
        case .preparingVM: "Preparing VM"
        case .waitingForSlot: "Waiting for a shared slot"
        case .waitingForMemory: "Waiting for memory"
        case .waitingForJob: "Waiting for a job"
        case .waitingForCoordinator: "Waiting for coordinator"
        case .startingJob: "Starting job"
        case .offline: "Offline"
        case .movingStorage: "Moving storage"
        case .off: "Off"
        case .waitingForRepositories: "Waiting for repositories"
        case .unknown(let value): value
        }
    }

    init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct RunnerSettingsRow: Codable, Equatable, Identifiable, Sendable {
    let directory: URL
    let name: String
    let state: RunnerServiceState
    let configurationError: String?
    // The offline bootstrap registration has a different name from the ephemeral job runner.
    var jobName: String?
    var jobRepositoryID: Int?
    var jobWorkload: String?

    var id: URL { directory }

    static func read(_ runner: RunnerDirectory, state: RunnerServiceState, problem: String? = nil) -> Self {
        struct Registration: Decodable {
            var agentName: String?
        }
        do {
            return Self(
                directory: runner.url, name: try runner.registration(as: Registration.self).agentName ?? runner.name, state: state,
                configurationError: problem
            )
        } catch {
            return Self(
                directory: runner.url, name: runner.name, state: state,
                configurationError: "Could not read this runner’s settings: \(error.localizedDescription)"
            )
        }
    }
}

/// The labels of a Mac's runners, as a person types them and as GitHub compares them.
enum RunnerLabels {
    /// The labels in a list that a person separated with commas.
    static func parse(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func text(_ labels: [String]) -> String { labels.joined(separator: ", ") }

    /// The labels in lowercase and once each, because GitHub compares labels without regard to case.
    ///
    /// Throws for a label that a runner cannot be given or that every runner already has.
    static func validated(_ labels: [String]) throws(HostSettingsError) -> [String] {
        var result: [String] = []
        for label in labels.map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) where !result.contains(label) {
            // The runner's setup takes its labels as one list separated by commas.
            guard !label.isEmpty, !label.contains(","), !label.contains(where: \.isNewline) else {
                throw HostSettingsError("A runner label cannot be empty or contain a comma.")
            }
            guard label != PublicRunnerStatus.label else { throw HostSettingsError("The public runner label is reserved for isolated VMs.") }
            guard !["self-hosted", "macos", "arm64", "xcode-runnerkit"].contains(label),
                  RunnerWorkload(rawValue: label) == nil else {
                throw HostSettingsError("Every runner already has the label \(label).")
            }
            guard !RunnerEnvironment.isVersionLabel(label) else {
                throw HostSettingsError("The runner detects the environment label \(label) automatically.")
            }
            result.append(label)
        }
        return result
    }
}

/// A job limit and Simulator retention being edited, for this Mac or for a Mac paired with it.
struct PoolSettingsDraft: Equatable {
    /// The saved settings that the inputs were last updated from.
    private(set) var base = HostExecutionPool.Configuration(maximumConcurrentJobs: HostInstallation.defaultMaximumConcurrentJobs)
    private var expected: HostExecutionPool.Configuration?
    var capacityInput = String(HostInstallation.defaultMaximumConcurrentJobs)
    var macOSInput = "0"
    var checksInput = "0"
    var vmCount = 0
    var shareSimulatorSlots = false
    var keepsSimulatorsForever = false
    var simulatorIdleRetentionInput = "20"

    /// Shows newly read settings in the inputs that were not edited.
    mutating func update(from saved: HostExecutionPool.Configuration?) {
        let next = saved ?? HostExecutionPool.Configuration(maximumConcurrentJobs: HostInstallation.defaultMaximumConcurrentJobs)
        // Text entered during the first read has no previous persisted value to compare.
        var origin = expected ?? next
        if capacityInput == String(base.maximumConcurrentJobs) { origin.maximumConcurrentJobs = next.maximumConcurrentJobs }
        if macOSInput == String(base.macOSJobs ?? 0) { origin.macOSJobs = next.macOSJobs }
        if checksInput == String(base.checkJobs ?? 0) { origin.checkJobs = next.checkJobs }
        if vmCount == (base.vmCount ?? 0) { origin.vmCount = next.vmCount }
        if shareSimulatorSlots == (base.shareSimulatorSlots ?? false) {
            origin.shareSimulatorSlots = next.shareSimulatorSlots
            shareSimulatorSlots = next.shareSimulatorSlots ?? false
        }
        if shows(base.simulatorRetention) { origin.simulatorRetention = next.simulatorRetention }
        expected = origin
        if saved != nil, capacityInput == String(base.maximumConcurrentJobs) {
            capacityInput = String(next.maximumConcurrentJobs)
        }
        if macOSInput == String(base.macOSJobs ?? 0) { macOSInput = String(next.macOSJobs ?? 0) }
        if checksInput == String(base.checkJobs ?? 0) { checksInput = String(next.checkJobs ?? 0) }
        if vmCount == (base.vmCount ?? 0) { vmCount = next.vmCount ?? 0 }
        if shows(base.simulatorRetention) { show(next.simulatorRetention) }
        base = next
    }

    /// Whether an input differs from the saved settings.
    var isEdited: Bool {
        capacityInput != String(base.maximumConcurrentJobs) || macOSInput != String(base.macOSJobs ?? 0)
            || checksInput != String(base.checkJobs ?? 0) || vmCount != (base.vmCount ?? 0)
            || shareSimulatorSlots != (base.shareSimulatorSlots ?? false) || !shows(base.simulatorRetention)
    }

    /// Shows the saved settings in every input again, which drops the edits.
    mutating func revert() { reset(to: base) }

    /// Shows the settings that Save saved in every input.
    mutating func reset(to saved: HostExecutionPool.Configuration) {
        capacityInput = String(saved.maximumConcurrentJobs)
        macOSInput = String(saved.macOSJobs ?? 0)
        checksInput = String(saved.checkJobs ?? 0)
        vmCount = saved.vmCount ?? 0
        shareSimulatorSlots = saved.shareSimulatorSlots ?? false
        show(saved.simulatorRetention)
        base = saved
        expected = saved
    }

    /// The edited settings, or the error that the settings window shows for an invalid input.
    ///
    /// - Parameter isNewPool: Whether every setting is included, because the pool has none saved.
    func changes(isNewPool: Bool) throws(HostSettingsError) -> HostExecutionPool.ConfigurationUpdate {
        guard let capacity = Int(capacityInput), capacity >= 0, let macOS = Int(macOSInput), macOS >= 0,
              let checks = Int(checksInput), checks >= 0 else {
            throw HostSettingsError("Enter a whole number of zero or more for each job limit.")
        }
        let retention: HostExecutionPool.SimulatorRetention
        if keepsSimulatorsForever {
            retention = .forever
        } else {
            guard let minutes = Int(simulatorIdleRetentionInput), minutes > 0 else {
                throw HostSettingsError("Enter a positive whole number of idle minutes.")
            }
            retention = .idleTimeout(minutes: minutes)
        }
        return .init(
            maximumConcurrentJobs: isNewPool || capacity != base.maximumConcurrentJobs ? capacity : nil,
            simulatorRetention: isNewPool || retention != base.simulatorRetention ? retention : nil,
            macOSJobs: macOS != (base.macOSJobs ?? 0) ? macOS : nil,
            checkJobs: checks != (base.checkJobs ?? 0) ? checks : nil,
            vmCount: vmCount != (base.vmCount ?? 0) ? vmCount : nil,
            shareSimulatorSlots: shareSimulatorSlots != (base.shareSimulatorSlots ?? false) ? shareSimulatorSlots : nil,
            expected: isNewPool ? nil : (expected ?? base)
        )
    }

    private func shows(_ retention: HostExecutionPool.SimulatorRetention) -> Bool {
        switch retention {
        case .forever: keepsSimulatorsForever
        case .idleTimeout(let minutes): !keepsSimulatorsForever && simulatorIdleRetentionInput == String(minutes)
        }
    }

    private mutating func show(_ retention: HostExecutionPool.SimulatorRetention) {
        switch retention {
        case .forever: keepsSimulatorsForever = true
        case .idleTimeout(let minutes):
            keepsSimulatorsForever = false
            simulatorIdleRetentionInput = String(minutes)
        }
    }
}

extension HostExecutionPool.Status {
    func jobCounts(including other: [String: Self]) -> (active: Int, waiting: Int, limit: Int) {
        var counts = (active: usedSlots, waiting: waitingJobCount, limit: configuration.maximumConcurrentJobs)
        for status in other.values {
            counts.active += status.activeJobCount
            counts.waiting += status.waitingJobCount
            counts.limit += status.configuration.maximumConcurrentJobs
        }
        return counts
    }
}

extension HostSettingsReport {
    var workloadStatuses: [String: HostExecutionPool.Status] { additionalPoolStatus }

    var needsXcodePlaceholder: Bool { xcodeError != nil && savedDeveloperDirectory == nil }

    var xcodeStorageWarning: String? {
        let volume = (poolStatus?.configuration.macOSJobs ?? 0) > 0 ? xcodeStorageAccessDeniedOnVolume : nil
        return XcodeStorageAccess.warning(volume: volume, error: xcodeStoragePreparationError)
    }

    /// Whether Save saves every pool setting, because the pool has none saved.
    var isNewPool: Bool { poolStatus == nil && poolError == nil }

    var jobCounts: (active: Int, waiting: Int, limit: Int)? {
        guard runnerSlots.active != nil, runnerSlots.waiting != nil else { return nil }
        return poolStatus?.jobCounts(including: workloadStatuses)
    }

    /// VM reservations and native execution leases are separate, but restarting ends both.
    var activeJobsForRestart: Int? {
        guard runnerSlots.active != nil, let poolStatus else { return nil }
        let native = workloadStatuses.values.reduce(poolStatus.activeJobCount) { $0 + $1.activeJobCount }
        return native + (activeVMJobs ?? 0)
    }

    var jobSummary: String {
        guard let counts = jobCounts else {
            if !hasLoadedPoolStatus || poolStatus != nil { return "Checking…" }
            return poolError == nil ? "Not configured" : "Unavailable"
        }
        return "\(counts.active) running · \(counts.waiting) waiting · Limit \(counts.limit)"
    }

    /// Whether the service runs and takes no new jobs, which is not a problem to solve.
    var showsPaused: Bool { isPaused && hostState == .running }

    static let poolSetupMessage = "Set a limit to configure the shared execution pool."

    /// Whether a saved storage folder waits for the next service launch.
    var storageChangeIsPending: Bool { savedStorageDirectory != nil && savedStorageDirectory != activeStorageDirectory }

    var storageMessage: String {
        if hostState == .stillPreparingStorage {
            return "Copying storage or waiting for a macOS file access prompt can delay startup. Runner services start after storage preparation finishes."
        }
        if hostState == .waitingForStorage {
            return "Runner services start when storage becomes available. Folder changes take effect when XcodeHomeRunner restarts. Finish work using runner storage before restarting."
        }
        let requirement = "For moves, the destination must not contain or be inside Work, CompilationCache, or Build."
        if storageChangeIsPending {
            return "Saved. The folder will change when XcodeHomeRunner restarts. \(requirement) Finish work using runner storage before restarting."
        }
        return requirement
    }
}

/// What a Mac sends the Macs paired with it about its status and settings.
struct HostSettingsReport: Codable, Equatable, Sendable {
    var accessReport: AccessReport?
    var access: MacAccess? { accessReport?.access }
    /// Missing on builds without embedded provenance.
    let buildProvenance: BuildProvenance?
    let runnerSlots: RunnerSlots
    let resourceSample: RunnerMetricSample?
    let jobStorageFreeBytes: Int64?
    let jobStorageTotalBytes: Int64?
    let jobStorageVolumeUUID: String?
    let publicVM: PublicRunnerStatus?
    let activeVMJobs: Int?
    let vmSetup: VMSetupStatus?
    let vmReplacement: VMSetupStatus?
    let maximumVMCount: Int?
    let vmError: String?
    /// Runtime availability for reconciling existing assignments; not an error on a native-only host.
    let publicVMUnavailableReason: String?

    var missingPublicVMDeploymentReason: String? {
        guard publicVM == nil else { return nil }
        if let publicVMUnavailableReason { return publicVMUnavailableReason }
        guard vmSetup?.isRunning != true, vmReplacement?.isRunning != true else { return nil }
        return vmError ?? (vmSetup == nil ? nil : "No VM image is attached.")
    }
    let additionalPoolStatus: [String: HostExecutionPool.Status]
    let hostState: HostState
    let isPaused: Bool
    /// Missing on hosts that cannot pause native queues independently. Empty means no independent queue pauses.
    var pausedWorkloads: Set<RunnerWorkload>?
    let savedPaused: Bool?
    /// The policy was saved, but one or more queued jobs could not change visibility.
    let pausePublicationWarning: String?
    /// Only a change reply carries the previous safe fields, observed by the Mac that applied the edit.
    var previousAuditValues: [String: String]?
    let runnerLabels: [String]
    let runnerLabelsReadError: String?
    let environmentLabels: [String]?
    let runners: [RunnerSettingsRow]
    let runnerScanError: String?
    let nativeListenerErrors: [String: [Int: String]]?
    let poolStatus: HostExecutionPool.Status?
    let hasLoadedPoolStatus: Bool
    let poolError: String?
    let defaultPoolError: String?
    let simulatorPoolError: String?
    let configurationCleanupError: String?
    let savedStorageDirectory: URL?
    let activeStorageDirectory: URL?
    let externalVolumes: [RunnerVolume]?
    let storageError: String?
    let storageReadError: String?
    let savedDeveloperDirectory: URL?
    let installedXcodes: [InstalledXcode]
    let savedXcodeIsMissing: Bool
    let xcodeStorageAccessDeniedOnVolume: String?
    let xcodeStoragePreparationError: String?
    let xcodeError: String?
    let savedBuildService: URL?
    let savedBuildServiceIsMissing: Bool
    let buildServiceError: String?
    let jobOptions: HostJobOptions?
    let jobOptionsReadError: String?
    let swiftBuildInstalled: Bool?
    let isInstallingSwiftBuild: Bool?
    let canApplyPoolConfiguration: Bool
    let canEditStorage: Bool
    let canRestart: Bool

    @MainActor init(_ settings: HostSettingsModel) {
        buildProvenance = BuildProvenance.current
        runnerSlots = settings.runnerSlots
        resourceSample = settings.resourceHistory.samples.last
        let storage = settings.jobStorage?.recent
        jobStorageFreeBytes = storage?.freeBytes
        jobStorageTotalBytes = storage?.totalBytes
        jobStorageVolumeUUID = storage?.volumeUUID
        additionalPoolStatus = settings.additionalPoolStatus
        publicVM = settings.publicVM
        activeVMJobs = settings.vmControls?.activeSlots.count
        vmSetup = settings.vmControls == nil ? settings.vmSetup : nil
        vmReplacement = settings.vmControls == nil ? nil : settings.vmSetup
        maximumVMCount = settings.maximumVMCount
        publicVMUnavailableReason = HostSettingsModel.publicVMUnavailableReason
        if let count = settings.vmControls?.hostedCount, count > settings.maximumVMCount, settings.vmError == nil {
            vmError = "The saved limit is \(count) VMs. This Mac can prepare \(settings.maximumVMCount)."
        } else { vmError = settings.vmError }
        hostState = settings.hostState
        isPaused = settings.isPaused
        pausedWorkloads = settings.pausedWorkloads
        savedPaused = settings.savedPaused
        pausePublicationWarning = settings.pausePublicationError
        runnerLabels = settings.runnerLabels
        runnerLabelsReadError = settings.runnerLabelsReadError
        environmentLabels = settings.registeredEnvironmentLabels
        runners = settings.runners
        runnerScanError = settings.runnerScanError
        var errors: [String: [Int: String]] = [:]
        for (kind, jobs) in settings.github.native where !jobs.errors.isEmpty { errors[kind.rawValue] = jobs.errors }
        nativeListenerErrors = errors.isEmpty ? nil : errors
        poolStatus = settings.poolStatus
        hasLoadedPoolStatus = settings.hasLoadedPoolStatus
        poolError = settings.poolError
        defaultPoolError = settings.defaultPoolError
        simulatorPoolError = settings.simulatorPoolError
        configurationCleanupError = settings.configurationCleanupError
        savedStorageDirectory = settings.savedStorageDirectory
        activeStorageDirectory = settings.activeStorageDirectory
        externalVolumes = settings.externalVolumes
        storageError = settings.storageError ?? settings.developmentSigningCleanupError
        storageReadError = settings.storageReadError
        savedDeveloperDirectory = settings.savedDeveloperDirectory
        installedXcodes = settings.installedXcodes
        savedXcodeIsMissing = settings.savedXcodeIsMissing
        xcodeStorageAccessDeniedOnVolume = settings.xcodeStorageAccess.deniedVolume
        xcodeStoragePreparationError = settings.xcodeStoragePreparationError
        xcodeError = settings.xcodeError
        savedBuildService = settings.savedBuildService
        savedBuildServiceIsMissing = settings.savedBuildServiceIsMissing
        buildServiceError = settings.buildServiceError
        jobOptions = settings.jobOptions
        swiftBuildInstalled = settings.swiftBuildInstalled
        isInstallingSwiftBuild = settings.pendingSwiftBuild != nil
        jobOptionsReadError = settings.jobOptionsReadError
        canApplyPoolConfiguration = settings.canApplyPoolConfiguration
        canEditStorage = settings.canEditStorage
        canRestart = settings.canRestart
    }
}

/// One Mac's save. A new window can read the same pending settings while the writes finish in order.
@MainActor @Observable
final class SettingsSave<Field: Hashable> {
    private(set) var pending: Set<Field> = []
    private var total = 0

    var progress: (completed: Int, total: Int)? {
        pending.isEmpty ? nil : (total - pending.count, total)
    }

    func start(_ fields: [Field], apply: @escaping @MainActor (Field) async -> Void) {
        guard pending.isEmpty, !fields.isEmpty else { return }
        pending = Set(fields)
        total = fields.count
        Task {
            for field in fields {
                await apply(field)
                pending.remove(field)
            }
        }
    }
}

enum RunnerSetting: CaseIterable {
    case pool, runnerLabels, xcode, buildService, storage
}

/// Editing labels, Xcode, the build service or storage marks the field as touched until a successful save,
/// Revert or “Keep saved Xcode”. A refresh clears the mark only if the input matched a readable value in the previous report.
@MainActor @Observable
final class RunnerSettingsDraft {
    let save = SettingsSave<RunnerSetting>()
    var errors: [RunnerSetting: String] = [:]
    var pool = PoolSettingsDraft()

    private var touched: Set<RunnerSetting> = []
    private var labelsText = ""
    private var xcodePath: String?
    private var needsXcodePlaceholder = false
    private var buildServicePath = ""
    private var storagePath = ""

    var runnerLabels: String {
        get { labelsText }
        set {
            labelsText = newValue
            touched.insert(.runnerLabels)
        }
    }

    var selectedXcode: String? {
        get {
            if xcodePath == nil, !touched.contains(.xcode), needsXcodePlaceholder {
                return MacPaneModel.XcodeChoice.keepSaved.id
            }
            return xcodePath
        }
        set {
            if newValue == MacPaneModel.XcodeChoice.keepSaved.id {
                resetXcode(to: nil)
                errors[.xcode] = nil
            } else {
                xcodePath = newValue
                touched.insert(.xcode)
            }
        }
    }

    var buildService: String {
        get { buildServicePath }
        set {
            buildServicePath = newValue
            touched.insert(.buildService)
        }
    }

    var storageDirectory: String {
        get { storagePath }
        set {
            storagePath = newValue
            touched.insert(.storage)
        }
    }

    func resetLabels(to labels: [String]) {
        labelsText = RunnerLabels.text(labels)
        touched.remove(.runnerLabels)
    }

    func resetXcode(to directory: URL?) {
        xcodePath = directory?.path(percentEncoded: false)
        touched.remove(.xcode)
    }

    func resetBuildService(to executable: URL?) {
        buildServicePath = executable?.path(percentEncoded: false) ?? ""
        touched.remove(.buildService)
    }

    func resetStorage(to directory: URL?) {
        storagePath = directory?.path(percentEncoded: false) ?? ""
        touched.remove(.storage)
    }

    func finishPairedSave(_ field: RunnerSetting) {
        // Paired saves put the returned value through the input setter, which marks it as touched.
        if errors[field] == nil { touched.remove(field) }
    }

    private func keepsEdit(_ field: RunnerSetting, wasUnreadable: Bool, matchesPrevious: Bool) -> Bool {
        touched.contains(field) && (wasUnreadable || !matchesPrevious)
    }

    func updateLabels(from previous: [String], to saved: [String], wasUnreadable: Bool) {
        let labels = RunnerLabels.parse(labelsText)
        if keepsEdit(.runnerLabels, wasUnreadable: wasUnreadable, matchesPrevious: labels == previous) { return }
        touched.remove(.runnerLabels)
        // A trailing comma starts the next label even though it doesn't change the parsed list yet.
        if labels != saved { labelsText = RunnerLabels.text(saved) }
    }

    func updateXcode(from previous: URL?, to saved: URL?, wasUnreadable: Bool, needsPlaceholder: Bool) {
        needsXcodePlaceholder = needsPlaceholder
        let matches = xcodePath == previous?.path(percentEncoded: false)
        if keepsEdit(.xcode, wasUnreadable: wasUnreadable, matchesPrevious: matches) { return }
        resetXcode(to: saved)
    }

    func updateBuildService(from previous: URL?, to saved: URL?, wasUnreadable: Bool) {
        let matches = buildServicePath == previous?.path(percentEncoded: false) ?? ""
        if keepsEdit(.buildService, wasUnreadable: wasUnreadable, matchesPrevious: matches) { return }
        resetBuildService(to: saved)
    }

    func updateStorage(from previous: URL?, to saved: URL?, wasUnreadable: Bool) {
        let matches = storagePath == previous?.path(percentEncoded: false) ?? ""
        if keepsEdit(.storage, wasUnreadable: wasUnreadable, matchesPrevious: matches) { return }
        resetStorage(to: saved)
    }

    func editedFields(in report: HostSettingsReport) -> Set<RunnerSetting> {
        var fields: Set<RunnerSetting> = []
        if pool.isEdited { fields.insert(.pool) }
        if RunnerLabels.parse(runnerLabels) != report.runnerLabels
            || (report.runnerLabelsReadError != nil && touched.contains(.runnerLabels)) {
            fields.insert(.runnerLabels)
        }
        if xcodePath != report.savedDeveloperDirectory?.path(percentEncoded: false)
            || (report.xcodeError != nil && touched.contains(.xcode)) {
            fields.insert(.xcode)
        }
        if buildService != report.savedBuildService?.path(percentEncoded: false) ?? ""
            || (report.buildServiceError != nil && touched.contains(.buildService)) {
            fields.insert(.buildService)
        }
        if storageDirectory != report.savedStorageDirectory?.path(percentEncoded: false) ?? ""
            || (report.storageReadError != nil && touched.contains(.storage)) {
            fields.insert(.storage)
        }
        return fields
    }

    func revert(to report: HostSettingsReport) {
        errors.removeAll()
        pool.revert()
        resetLabels(to: report.runnerLabels)
        resetXcode(to: report.savedDeveloperDirectory)
        resetBuildService(to: report.savedBuildService)
        resetStorage(to: report.savedStorageDirectory)
    }
}

@MainActor @Observable
final class HostSettingsDraft {
    enum Field { case jobOptions, swiftBuild, repositories }

    let save = SettingsSave<Field>()
    var jobOptions = HostJobOptions.Edits()
    var jobOptionsError: String?
    var swiftBuild: SwiftBuildSelection?
    var swiftBuildError: String?

    func saveJobOptions(using write: (HostJobOptions.Edits) async throws -> Void) async {
        let edits = jobOptions
        do {
            try await write(edits)
            if jobOptions == edits { jobOptions = .init() }
            jobOptionsError = nil
        } catch { jobOptionsError = error.localizedDescription }
    }

}

@MainActor @Observable
final class HostSettingsModel {
    let installation: HostInstallation
    let developmentSigningFiles: DevelopmentSigning.Files
    let pool: HostExecutionPool
    let github: GitHubHostSettings
    /// This Mac's pairings with its coordinator and the paired Macs that show it.
    let management: HostManagement
    /// The managed runners.
    let managedMacs: PairedMacs
    /// Answers a paired Mac's requests about the managed runners.
    let managedMacsRelay = ManagedMacsRelay()
    let simulatorRuntimes = SimulatorRuntimeManager()
    private let listInstalledXcodes: @Sendable () -> [InstalledXcode]
    /// Runs the builds and tests that clients send to this Mac.
    let operations: RemoteOperations
    @ObservationIgnored lazy var audit = AuditLog(root: installation.hostRoot)
    @ObservationIgnored var auditReports: [UUID: AuditReportState] = [:]
    @ObservationIgnored var auditDelivery: Task<Void, Never>?
    @ObservationIgnored var auditDeliveryError = false
    @ObservationIgnored lazy var sharedCompilerCache = SharedCompilerCache(settings: self)
    let beginActivity: RunActivity.Begin
    // Only the coordinator records the run in history. The submission ID survives forwarding back to this Mac.
    var runsFromCoordinator: [UUID: HostRun] = [:]
    var archivesFromCoordinator = 0
    let repositoryStore: (Int) -> any SecretStore
    @ObservationIgnored private var finishedHostUpdates: Set<UUID> = []
    @ObservationIgnored private var nativeStorageTasks = 0
    enum GitHubFinishReport {
        case pending
        case blocked(HostLinkError)

        init(retrying error: any Error) {
            if let error = error as? HostLinkError {
                switch error {
                case .rejected, .incompatible: self = .blocked(error); return
                default: break
                }
            }
            self = .pending
        }

        var failure: String? {
            if case .blocked(let error) = self { return error.localizedDescription }
            return nil
        }
    }
    @ObservationIgnored var nativeFinishingJobs: [UUID: GitHubFinishReport] = [:]
    var nativeFinishReports: Int { nativeFinishingJobs.count }
    @ObservationIgnored var signingRequests = 0
    @ObservationIgnored var developmentTests: [UUID: DevelopmentSigningJob.Checkout] = [:]
    @ObservationIgnored lazy var releaseKeys = ReleaseKeychain(store: KeychainSecretStore.releaseKeys(hostRoot: installation.hostRoot),
                                                          localStore: KeychainSecretStore.localKeys(hostRoot: installation.hostRoot))
    @ObservationIgnored let keyJobs = KeyJobs()
    @ObservationIgnored lazy var distribution = DistributionManager(
        root: installation.hostRoot.appending(path: "Distribution"), service: LocalDistributionService(settings: self), keys: releaseKeys,
        archiveStorage: { [weak self] in
            guard let storage = self?.operations.storage else { throw HostSettingsError("Storage unavailable.") }
            return storage
        },
        audit: { [weak self] event in self?.recordDistribution(event) }
    )

    var activeRuns: RunReport {
        var report = RunReport(runs: operations.history.unfinishedRuns, distributions: distribution.ledger.runs.filter { $0.stage.inProgress })
        managedMacs.identifySubmitters(in: &report)
        return report
    }

    func workFromCoordinator(excluding submissions: [UUID] = []) -> InterruptedWork {
        InterruptedWork(runs: runsFromCoordinator.keys.count { !submissions.contains($0) }, archives: archivesFromCoordinator)
    }

    func quitConsequence(githubJobs: Int, clientJobs: ClientJobs) -> String? {
        let submitted = Set(clientJobs.activeJobs.map(\.id))
        var work = workFromCoordinator(excluding: submitted.map(\.submission))
        let report = activeRuns
        for run in report.runs where !submitted.contains(run.id) { work.include(run) }
        for run in report.distributions ?? [] { work.include(run) }
        work.archives += distribution.preparingArchiveCount()
        work.signingRequests = signingRequests
        work.githubJobs = githubJobs
        work.vmJobs = vmControls?.activeSlots.count ?? 0
        let relay = report.runs.contains { $0.runnerID != nil } ? " This includes work on managed runners." : ""
        return Self.quitMessage(hosted: work.message(for: .quit).map { $0 + relay }, client: clientJobs.quitConfirmation)
    }

    static func quitMessage(hosted: String?, client: ClientJobs.QuitConfirmation?) -> String? {
        let services = "Quitting stops runner services and VMs on this Mac."
        if let client {
            return [hosted, client.runMessage, services].compactMap { $0 }.joined(separator: "\n\n")
        }
        return hosted.map { $0 + " " + services }
    }

    private(set) var runnerEnvironment: RunnerEnvironment.Detection?
    private(set) var resourceHistory = RunnerMetricHistory()
    @ObservationIgnored private var resourceSampler = RunnerMetricSampler()

    func sampleResources() { resourceHistory.append(resourceSampler.sample()) }

    var hostState = HostState.starting {
        didSet {
            if hostState != oldValue {
                recordChange("runner.availability", details: ["state": hostState.rawValue])
            }
        }
    }
    private enum Pause {
        case accepting, updating, paused
        init(_ installation: HostInstallation) {
            self = installation.savedPaused ? .paused : installation.intake.isUpdating ? .updating : .accepting
        }
    }
    private var pause: Pause
    var savedPaused: Bool { pause == .paused }
    var isPaused: Bool { pause != .accepting }
    private(set) var pausedWorkloads: Set<RunnerWorkload>
    private var pauseChangeError: String?
    private(set) var pausePublicationError: String?
    var pauseError: String? { pauseChangeError ?? pausePublicationError }
    private(set) var workloadPauseErrors: [RunnerWorkload: String] = [:]
    var registeredEnvironmentLabels: [String] = []
    private(set) var runnerLabels: [String] = [] {
        didSet { runnerDraft.updateLabels(from: oldValue, to: runnerLabels, wasUnreadable: runnerLabelsReadError != nil) }
    }
    private(set) var runnerLabelsReadError: String?
    let runnerDraft = RunnerSettingsDraft()
    var publicVM: PublicRunnerStatus?
    var vmSetup: VMSetupStatus?
    var vmSetupRequests: AsyncStream<VMSetupSubmission>.Continuation?

    func prepareVM(_ setup: VMSetupRequest) throws {
        guard try !isUpdatingHost() else { throw HostAvailability.busy }
        guard let status = vmSetup, !status.isRunning, let vmSetupRequests, !hasAcceptedRestart, hostState != .stopping else {
            throw HostSettingsError("VM setup is unavailable or already running. Refresh this Mac and try again.")
        }
        let setup = try setup.validated(xcodes: installedXcodes)
        guard case .enqueued = vmSetupRequests.yield(.init(request: setup, coordinator: management.coordinator)) else {
            throw HostSettingsError("VM setup stopped. Refresh this Mac and try again.")
        }
        vmSetup = VMSetupStatus(phase: .running("Starting setup"))
        if AuditOperation.current == nil { recordChange("configuration.prepareVM", "pending") }
    }

    var maximumVMCount = 0
    var vmError: String?
    let vmGuestCleanup = VMGuestCleanup()
    var vmControls: PublicRunnerControls?

    func changeVM(_ operation: PublicRunnerChange.Operation, target: PublicRunnerChange.Target,
                  requester: UUID? = nil, source: String = "app") async throws {
        var event: AuditEvent?
        if case .setPaused(let value) = operation {
            event = pauseEvent(value, vm: target, requester: requester, source: source)
        }
        var saved = false
        defer { recordPause(event, succeeded: saved) }
        guard publicVM?.target == target, let controls = vmControls else {
            throw HostSettingsError("The VM service changed. Refresh this Mac and try again.")
        }
        switch operation {
        case .setPaused, .saveStorage: break
        default: throw HostSettingsError("Change VM capacity with the other runner limits.")
        }
        let previous = publicVM?.details
        let edit = PublicRunnerChange(id: UUID(), operation: operation)
        await controls.apply(edit)
        if let message = controls.receipt?.error { throw HostSettingsError(message) }
        saved = true
        publicVM?.details?.isPaused = controls.isPaused
        let volumes = publicVM?.details?.storage?.volumes
        publicVM?.details?.storage = controls.storage?.status(volumes: volumes)
        if AuditOperation.current == nil, case .saveStorage = operation {
            recordSetting("vmStorage", previous: previous?.auditValues("vmStorage") ?? [:],
                          current: publicVM?.details?.auditValues("vmStorage") ?? [:])
        }
    }
    /// Writes in progress include requests from other Macs, independent of what this window queued.
    private(set) var writes: Set<RunnerSetting> = []
    var configurationOperations = 0
    var configurationWorkForUpdate: Int {
        configurationOperations + writes.count + management.pairingWorkForUpdate + managedMacs.pairingWorkForUpdate + managedMacs.configurationWorkForUpdate
    }
    var isApplyingPoolConfiguration: Bool { writes.contains(.pool) }
    var runners: [RunnerSettingsRow] = []
    var runnerScanError: String?
    private(set) var additionalPoolStatus: [String: HostExecutionPool.Status] = [:]
    private(set) var poolStatus: HostExecutionPool.Status?
    private(set) var poolError: String?
    private(set) var defaultPoolError: String?
    private(set) var simulatorPoolError: String?
    private(set) var configurationCleanupError: String?
    var hasLoadedPoolStatus: Bool { poolAppliedSample != nil }
    let hostDraft = HostSettingsDraft()
    private(set) var activeStorageDirectory: URL?
    var jobStorage: RunnerStorageSample?
    private(set) var externalVolumes: [RunnerVolume]?

    func refreshExternalVolumes() async {
        externalVolumes = await RunnerVolume.mountedExternalVolumes(storageDirectory: activeStorageDirectory)
    }

    private(set) var storageError: String?
    private var signingCleanup: [UUID: DevelopmentSigning.CleanupFailure] = [:]
    var developmentSigningCleanupError: String? {
        guard !signingCleanup.isEmpty else { return nil }
        return signingCleanup.values.map(\.localizedDescription).sorted().joined(separator: " ") + " Retrying automatically."
    }
    private(set) var storageReadError: String?
    private(set) var savedStorageDirectory: URL? {
        didSet { runnerDraft.updateStorage(from: oldValue, to: savedStorageDirectory, wasUnreadable: storageReadError != nil) }
    }
    private(set) var savedDeveloperDirectory: URL? {
        didSet {
            runnerDraft.updateXcode(
                from: oldValue, to: savedDeveloperDirectory, wasUnreadable: xcodeError != nil, needsPlaceholder: false
            )
        }
    }
    private(set) var installedXcodes: [InstalledXcode] = []
    private(set) var savedXcodeIsMissing = false
    private(set) var xcodeStorageAccess = XcodeStorageAccess.unknown
    private(set) var mountedJobStorage: HostInstallation.Storage?
    private(set) var xcodeStoragePreparationError: String?

    var macOSStorage: HostInstallation.Storage? {
        guard case .readable(let directory, _) = xcodeStorageAccess, directory == mountedJobStorage?.directory else { return nil }
        return mountedJobStorage
    }
    private(set) var xcodeError: String?
    private(set) var savedBuildService: URL? {
        didSet { runnerDraft.updateBuildService(from: oldValue, to: savedBuildService, wasUnreadable: buildServiceError != nil) }
    }
    private(set) var savedBuildServiceIsMissing = false
    private(set) var buildServiceError: String?
    private(set) var jobOptions: HostJobOptions? {
        didSet {
            refreshSwiftBuildStatus()
            if let jobOptions, jobOptions.swiftBuild == nil, oldValue == nil || oldValue?.swiftBuild != nil {
                github.dispatch.schedule()
            }
        }
    }
    private(set) var jobOptionsReadError: String?
    private(set) var swiftBuildInstalled: Bool?
    @ObservationIgnored fileprivate private(set) var pendingSwiftBuild: UUID?

    // Local views reuse this sample. Synchronization checks the receipt on every read.
    private func refreshSwiftBuildStatus() {
        swiftBuildInstalled = jobOptions?.swiftBuild?.isInstalled(in: installation.hostRoot)
    }

    /// A pairing change immediately selects the new owner's defaults, even on read-only storage.
    func refreshJobOptions(managementChanged: Bool = false) {
        if managementChanged { pendingSwiftBuild = nil }
        do { _ = try optionsForJobs() }
        catch {
            jobOptions = nil
            jobOptionsReadError = error.localizedDescription
        }
    }

    func optionsForJobs() throws -> HostJobOptions {
        let options = try installation.parameters.read().options(managedBy: management.coordinator?.id)
        jobOptions = options
        jobOptionsReadError = nil
        return options
    }

    @discardableResult
    func saveJobOptions(_ edits: HostJobOptions.Edits) async throws -> [String: String] {
        try requireConfigurationAdmission()
        configurationOperations += 1
        defer { configurationOperations -= 1 }
        guard management.coordinator == nil else { throw HostSettingsError("Edit job defaults on the coordinator.") }
        let release: SwiftBuildRelease?
        if case .github(let source, let tag) = edits.swiftBuild {
            let id = UUID()
            pendingSwiftBuild = id
            let initial = jobOptions
            defer { if pendingSwiftBuild == id { pendingSwiftBuild = nil } }
            release = try await github.installSwiftBuild(from: source, tag: tag)
            guard management.coordinator == nil, pendingSwiftBuild == id else {
                throw HostSettingsError("The Swift Build selection changed during the download. The previous request was not applied.")
            }
            guard edits.swiftBatching == nil || initial?.swiftBatchCount == jobOptions?.swiftBatchCount,
                  edits.entries.keys.allSatisfy({ initial?[$0] == jobOptions?[$0] }) else {
                throw HostSettingsError("Job defaults changed during the download. Reload them before saving these edits.")
            }
        } else {
            if edits.swiftBuild == .runnerDefault { pendingSwiftBuild = nil }
            release = nil
        }
        let previous = HostSettingsReport(self).auditValues("jobDefaults")
        jobOptions = try installation.parameters.update(edits, release: release) { options in
            // A fresh Mac needs both the enabled defaults and the archive in one frame.
            if let release = options.swiftBuild {
                let archive = try Data(contentsOf: release.archiveURL(in: installation.hostRoot), options: .mappedIfSafe)
                let message = HostLinkRequest.syncJobOptions(options.enabledEntries, archive: archive)
                _ = try HostLink.payload(message, binary: message.isChunk, limit: HostLink.messageLimit)
            }
        }
        jobOptionsReadError = nil
        recordSetting("jobDefaults", previous: previous, current: HostSettingsReport(self).auditValues("jobDefaults"))
        return previous
    }

    func applyJobOptions(
        _ options: HostJobOptions, from coordinator: UUID, archive: Data? = nil,
        install: (SwiftBuildRelease, Data, URL) async throws -> Void = { try await $0.install($1, in: $2) }
    ) async throws {
        guard try !isUpdatingHost() else { throw HostAvailability.busy }
        configurationOperations += 1
        defer { configurationOperations -= 1 }
        guard management.coordinator?.id == coordinator else { throw HostSettingsError("Only the coordinator can supply job defaults.") }
        // A reconnect may deliver a newer snapshot while the previous package is unpacking.
        pendingSwiftBuild = nil
        if let release = options.swiftBuild {
            if let archive {
                let id = UUID()
                pendingSwiftBuild = id
                defer { if pendingSwiftBuild == id { pendingSwiftBuild = nil } }
                try await install(release, archive, installation.hostRoot)
                try Task.checkCancellation()
                guard management.coordinator?.id == coordinator, pendingSwiftBuild == id else {
                    throw HostSettingsError("Job defaults changed during installation. The previous settings were not applied.")
                }
            } else if release != jobOptions?.swiftBuild, !release.isInstalled(in: installation.hostRoot) {
                throw HostSettingsError("Waiting for the coordinator to send Swift Build.")
            }
        }
        try installation.parameters.inherit(options, from: coordinator)
        jobOptions = options
        jobOptionsReadError = nil
    }

    /// The installed Xcodes are listed again after this long, because listing them reads every Xcode's version.
    private static let xcodeListLifetime = Duration.seconds(30)
    private var xcodesListedAt: ContinuousClock.Instant?
    /// Stops the service and has launchd start it again. `nil` for a service that launchd did not start.
    var restartHost: (@MainActor () -> Void)?
    /// Whether this Mac accepted a paired Mac's request to restart. It then takes no other change, whatever state the
    /// service reaches before it stops.
    private(set) var hasAcceptedRestart = false

    /// - Parameters:
    ///   - installedXcodes: Lists the Xcode apps on this Mac. Tests pass a list in place of Launch Services.
    ///   - poolStatusReader: Reads execution leases and limits. Tests can suspend an actual IO result.
    ///   - storageAvailabilityReader: Checks job directories. Tests can suspend the actual IO result.
    ///   - operationTool: The command-line tool that runs a paired Mac's build or test. Tests pass a script in place
    ///     of the app's `xcode-runner`.
    init(
        installation: HostInstallation, github: GitHubHostSettings? = nil,
        management: HostManagement? = nil, managedMacs: PairedMacs? = nil,
        installedXcodes: @escaping @Sendable () -> [InstalledXcode] = InstalledXcode.installed,
        poolStatusReader: @escaping @Sendable (HostExecutionPool) async throws -> [RunnerWorkload: HostExecutionPool.Status] = { try await $0.workloadStatuses() },
        storageAvailabilityReader: @escaping @Sendable (HostInstallation.Storage) async throws -> Void = { try await RemoteOperations.requireStorage($0) },
        operationTool: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/xcode-runner"),
        operationKeepaliveTimeout: Duration = RemoteOperation.keepaliveTimeout,
        beginActivity: @escaping RunActivity.Begin = RunActivity.begin,
        repositoryStore: ((Int) -> any SecretStore)? = nil
    ) {
        self.repositoryStore = repositoryStore ?? { id in
            KeychainSecretStore.repository(id, hostRoot: installation.hostRoot)
        }
        self.installation = installation
        developmentSigningFiles = DevelopmentSigning.Files(installation)
        pause = Pause(installation)
        self.pausedWorkloads = installation.pausedWorkloads()
        // Reading status leaves an unconfigured pool unchanged.
        self.pool = HostExecutionPool(directory: installation.poolDirectory)
        self.poolStatusReader = poolStatusReader
        self.storageAvailabilityReader = storageAvailabilityReader
        self.listInstalledXcodes = installedXcodes
        let hostManagement = management ?? HostManagement(
            store: KeychainSecretStore.managingHost(hostRoot: installation.hostRoot), name: HostPane.macName
        )
        self.management = hostManagement
        self.beginActivity = beginActivity
        self.operations = RemoteOperations(installation: installation, tool: operationTool, runnerName: hostManagement.name,
                                           keepaliveTimeout: operationKeepaliveTimeout, beginActivity: beginActivity)
        self.github = github ?? GitHubHostSettings(detectEnvironment: { installation in
            let owner = await hostManagement.coordinator?.id
            let defaults = try installation.parameters.read().options(managedBy: owner)
            let environment = try await RunnerEnvironment.detect(installation, jobXcode: defaults.values(for: .environment)["DEVELOPER_DIR"])
            await MainActor.run { hostManagement.settings?.runnerEnvironment = environment }
            return environment
        }, installation: installation, pool: pool)
        self.managedMacs = managedMacs ?? PairedMacs(
            store: KeychainSecretStore.managedMacs(hostRoot: installation.hostRoot), name: HostPane.macName, role: .coordinator
        )
        refreshStorageSelection()
        refreshJobOptions()
        refreshXcodes()
        refreshBuildService()
        refreshRunnerLabels()
        // The Macs paired with this Mac read and change its settings through the owner of this Mac's window.
        self.operations.host = self
        self.management.settings = self
        self.managedMacs.managingHost = self
        self.github.pairedMacs = self.managedMacs
        self.github.management = self.management
        for queue in self.github.jobQueues {
            queue.host = self
            queue.audit = audit
        }
    }

    func recordSigningCleanup(_ error: DevelopmentSigning.CleanupFailure) {
        signingCleanup[UUID()] = error
        FileHandle.standardError.write(Data("Development signing cleanup: \(error.localizedDescription)\n".utf8))
    }

    func retrySigningCleanup() async {
        guard !signingCleanup.isEmpty else { return }
        for (id, previous) in signingCleanup {
            do {
                try await developmentSigningFiles.retry(previous)
                signingCleanup[id] = nil
            } catch let remaining as DevelopmentSigning.CleanupFailure {
                signingCleanup[id] = remaining
            } catch {
                FileHandle.standardError.write(Data("Development signing cleanup: \(error.localizedDescription)\n".utf8))
            }
        }
    }

    // Every native job uses the runner account's Keychain search list and
    // profiles. Recover them before publishing storage to any local queue.
    func recoverDevelopmentSigningFiles() async throws {
        while true {
            try Task.checkCancellation()
            do {
                try await developmentSigningFiles.recover()
                try Task.checkCancellation()
                storageError = nil
                hostState = .preparingStorage
                return
            } catch {
                try Task.checkCancellation()
                storageDidBecomeUnavailable(error)
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    func storageDidBecomeAvailable(_ storage: HostInstallation.Storage) {
        activeStorageDirectory = storage.directory
        operations.storage = storage
        operations.sharedCompilerCache = sharedCompilerCache
        sharedCompilerCache.attach(storage)
        github.storageIsReady = true
        storageError = nil
        if savedStorageDirectory == nil {
            savedStorageDirectory = storage.directory
        }
    }

    func storageDidBecomeUnavailable(_ error: any Error) {
        github.storageIsReady = false
        storageError = "Storage is unavailable: \(error.localizedDescription) Retrying automatically."
        hostState = .waitingForStorage
    }

    func storagePreparationIsTakingLonger() {
        storageError = nil
        hostState = .stillPreparingStorage
    }

    func storagePreparationFailed(_ error: any Error) {
        github.storageIsReady = false
        storageError = "Could not prepare storage: \(error.localizedDescription)"
        hostState = .needsAttention
    }

    /// Whether the storage folder can be edited and saved. It stays available while the service needs attention.
    var canEditStorage: Bool { !writes.contains(.storage) && hostState != .stopping && !hasAcceptedRestart }

    /// A restart waits for a save in progress, whose folder or limit the next launch would otherwise not have.
    var canRestart: Bool {
        restartHost != nil && vmSetup?.isRunning != true && hostState != .stopping && !hasAcceptedRestart && writes.isDisjoint(with: [.pool, .storage])
            && (try? isUpdatingHost()) == false
    }

    /// Restarts the service, which applies a saved storage folder. Runner services stop until it has started again.
    func restart() {
        guard canRestart else { return }
        recordChange("configuration.restartRequested")
        restartHost?()
    }

    private func refreshRunnerLabels() {
        do {
            runnerLabels = try installation.runnerLabels()
            runnerLabelsReadError = nil
        } catch {
            runnerLabelsReadError = "Could not read the runner labels: \(error.localizedDescription) Save new labels to replace them."
        }
    }

    /// Saves the edited labels from this Mac's window, and puts them on this Mac's runners when this Mac registers
    /// them itself.
    func saveRunnerLabelsInput() async {
        guard !writes.contains(.runnerLabels) else { return }
        writes.insert(.runnerLabels)
        defer { writes.remove(.runnerLabels) }
        let before = HostSettingsReport(self).auditValues("labels")
        do {
            let previous = runnerLabels
            let wasUnreadable = runnerLabelsReadError != nil
            try saveRunnerLabels(RunnerLabels.parse(runnerDraft.runnerLabels))
            recordSetting("labels", previous: before, current: HostSettingsReport(self).auditValues("labels"))
            runnerDraft.errors[.runnerLabels] = nil
            runnerDraft.resetLabels(to: runnerLabels)
            if wasUnreadable || runnerLabels != previous { await github.synchronize() }
        } catch {
            recordChange("configuration.labels", "failed")
            runnerDraft.errors[.runnerLabels] = error.localizedDescription
        }
    }

    /// Saves the labels for this Mac's runners, from this Mac's window or from a Mac paired with it.
    private func saveRunnerLabels(_ labels: [String]) throws(HostSettingsError) {
        let labels = try RunnerLabels.validated(labels)
        // A synchronization that already read the list would leave the runners with the earlier one.
        guard hostState != .stopping, !hasAcceptedRestart, !github.isBusy else {
            throw HostSettingsError("\(HostPane.macName) cannot save runner labels now. Try again in a moment.")
        }
        do {
            try installation.saveRunnerLabels(labels)
        } catch {
            throw HostSettingsError("Could not save the runner labels: \(error.localizedDescription)")
        }
        runnerLabels = labels
        runnerLabelsReadError = nil
    }

    /// Reads the record again, which can change outside this window as the saved storage folder and Xcode can. The
    /// scan of the runner services calls this, because reading the pool's status can wait for another process.
    func refreshPause() throws(HostSettingsError) {
        let previous = pause
        let previousWorkloads = pausedWorkloads
        pause = Pause(installation)
        pausedWorkloads = installation.pausedWorkloads()
        do {
            let changed = try operations.refreshWaiterPublication()
            pausePublicationError = nil
            if changed || previous != pause || previousWorkloads != pausedWorkloads { admissionQueueDidChange() }
        } catch {
            pausePublicationError = error.localizedDescription
            admissionQueueDidChange()
            throw error
        }
    }

    func pausePublicationFailed(_ error: HostSettingsError) {
        pausePublicationError = error.localizedDescription
        admissionQueueDidChange()
    }

    /// Pauses or resumes this Mac from its own window.
    func setPaused(_ isPaused: Bool) {
        do {
            try savePaused(isPaused, requester: nil, source: "app")
            pauseChangeError = nil
        } catch {
            pauseChangeError = error.localizedDescription
        }
    }

    func setWorkloadPaused(_ isPaused: Bool, workload: RunnerWorkload) {
        do {
            try saveWorkloadPaused(isPaused, workload: workload, requester: nil, source: "app")
            workloadPauseErrors[workload] = nil
        } catch { workloadPauseErrors[workload] = error.localizedDescription }
    }

    private func saveWorkloadPaused(_ isPaused: Bool, workload: RunnerWorkload,
                                    requester: UUID?, source: String) throws(HostSettingsError) {
        let event = pauseEvent(isPaused, workload: workload, requester: requester, source: source)
        var saved = false
        defer { recordPause(event, succeeded: saved) }
        guard hostState != .stopping, !hasAcceptedRestart else {
            throw HostSettingsError("\(HostPane.macName) cannot change queue admission now. Try again in a moment.")
        }
        do {
            try installation.saveWorkloadPaused(isPaused, workload: workload)
            saved = true
        } catch {
            throw HostSettingsError("Could not change \(workload.commandName) admission on \(HostPane.macName): \(error.localizedDescription)")
        }
        // A persisted edit succeeds; refreshPause retains any publication warning in its report.
        try? refreshPause()
    }

    var nativeStorageWorkForUpdate: Int {
        nativeStorageTasks + (hostState == .running ? 0 : 1) + (writes.contains(.storage) ? 1 : 0)
    }

    /// Keep this Mac available while a remote assignment or a request that needs execution blocks replacement.
    func pauseForUpdate(_ id: UUID) throws -> HostUpdatePause {
        guard !finishedHostUpdates.contains(id) else { throw HostSettingsError("This host update request has already finished.") }
        recoverVMGuestCleanupForUpdate()
        guard try !updateNeedsExecution() else { return .waiting }
        try installation.pauseForUpdate(id)
        try refreshPause()
        return .acquired
    }

    func requireActiveUpdate(_ id: UUID) throws {
        guard !finishedHostUpdates.contains(id), try installation.updatePauseID() == id else {
            throw HostSettingsError("The host update request no longer owns this pause.")
        }
    }

    @discardableResult
    func finishUpdate(_ id: UUID) throws -> HostSettingsError? {
        // A disconnected XPC client may still have an acquisition task queued on this actor.
        finishedHostUpdates.insert(id)
        try installation.finishUpdate(id)
        do { try refreshPause(); return nil }
        catch { return error }
    }

    /// Saves whether this Mac takes new jobs, from this Mac's window or from a Mac paired with it. The service stops
    /// and starts its runner services at its next scan of them.
    private func savePaused(_ isPaused: Bool, requester: UUID?, source: String) throws(HostSettingsError) {
        let event = pauseEvent(isPaused, requester: requester, source: source)
        var saved = false
        defer { recordPause(event, succeeded: saved) }
        guard hostState != .stopping, !hasAcceptedRestart else {
            throw HostSettingsError("\(HostPane.macName) cannot \(isPaused ? "pause" : "resume") now. Try again in a moment.")
        }
        do {
            try installation.savePaused(isPaused)
            saved = true
        } catch {
            throw HostSettingsError("Could not \(isPaused ? "pause" : "resume") \(HostPane.macName): \(error.localizedDescription)")
        }
        // Keep a confirmed saved policy distinct from its fallible queue publication.
        try? refreshPause()
    }

    func saveStorageSelection() async {
        guard canEditStorage else { return }
        let before = HostSettingsReport(self).auditValues("storage")
        do {
            let directory = try await saveStorageDirectory(runnerDraft.storageDirectory)
            recordSetting("storage", previous: before, current: HostSettingsReport(self).auditValues("storage"))
            runnerDraft.resetStorage(to: directory)
            runnerDraft.errors[.storage] = nil
        } catch {
            recordChange("configuration.storage", "failed")
            runnerDraft.errors[.storage] = error.localizedDescription
        }
    }

    /// Saves a storage folder from this Mac's window or from a Mac paired with it.
    private func saveStorageDirectory(_ path: String) async throws(HostSettingsError) -> URL {
        // Another Mac's pane cannot choose a folder on this Mac, so the message offers only a path.
        guard path.hasPrefix("/") else { throw HostSettingsError("Enter an absolute folder path.") }
        writes.insert(.storage)
        defer { writes.remove(.storage) }
        do {
            let directory = try await installation.requestStorageDirectory(URL(filePath: path))
            savedStorageDirectory = directory
            storageReadError = nil
            return directory
        } catch {
            throw HostSettingsError("Could not save the storage folder: \(error.localizedDescription)")
        }
    }

    func chooseStorageDirectory() async {
        guard canEditStorage else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Storage Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        let response: NSApplication.ModalResponse
        if let window = NSApplication.shared.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        if response == .OK, let directory = panel.url {
            runnerDraft.storageDirectory = directory.path(percentEncoded: false)
        }
    }

    func chooseBuildService() async {
        let panel = NSOpenPanel()
        panel.title = "Choose Build Service"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // The executable is inside a bundle.
        panel.treatsFilePackagesAsDirectories = true
        let response: NSApplication.ModalResponse
        if let window = NSApplication.shared.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        if response == .OK, let executable = panel.url {
            runnerDraft.buildService = executable.path(percentEncoded: false)
        }
    }

    /// A coordinator must remove its runners before another coordinator can take over its registrations.
    var canAllowManagement: Bool { managedMacs.macs.isEmpty }
    var canAddMacs: Bool { management.coordinator == nil && management.pairingWindow?.role != .coordinator }

    func trimSimulatorPool() async {
        do {
            try await pool.removeExcessSimulators()
            simulatorPoolError = nil
        } catch is CancellationError {
            return
        } catch {
            simulatorPoolError = "Could not clean up idle Simulators: \(error.localizedDescription)"
        }
    }

    /// Reads the saved Xcode, which the CLI and MCP can change, and lists the installed ones when the list is old.
    private func refreshXcodes() {
        do {
            savedDeveloperDirectory = try installation.developerDirectory()
            xcodeError = nil
        } catch {
            runnerDraft.updateXcode(
                from: savedDeveloperDirectory, to: savedDeveloperDirectory,
                wasUnreadable: xcodeError != nil, needsPlaceholder: savedDeveloperDirectory == nil
            )
            xcodeError = "Could not read the saved Xcode: \(error.localizedDescription) To replace it, choose an Xcode or “System selection” and click Save."
        }
        // The saved Xcode can be one that is not listed, such as a path through a symbolic link.
        savedXcodeIsMissing = savedDeveloperDirectory.map {
            !FileManager.default.fileExists(atPath: $0.path(percentEncoded: false))
        } ?? false
        if xcodeError != nil || savedXcodeIsMissing { xcodeStorageAccess = .unknown }
        if let xcodesListedAt, xcodesListedAt.duration(to: .now) < Self.xcodeListLifetime { return }
        installedXcodes = listInstalledXcodes()
        xcodesListedAt = .now
    }

    // A pending move takes effect at restart. Check the storage the jobs actually use.
    func refreshXcodeStorageAccess(
        in storage: HostInstallation.Storage,
        run: XcodeStorageAccess.Run = XcodeStorageAccess.runLipo,
        isExternal: @Sendable (URL) throws -> Bool = XcodeJobImage.isExternal
    ) async {
        do {
            if hostState == .running, try isUpdatingHost() { return }
        } catch {
            xcodeStoragePreparationError = error.localizedDescription
            return
        }
        nativeStorageTasks += 1
        defer { nativeStorageTasks -= 1 }
        let image = XcodeJobImage(storage: storage, installation: installation)
        var mounted = mountedJobStorage
        if let current = mounted {
            do {
                try await RemoteOperations.requireStorage(current)
                if current.directory.path != image.jobs.path { mounted = nil }
            } catch { mounted = nil }
        }
        // Do not carry a successful check across a remount, including a new
        // filesystem at the same path. A selection change invalidates the probe too.
        var cached = mounted == nil && mountedJobStorage != nil ? XcodeStorageAccess.unknown : xcodeStorageAccess
        while !Task.isCancelled {
            let selection = savedDeveloperDirectory
            let canCheck = xcodeError == nil && !savedXcodeIsMissing
            var access = XcodeStorageAccess.unknown
            var preparationError: String?
            if mounted == nil {
                if canCheck { access = await cached.checking(storage, selection: selection, run: run) }
                do {
                    // Recovery needs the image even when Xcode is missing or cannot read it.
                    mounted = try await image.prepare(createIfNeeded: access.deniedVolume != nil, isExternal: isExternal)
                } catch {
                    preparationError = error.localizedDescription
                    if !Task.isCancelled { print("Could not prepare macOS job storage: \(error.localizedDescription)") }
                }
            }
            if let mounted, canCheck {
                let check = await cached.checking(mounted, selection: selection, run: run)
                if case .readable = check {
                    access = check
                } else if access == .unknown {
                    access = await cached.checking(storage, selection: selection, run: run)
                }
            }
            guard !Task.isCancelled else { return }
            guard selection == savedDeveloperDirectory, canCheck == (xcodeError == nil && !savedXcodeIsMissing) else {
                cached = .unknown
                continue
            }
            mountedJobStorage = mounted
            xcodeStoragePreparationError = preparationError
            if access != xcodeStorageAccess { xcodeStorageAccess = access }
            return
        }
    }

    func saveXcodeSelection() async {
        guard !writes.contains(.xcode) else { return }
        let before = HostSettingsReport(self).auditValues("xcode")
        do {
            let previous = savedDeveloperDirectory
            let wasUnreadable = xcodeError != nil
            try saveDeveloperDirectory(runnerDraft.selectedXcode)
            recordSetting("xcode", previous: before, current: HostSettingsReport(self).auditValues("xcode"))
            runnerDraft.resetXcode(to: savedDeveloperDirectory)
            runnerDraft.errors[.xcode] = nil
            if wasUnreadable || savedDeveloperDirectory != previous { await github.synchronize() }
        } catch {
            recordChange("configuration.xcode", "failed")
            runnerDraft.errors[.xcode] = error.localizedDescription
        }
    }

    /// Saves the Xcode for this Mac's jobs from this Mac's window or from a Mac paired with it.
    private func saveDeveloperDirectory(_ path: String?) throws(HostSettingsError) {
        if let path, !path.hasPrefix("/") { throw HostSettingsError("Enter an absolute path to an Xcode's Contents/Developer folder.") }
        writes.insert(.xcode)
        defer { writes.remove(.xcode) }
        do {
            savedDeveloperDirectory = try installation.saveDeveloperDirectory(path.map { URL(filePath: $0) })
            refreshXcodes()
        } catch {
            throw HostSettingsError("Could not save the Xcode: \(error.localizedDescription)")
        }
    }

    /// Reads the saved build service, which the CLI and MCP can change.
    private func refreshBuildService() {
        refreshSwiftBuildStatus()
        do {
            savedBuildService = try installation.buildServiceExecutableURL()
            buildServiceError = nil
        } catch {
            runnerDraft.updateBuildService(from: savedBuildService, to: savedBuildService, wasUnreadable: buildServiceError != nil)
            buildServiceError = "Could not read the saved build service: \(error.localizedDescription) Save a path to replace it."
        }
        savedBuildServiceIsMissing = savedBuildService.map {
            !FileManager.default.fileExists(atPath: $0.path(percentEncoded: false))
        } ?? false
    }

    func saveBuildServiceSelection() async {
        guard !writes.contains(.buildService) else { return }
        let before = HostSettingsReport(self).auditValues("buildService")
        do {
            try saveBuildService(runnerDraft.buildService.isEmpty ? nil : runnerDraft.buildService)
            recordSetting("buildService", previous: before, current: HostSettingsReport(self).auditValues("buildService"))
            // The saved path is the entered one without its `.` and `..` components.
            runnerDraft.resetBuildService(to: savedBuildService)
            runnerDraft.errors[.buildService] = nil
        } catch {
            recordChange("configuration.buildService", "failed")
            runnerDraft.errors[.buildService] = error.localizedDescription
        }
    }

    /// Saves the build service for this Mac's jobs from this Mac's window or from a Mac paired with it.
    private func saveBuildService(_ path: String?) throws(HostSettingsError) {
        if let path, !path.hasPrefix("/") { throw HostSettingsError("Enter an absolute path to a build service's executable.") }
        writes.insert(.buildService)
        defer { writes.remove(.buildService) }
        do {
            savedBuildService = try installation.saveBuildServiceExecutableURL(path.map { URL(filePath: $0) })
            refreshBuildService()
        } catch {
            throw HostSettingsError("Could not save the build service: \(error.localizedDescription)")
        }
    }

    func refreshPoolStatus() async {
        if jobOptionsReadError != nil { refreshJobOptions() }
        if runnerLabelsReadError != nil { refreshRunnerLabels() }
        refreshStorageSelection()
        refreshXcodes()
        refreshBuildService()
        _ = startRunnerStorageSample()
        await readPoolSnapshot()
        if poolError == nil { runnerDraft.pool.update(from: poolStatus?.configuration) }
    }

    private func applyAdmissionSnapshot(_ statuses: [RunnerWorkload: HostExecutionPool.Status], generation: UInt64, sample: UInt64) {
        var statuses = statuses
        let status = statuses.removeValue(forKey: .simulator)
        additionalPoolStatus = Dictionary(uniqueKeysWithValues: statuses.map { ($0.key.rawValue, $0.value) })
        poolStatus = status
        poolError = nil
        poolAppliedSample = (generation, sample)
    }

    private func admissionSnapshotFailed(_ error: any Error, generation: UInt64, sample: UInt64) {
        additionalPoolStatus = [:]
        poolStatus = nil
        poolError = "Could not read the execution pool: \(error.localizedDescription)"
        poolAppliedSample = (generation, sample)
    }

    func admissionQueueDidChange() {
        poolSampleGeneration &+= 1
        startPoolSample()
    }

    private var sampledSlots: RunnerSlots {
        guard capacityObservation.minimum == nil, runnerStorageStatus != .unchecked,
              poolAppliedSample?.generation == poolSampleGeneration else {
            if let error = runnerStorageStatus.error ?? storageError {
                return RunnerSlots(state: .unavailable, available: 0, reason: error)
            }
            return RunnerSlots(state: capacityObservation.minimum == nil ? .refreshing : .stale, available: nil,
                               reason: capacityObservation.reason ?? "Refreshing execution capacity. Read status for current counts.")
        }
        let additional = Dictionary(uniqueKeysWithValues: additionalPoolStatus.compactMap { key, value in
            RunnerWorkload(rawValue: key).map { ($0, value) }
        })
        return RunnerSlots(pool: poolStatus, additional: additional, poolError: poolError,
                           storageError: runnerStorageStatus.error ?? storageError)
    }
    private var poolSampleGeneration: UInt64 = 0
    private var poolAppliedSample: (generation: UInt64, sample: UInt64)?
    @ObservationIgnored private var poolReadSequence: UInt64 = 0
    @ObservationIgnored private let poolStatusReader: @Sendable (HostExecutionPool) async throws -> [RunnerWorkload: HostExecutionPool.Status]
    @ObservationIgnored private var poolRead: Task<Void, Never>?
    @ObservationIgnored private var poolReaders: [UUID: (generation: UInt64, sample: UInt64, continuation: AsyncStream<UInt64>.Continuation)] = [:]

    @discardableResult
    private func readPoolSnapshot(minimum: UInt64? = nil) async -> UInt64? {
        if let minimum, let applied = poolAppliedSample,
           applied.generation == poolSampleGeneration, applied.sample >= minimum { return applied.sample }
        let id = UUID()
        let (events, continuation) = AsyncStream<UInt64>.makeStream()
        poolReaders[id] = (poolSampleGeneration, minimum ?? (poolReadSequence &+ 1), continuation)
        defer { poolReaders[id] = nil }
        startPoolSample()
        var iterator = events.makeAsyncIterator()
        return await iterator.next()
    }

    private func startPoolSample() {
        guard poolRead == nil else { return }
        poolRead = Task {
            while true {
                poolReadSequence &+= 1
                let sample = poolReadSequence
                let generation = poolSampleGeneration
                let result: Result<[RunnerWorkload: HostExecutionPool.Status], any Error>
                do { result = .success(try await poolStatusReader(pool)) }
                catch { result = .failure(error) }
                switch result {
                case .success(let statuses): applyAdmissionSnapshot(statuses, generation: generation, sample: sample)
                case .failure(let error): admissionSnapshotFailed(error, generation: generation, sample: sample)
                }
                // Each reader needs a sample begun after its request, not a quiet queue. Newer
                // changes keep capacity refreshing while the same background sampler continues.
                let completed = poolReaders.filter { $0.value.generation <= generation && $0.value.sample <= sample }
                for (id, reader) in completed {
                    reader.continuation.yield(sample)
                    reader.continuation.finish()
                    poolReaders[id] = nil
                }
                if generation == poolSampleGeneration, poolReaders.isEmpty { break }
            }
            poolRead = nil
        }
    }
    private enum RunnerStorageStatus: Equatable {
        case unchecked, available(UInt64), unavailable(UInt64, String)

        var sample: UInt64? {
            switch self {
            case .unchecked: nil
            case .available(let sample), .unavailable(let sample, _): sample
            }
        }
        var error: String? {
            if case .unavailable(_, let error) = self { return error }
            return nil
        }
    }
    private var runnerStorageStatus = RunnerStorageStatus.unchecked
    @ObservationIgnored private let storageAvailabilityReader: @Sendable (HostInstallation.Storage) async throws -> Void
    @ObservationIgnored private var storageReadSequence: UInt64 = 0
    @ObservationIgnored private var storageRead: Task<UInt64, Never>?
    @ObservationIgnored private var slotRead: Task<Void, Never>?
    @ObservationIgnored private var slotReaders: [UUID: (minimum: RunnerSlotMinimum, continuation: AsyncStream<RunnerSlotSample>.Continuation)] = [:]
    private struct RunnerSlotSample: Sendable {
        let generation: UInt64?
        let slots: RunnerSlots
    }
    private struct RunnerSlotMinimum {
        let pool: UInt64
        let storage: UInt64

        func hasReached(_ minimum: Self) -> Bool { pool >= minimum.pool && storage >= minimum.storage }
        func merging(_ other: Self) -> Self { .init(pool: max(pool, other.pool), storage: max(storage, other.storage)) }
        func earliest(_ other: Self) -> Self { .init(pool: min(pool, other.pool), storage: min(storage, other.storage)) }
    }
    // A reader deadline makes the display stale without declaring shared IO unsuccessful.
    private enum CapacityObservation {
        case current, refreshing(RunnerSlotMinimum, String)

        var minimum: RunnerSlotMinimum? {
            if case .refreshing(let minimum, _) = self { return minimum }
            return nil
        }
        var reason: String? {
            if case .refreshing(_, let reason) = self { return reason }
            return nil
        }
    }
    private var capacityObservation = CapacityObservation.current

    private var lastAdmission: Date?
    private var admissionReadError: String?

    var runnerSlots: RunnerSlots { reportedSlots(sampledSlots) }

    private func reportedSlots(_ sample: RunnerSlots) -> RunnerSlots {
        var result = sample.forHost(self)
        result.waitingJobIDs = sample.waitingJobIDs
        result.lastAdmission = lastAdmission
        result.admissionReadError = admissionReadError
        result.hasClientWork = hasClientWork ? true : nil
        return result
    }

    private func readRunnerStorageError() async -> String? {
        guard let storage = operations.storage else { return "Storage unavailable." }
        do {
            try await storageAvailabilityReader(storage)
            return nil
        } catch { return error.localizedDescription }
    }

    /// A reader's cancellation or deadline does not change the outcome of shared IO that remains in progress.
    func readRunnerSlots() async -> RunnerSlots {
        let deadline = HostLink.clock.now + HostLink.requestTimeout + HostLink.requestTimeout / 2
        let id = UUID()
        let minimum = RunnerSlotMinimum(pool: poolReadSequence &+ 1, storage: storageReadSequence &+ 1)
        defer { slotReaders[id] = nil }
        while true {
            let (events, continuation) = AsyncStream<RunnerSlotSample>.makeStream()
            slotReaders[id] = (minimum, continuation)
            startRunnerSlotSample()
            do {
                let sample = try await HostLink.before(deadline) {
                    var iterator = events.makeAsyncIterator()
                    guard let sample = await iterator.next() else { throw CancellationError() }
                    return sample
                }
                // Policy and waiter publication may change after yield, before this actor resumes.
                guard sample.generation == poolSampleGeneration else { continue }
                return reportedSlots(sample.slots)
            } catch {
                if !Task.isCancelled {
                    let required = capacityObservation.minimum.map { $0.merging(minimum) } ?? minimum
                    capacityObservation = .refreshing(required, error.localizedDescription)
                    startRunnerSlotSample()
                }
                let unavailable = RunnerSlots(state: .unknown, available: nil, reason: error.localizedDescription)
                return unavailable.forHost(self)
            }
        }
    }

    private var minimumPendingSlotRead: RunnerSlotMinimum? {
        var minimum = capacityObservation.minimum
        for reader in slotReaders.values { minimum = minimum.map { $0.earliest(reader.minimum) } ?? reader.minimum }
        return minimum
    }

    private func startRunnerSlotSample() {
        guard slotRead == nil else { return }
        slotRead = Task {
            while let minimum = minimumPendingSlotRead {
                async let storage = readRunnerStorageSample(minimum: minimum.storage)
                async let pool = readPoolSnapshot(minimum: minimum.pool)
                let storageSample = await storage
                guard let poolSample = await pool else { break }
                do {
                    lastAdmission = try await self.pool.latestAdmission()
                    admissionReadError = nil
                } catch { admissionReadError = error.localizedDescription }
                let sample = RunnerSlotMinimum(pool: poolSample, storage: storageSample)
                if let minimum = capacityObservation.minimum, sample.hasReached(minimum),
                   poolAppliedSample?.generation == poolSampleGeneration { capacityObservation = .current }
                let ready = slotReaders.filter { sample.hasReached($0.value.minimum) }
                for (id, reader) in ready {
                    reader.continuation.yield(.init(generation: poolAppliedSample?.generation, slots: sampledSlots))
                    reader.continuation.finish()
                    slotReaders[id] = nil
                }
            }
            slotRead = nil
        }
    }

    private func readRunnerStorageSample(minimum: UInt64) async -> UInt64 {
        if let sample = runnerStorageStatus.sample, sample >= minimum { return sample }
        return await startRunnerStorageSample().value
    }

    private func startRunnerStorageSample() -> Task<UInt64, Never> {
        if let storageRead { return storageRead }
        let read = Task {
            storageReadSequence &+= 1
            let sample = storageReadSequence
            let error = await readRunnerStorageError()
            runnerStorageStatus = error.map { .unavailable(sample, $0) } ?? .available(sample)
            storageRead = nil
            return sample
        }
        storageRead = read
        return read
    }

    private func refreshStorageSelection() {
        do {
            savedStorageDirectory = try installation.requestedStorageDirectory() ?? installation.storage()?.directory
            storageReadError = nil
        } catch {
            runnerDraft.updateStorage(from: savedStorageDirectory, to: savedStorageDirectory, wasUnreadable: storageReadError != nil)
            storageReadError = "Could not read the saved storage folder: \(error.localizedDescription)"
        }
    }

    /// Saves the default limit on a new installation, so runners can register and jobs can start before the limit is edited.
    func configureDefaultPool() async {
        configurationOperations += 1
        defer { configurationOperations -= 1 }
        do {
            let saved = try pool.configuration()
            if saved?.macOSJobs == nil || saved?.checkJobs == nil {
                try await pool.configureHosted(defaultMaximum: HostInstallation.defaultMaximumConcurrentJobs)
                admissionQueueDidChange()
            }
            defaultPoolError = nil
        } catch is CancellationError {
        } catch {
            defaultPoolError = "Could not save the default execution pool settings: \(error.localizedDescription)"
        }
    }

    var canApplyPoolConfiguration: Bool {
        hasLoadedPoolStatus && !isApplyingPoolConfiguration && !github.isBusy && hostState != .stopping && !hasAcceptedRestart
    }

    func applyPoolConfiguration() async {
        guard canApplyPoolConfiguration else { return }
        let changes: HostExecutionPool.ConfigurationUpdate
        do {
            changes = try runnerDraft.pool.changes(isNewPool: poolStatus == nil && poolError == nil)
        } catch {
            recordChange("configuration.limits", "failed")
            runnerDraft.errors[.pool] = error.localizedDescription
            return
        }
        writes.insert(.pool)
        defer { writes.remove(.pool) }
        let before = HostSettingsReport(self).auditValues("limits")
        do {
            let saved = try await savePoolConfiguration(changes)
            runnerDraft.errors[.pool] = nil
            runnerDraft.pool.reset(to: saved)
            await refreshPoolStatus()
            recordSetting("limits", previous: before, current: HostSettingsReport(self).auditValues("limits"))
            if changes.changesLimits { await github.synchronize() }
        } catch {
            recordChange("configuration.limits", "failed")
            runnerDraft.errors[.pool] = "Could not save the execution pool settings: \(error.localizedDescription)"
        }
    }

    /// Answers a paired Mac's request to read or change this Mac's settings, the way this Mac's window does.
    func answer(_ request: HostSettingsRequest, requester: UUID? = nil) async -> HostLinkReply {
        let field = request.auditedField
        var previous = field == "jobDefaults" ? nil : field.map { HostSettingsReport(self).auditValues($0) }
        do {
            switch request {
            case .read: refreshSwiftBuildStatus()
            case .prepareVM(let setup): try prepareVM(setup)
            case .changeVM(let operation, let target): try await changeVM(operation, target: target, requester: requester, source: "service")
            case .configureRunner(let changes), .configureSharedRunner(let changes): try await applyPairedMacChanges(changes)
            case .saveStorage(let directory): try await savePairedMacStorage(directory)
            case .saveXcode(let developerDirectory): try saveDeveloperDirectory(developerDirectory)
            case .saveBuildService(let path): try saveBuildService(path)
            case .saveJobDefaults(let options):
                previous = try await saveJobOptions(options)
                managedMacs.distributeJobOptions()
            case .setPaused(let isPaused): try savePaused(isPaused, requester: requester, source: "service")
            case .setWorkloadPaused(let isPaused, let workload):
                try saveWorkloadPaused(isPaused, workload: workload, requester: requester, source: "service")
            case .saveRunnerLabels(let labels): try saveRunnerLabels(labels)
            case .restart:
                guard vmControls?.activeSlots.isEmpty != false else {
                    throw HostSettingsError("VM jobs are running. Wait for them to finish or confirm a restart that stops jobs.")
                }
                try acceptRestart()
            case .restartStoppingVMs: try acceptRestart()
            }
            var report = HostSettingsReport(self)
            if let requester, let pairing = management.client(requester) {
                report.accessReport = management.accessReport(admin: management.isAdmin(pairing))
            }
            if let field, let previous {
                report.previousAuditValues = previous
                if field != "jobDefaults" {
                    recordSetting(field, previous: previous, current: report.auditValues(field))
                }
            }
            return .settings(report)
        } catch {
            if let field { recordChange("configuration." + field, "refused") }
            return .refused(error.localizedDescription)
        }
    }

    /// Applies a paired Mac's changes. Runners for a changed limit are registered afterwards: by the coordinator, or
    /// by this Mac after a paired Mac's change.
    private func applyPairedMacChanges(_ changes: HostExecutionPool.ConfigurationUpdate) async throws(HostSettingsError) {
        guard canApplyPoolConfiguration else {
            throw HostSettingsError("\(HostPane.macName) cannot apply these settings now. Try again in a moment.")
        }
        writes.insert(.pool)
        defer { writes.remove(.pool) }
        do {
            _ = try await savePoolConfiguration(changes)
        } catch {
            throw HostSettingsError("Could not save the execution pool settings: \(error.localizedDescription)")
        }
        await refreshPoolStatus()
    }

    /// Takes a paired Mac's request to restart. From here on this Mac takes no other change, so that none starts
    /// between the reply and the restart, which `finish(_:answeredWith:registersRunners:)` starts.
    private func acceptRestart() throws {
        guard restartHost != nil else {
            throw HostSettingsError("\(HostPane.macName) cannot restart XcodeHomeRunner by itself. Restart it on that Mac.")
        }
        try requireConfigurationAdmission()
        // The pane that asked may show settings from before a save started here.
        guard canRestart else {
            throw HostSettingsError("\(HostPane.macName) cannot restart now. Try again in a moment.")
        }
        hasAcceptedRestart = true
    }

    /// Restarts the service once the paired Mac that asked has the reply.
    /// Does what follows a settings request that this Mac answered, once the reply is delivered or its connection is
    /// gone. The change is saved by then, so none of this depends on the reply arriving.
    ///
    /// - Parameter registersRunners: Whether this Mac registers its runners for a changed job limit or changed
    ///   labels, as it does after its own change. A coordinator registers them itself.
    func finish(_ request: HostSettingsRequest, answeredWith answer: HostLinkReply, registersRunners: Bool) async {
        guard case .settings = answer else { return }
        let registrationsChanged = switch request {
        case .configureRunner(let changes), .configureSharedRunner(let changes): changes.changesLimits
        case .saveRunnerLabels, .saveXcode, .saveJobDefaults: true
        default: false
        }
        if registersRunners, registrationsChanged { await github.synchronize() }
        switch request {
        case .restart, .restartStoppingVMs: restartHost?()
        default: break
        }
    }

    // With this guard's `throw` inline in `answer(_:)`, the Xcode 27.1 optimizer crashes while compiling it for Release.
    private func savePairedMacStorage(_ directory: String) async throws(HostSettingsError) {
        guard canEditStorage else {
            throw HostSettingsError("\(HostPane.macName) cannot save a storage folder now. Try again in a moment.")
        }
        _ = try await saveStorageDirectory(directory)
    }

    private func savePoolConfiguration(_ changes: HostExecutionPool.ConfigurationUpdate) async throws -> HostExecutionPool.Configuration {
        try requireConfigurationAdmission()
        if let count = changes.vmCount, count > maximumVMCount {
            throw HostSettingsError("Prepare and verify a VM image on this Mac before enabling VM jobs.")
        }
        if let count = changes.vmCount, count > 0, let storage = vmControls?.storage {
            try storage.checkActive()
            _ = try VMFiles.guestSources(in: storage.directory)
        }
        let saved: HostExecutionPool.Configuration
        do {
            saved = try await pool.configureHosted(changes) { _, saved in
                vmControls?.hostedCount = saved.vmCount ?? 0
            }
            configurationCleanupError = nil
        } catch let failure as HostExecutionPool.ConfigurationCleanupFailure {
            saved = failure.savedConfiguration
            configurationCleanupError = failure.localizedDescription
        }
        admissionQueueDidChange()
        defaultPoolError = nil
        return saved
    }
}
