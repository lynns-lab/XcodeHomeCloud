import AppKit
import ComputeKit
import CryptoKit
import DistributionKit
import Foundation
import Network
import Observation
import ParameterStoreKit
import SecretsManagerKit
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// A paired runner or the coordinator shown on a paired Mac.
struct PairedMac: Codable, Equatable, Identifiable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case pairing, hostID
        case clientGrant = "dashboardGrant"
    }
    let pairing: HostPairing
    /// The Mac's identity across pairings.
    let hostID: UUID
    /// Issued by this coordinator. Removing the runner removes its credential in the same write.
    var clientGrant: ClientGrant?

    var id: HostPairing.ID { pairing.id }
    var name: String { pairing.name }
    var listed: ListedMac { ListedMac(id: id, name: name) }
}

extension HostInstallation {
    /// Identifies this installation's client to the coordinators that it pairs with. It stays the same when the paired Mac
    /// pairs again, so that a coordinator replaces the paired Mac's earlier pairing.
    ///
    /// It comes from the Mac and from where the home folder is, and is kept nowhere. A copy of this Mac's Keychain on
    /// another Mac is another Mac, and so is another system or user on this Mac, which has a Keychain of its own.
    /// `nil` when the Mac does not report its identifier in time. A coordinator keeps every pairing of a paired Mac that sends
    /// no ID.
    var clientID: UUID? {
        var machine = [UInt8](repeating: 0, count: MemoryLayout<uuid_t>.size)
        var wait = timespec(tv_sec: 1, tv_nsec: 0)
        guard gethostuuid(&machine, &wait) == 0 else { return nil }
        let volume = try? homeDirectory.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return Self.clientID(machine: machine, volume: volume, hostRoot: hostRoot)
    }

    /// - Parameters:
    ///   - machine: The bytes of the Mac's identifier.
    ///   - volume: The UUID of the home folder's volume, which not every file system has.
    static func clientID(machine: [UInt8], volume: String?, hostRoot: URL) -> UUID {
        // Coordinators get a hash in place of the Mac's identifier.
        let installation = (volume ?? "") + hostRoot.standardizedFileURL.path(percentEncoded: false)
        let digest = SHA256.hash(data: Data("XcodeHomeRunner dashboard".utf8) + machine + Data(installation.utf8))
        return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

/// The settings that this Mac last read from a Mac paired with it, and the changes being edited for that Mac.
@MainActor @Observable
final class PairedMacSettings {
    /// Active work from the last report, in case the coordinator cannot answer before removal.
    var lastRuns = RunReport(runs: [])
    private(set) var resourceHistory = RunnerMetricHistory()
    // Keep the draft's comparison baseline while the public service hides native settings.
    private var nativeReport: HostSettingsReport?
    var report: HostSettingsReport? { readAt == nil ? nil : nativeReport }
    var runnerInventory: [RunnerSettingsRow]? { nativeReport?.runners }
    func updateAccess(_ report: AccessReport) {
        changeCount += 1
        nativeReport?.accessReport = report
    }
    private(set) var publicVM: PublicRunnerStatus?
    var storageEdit: (target: PublicRunnerChange.Target, path: String)?
    var savingPublicStorage = false
    var storageFailure: String?
    @ObservationIgnored private var publicExpiry: Task<Void, Never>?
    private typealias Pending = (
        change: PublicRunnerChange, target: PublicRunnerChange.Target, reply: AsyncStream<PublicRunnerChange.Receipt>.Continuation
    )
    @ObservationIgnored private var pendingChange: Pending?
    @ObservationIgnored private var pendingCheck: Pending?
    var pendingConfigurationCount: Int { (pendingChange == nil ? 0 : 1) + (pendingCheck == nil ? 0 : 1) }

    var awaitingPublicChange: Bool { pendingChange != nil || pendingCheck != nil }

    @discardableResult
    func requestPublicChange(_ operation: PublicRunnerChange.Operation, target: PublicRunnerChange.Target) async throws -> PublicRunnerChange.Receipt {
        guard publicVM?.target == target, publicVM?.state != .offline else {
            throw HostSettingsError("The VM runner changed or went offline. Check its settings before trying again.")
        }
        if case .setVMCount = operation, publicVM?.details?.vmCount == nil {
            throw HostSettingsError("Update the VM runner before changing its VM count.")
        }
        if case .saveStorage = operation, publicVM?.details?.storage == nil {
            throw HostSettingsError("Update the VM runner before changing its storage.")
        }
        let change = PublicRunnerChange(id: AuditOperation.current?.id ?? UUID(), operation: operation)
        let (answers, reply) = AsyncStream<PublicRunnerChange.Receipt>.makeStream()
        if case .checkNativeRunners = operation {
            guard pendingCheck == nil else { throw HostSettingsError("A registration check is already in progress.") }
            pendingCheck = (change, target, reply)
        } else {
            guard pendingChange == nil else { throw HostSettingsError("Another change is being saved on this runner.") }
            pendingChange = (change, target, reply)
        }
        defer {
            reply.finish()
            if pendingChange?.change.id == change.id { pendingChange = nil }
            if pendingCheck?.change.id == change.id { pendingCheck = nil }
        }
        let receipt = try await HostLink.within(PairedMacs.settingsInterval * 6) {
            var iterator = answers.makeAsyncIterator()
            guard let answer = await iterator.next() else { throw CancellationError() }
            return answer
        }
        guard publicVM?.target == target else {
            throw HostLinkError.unreachable("The public service restarted. Check its settings.")
        }
        if let error = receipt.error { throw HostSettingsError(error) }
        return receipt
    }

    func publicRunnerChange(nativeRepositoryIDs: Set<Int>?) -> PublicRunnerChange? {
        // A registration check must not block a pause or a storage edit.
        var next: PublicRunnerChange?
        for pending in [pendingChange, pendingCheck].compactMap({ $0 }) {
            if pending.target != publicVM?.target {
                pending.reply.yield(.init(id: pending.change.id, error: "The public service restarted. Check its settings."))
            } else if var receipt = publicVM?.details?.receipt, receipt.id == pending.change.id {
                receipt.nativeRepositoryIDs = nativeRepositoryIDs
                pending.reply.yield(receipt)
            } else if next == nil {
                next = pending.change
            }
        }
        return next
    }

    /// When `report` was read.
    private(set) var readAt: Date?
    let runnerDraft = RunnerSettingsDraft()
    let hostDraft = HostSettingsDraft()
    private(set) var writes: Set<RunnerSetting> = []
    var jobOptionsSyncError: String?
    var packageListenerError: String?
    var clientGrantError: String?
    /// A failed write must not let a credential come back when the native service returns.
    fileprivate var revokedGrant: UUID?
    private(set) var isSavingJobOptions = false
    private(set) var isChangingPause = false
    /// Why the Mac refused to pause or resume, or why it did not confirm the change.
    private(set) var pauseError: String?
    private(set) var workloadPauseErrors: [RunnerWorkload: String] = [:]
    private(set) var isRestarting = false
    /// Why the Mac refused to restart, or why it did not confirm that it restarts.
    private(set) var restartError: String?
    var removalError: String?
    /// The coordinator's GitHub settings, which a paired Mac reads with the settings above.
    private(set) var github: GitHubReport?
    /// The repository selection being edited.
    var selectedRepositoryIDs: Set<Int> = []
    fileprivate(set) var isChangingGitHub = false
    /// Why the coordinator refused the last GitHub request, or why it did not confirm it.
    fileprivate(set) var githubError: String?
    /// Changes when a change to the Mac starts or ends, so that a read that overlaps a change does not show the
    /// settings from before it.
    private(set) var changeCount = 0

    var isChanging: Bool {
        !writes.isEmpty || isSavingJobOptions || isChangingPause || isRestarting || isChangingGitHub
    }

    func show(publicVM: PublicRunnerStatus?, activity: [RunnerMetricSample] = [], expiresAfter lifetime: Duration? = nil,
              expired: (@MainActor () -> Void)? = nil) {
        publicExpiry?.cancel()
        self.publicVM = publicVM
        if let edit = storageEdit, edit.target != publicVM?.target || edit.path == publicVM?.details?.storage?.directory.path
            || edit.path == publicVM?.details?.storage?.pending?.path {
            storageEdit = nil
            storageFailure = nil
        }
        readAt = nil
        guard let publicVM else { return }
        if let sample = publicVM.details?.hostSample {
            for entry in activity { resourceHistory.append(entry) }
            resourceHistory.append(sample)
        }
        // A native status read already in flight predates this service report.
        changeCount += 1
        jobOptionsSyncError = nil
        // Only the coordinator times out the service. Clients receive its decision with the inventory.
        if let lifetime {
            publicExpiry = Task { [weak self] in
                do { try await Task.sleep(for: lifetime) } catch { return }
                guard !Task.isCancelled else { return }
                guard let self, self.publicVM?.state != .offline else { return }
                self.publicVM?.state = .offline
                expired?()
            }
        }
    }

    /// Shows newly read GitHub settings, with the saved selection in a selection that was not edited.
    fileprivate func show(_ github: GitHubReport) {
        selectedRepositoryIDs = github.updating(selectedRepositoryIDs, from: self.github)
        self.github = github
    }

    /// Shows a newly read report, with its settings in the inputs that were not edited, as the Mac's own window does.
    ///
    /// - Parameter readAt: When the report was read, if another Mac read it.
    func show(_ report: HostSettingsReport, readAt: Date = .now) {
        guard publicVM == nil else { return }
        if let sample = report.resourceSample { resourceHistory.append(sample) }
        if report.hasLoadedPoolStatus, report.poolError == nil { runnerDraft.pool.update(from: report.poolStatus?.configuration) }
        runnerDraft.updateStorage(
            from: nativeReport?.savedStorageDirectory, to: report.savedStorageDirectory,
            wasUnreadable: nativeReport?.storageReadError != nil
        )
        runnerDraft.updateXcode(
            from: nativeReport?.savedDeveloperDirectory, to: report.savedDeveloperDirectory,
            wasUnreadable: nativeReport?.xcodeError != nil, needsPlaceholder: report.needsXcodePlaceholder
        )
        runnerDraft.updateBuildService(
            from: nativeReport?.savedBuildService, to: report.savedBuildService,
            wasUnreadable: nativeReport?.buildServiceError != nil
        )
        runnerDraft.updateLabels(
            from: nativeReport?.runnerLabels ?? [], to: report.runnerLabels,
            wasUnreadable: nativeReport?.runnerLabelsReadError != nil
        )
        nativeReport = report
        self.readAt = readAt
    }

    fileprivate func beginChange() { changeCount += 1 }
    fileprivate func endChange() { changeCount += 1 }

    private func save(
        _ field: RunnerSetting, on macName: String, send: () async throws -> HostSettingsReport
    ) async -> HostSettingsReport? {
        guard report != nil, writes.insert(field).inserted else { return nil }
        beginChange()
        defer {
            writes.remove(field)
            endChange()
        }
        do {
            let saved = try await send()
            runnerDraft.errors[field] = nil
            show(saved)
            return saved
        } catch {
            runnerDraft.errors[field] = Self.changeFailure(error, on: macName)
            return nil
        }
    }

    /// Returns whether the Mac saved a different job limit, so that its runner registrations need updating.
    func applyPoolConfiguration(
        on macName: String, send: (HostExecutionPool.ConfigurationUpdate) async throws -> HostSettingsReport
    ) async -> Bool {
        guard let report, report.canApplyPoolConfiguration, !writes.contains(.pool) else { return false }
        let changes: HostExecutionPool.ConfigurationUpdate
        do {
            changes = try runnerDraft.pool.changes(isNewPool: report.isNewPool)
        } catch {
            runnerDraft.errors[.pool] = error.localizedDescription
            return false
        }
        let saved = await save(.pool, on: macName) { try await send(changes) }
        guard let configuration = saved?.poolStatus?.configuration else { return false }
        runnerDraft.pool.reset(to: configuration)
        return changes.changesLimits
    }

    func saveStorageDirectory(on macName: String, send: (String) async throws -> HostSettingsReport) async {
        guard report?.canEditStorage == true else { return }
        let saved = await save(.storage, on: macName) { try await send(runnerDraft.storageDirectory) }
        if let saved { runnerDraft.storageDirectory = saved.savedStorageDirectory?.path(percentEncoded: false) ?? "" }
    }

    func saveXcodeSelection(on macName: String, send: (String?) async throws -> HostSettingsReport) async {
        let saved = await save(.xcode, on: macName) { try await send(runnerDraft.selectedXcode) }
        if let saved { runnerDraft.selectedXcode = saved.savedDeveloperDirectory?.path(percentEncoded: false) }
    }

    func saveBuildService(on macName: String, send: (String?) async throws -> HostSettingsReport) async {
        let path = runnerDraft.buildService
        let saved = await save(.buildService, on: macName) { try await send(path.isEmpty ? nil : path) }
        if let saved { runnerDraft.buildService = saved.savedBuildService?.path(percentEncoded: false) ?? "" }
    }

    func saveJobOptions(send: () async throws -> HostSettingsReport) async throws {
        isSavingJobOptions = true
        beginChange()
        defer {
            isSavingJobOptions = false
            endChange()
        }
        show(try await send())
    }

    /// Saves the edited labels for the Mac's runners.
    ///
    /// - Parameter send: Sends the labels to the Mac named `macName` and returns the settings it answers with.
    /// - Returns: Whether the Mac saved a different list, so that its runners need updating.
    func saveRunnerLabels(on macName: String, send: ([String]) async throws -> HostSettingsReport) async -> Bool {
        let previous = report?.runnerLabels
        let saved = await save(.runnerLabels, on: macName) { try await send(RunnerLabels.parse(runnerDraft.runnerLabels)) }
        guard let saved else { return false }
        runnerDraft.runnerLabels = RunnerLabels.text(saved.runnerLabels)
        return saved.runnerLabels != previous
    }

    /// Pauses or resumes the Mac.
    ///
    /// - Parameter send: Sends the change and displays the Mac’s updated settings.
    func setPaused(_ isPaused: Bool, workload: RunnerWorkload? = nil, on macName: String, send: (Bool) async throws -> Void) async {
        guard report != nil || publicVM != nil, !isChangingPause else { return }
        isChangingPause = true
        beginChange()
        defer {
            isChangingPause = false
            endChange()
        }
        do {
            if workload != nil {
                guard let report else { throw HostSettingsError("\(macName) has no native queue settings.") }
                guard report.pausedWorkloads != nil else {
                    throw HostSettingsError("Update XcodeHomeRunner on \(macName) to pause individual workloads.")
                }
            }
            try await send(isPaused)
            if let workload { workloadPauseErrors[workload] = nil }
            else { pauseError = nil }
        } catch {
            if let workload { workloadPauseErrors[workload] = Self.changeFailure(error, on: macName) }
            else { pauseError = Self.changeFailure(error, on: macName) }
        }
    }

    /// Restarts the service on that Mac, which applies its saved storage folder.
    ///
    /// - Parameter send: Asks the Mac named `macName` to restart and returns the settings it answers with first.
    func restart(on macName: String, send: () async throws -> HostSettingsReport) async {
        guard report?.canRestart == true, !isRestarting, writes.isDisjoint(with: [.pool, .storage]) else { return }
        isRestarting = true
        beginChange()
        defer {
            isRestarting = false
            endChange()
        }
        do {
            show(try await send())
            restartError = nil
        } catch {
            restartError = Self.changeFailure(error, on: macName)
        }
    }

    /// The Mac's own message when it refused the change. Otherwise the change may or may not have been applied.
    static func changeFailure(_ error: any Error, on macName: String) -> String {
        if case .refused(let message) = error as? HostLinkError { return message }
        return "\(macName) did not confirm the change: \(error.localizedDescription)"
    }
}

/// GitHub registration folders on a managed runner, accessed over the pairing connection.
struct PairedRunnerMac: RunnerMac {
    let id: HostPairing.ID
    let macs: PairedMacs

    func hostName() async throws -> String {
        guard case .hostName(let name) = try await macs.requestRunners(.hostName, from: id) else {
            throw HostLinkError.unexpectedReply
        }
        return name
    }

    func runners() async throws -> RunnerInventory {
        guard case .runners(let inventory) = try await macs.requestRunners(.inventory, from: id) else {
            throw HostLinkError.unexpectedReply
        }
        return inventory
    }

    func prepareArchive(_ download: GitHubRunnerDownload) async throws -> URL {
        guard case .archive(let archive) = try await macs.requestRunners(.prepareArchive(download), from: id) else {
            throw HostLinkError.unexpectedReply
        }
        return archive
    }

    func install(_ request: RunnerProvisioner.InstallationRequest) async throws {
        _ = try await macs.synchronizedSettings(beforeRegistering: id)
        try await change(.installPrivateRunner(request))
    }

    func markUnregistering(_ runner: String, from repositoryID: Int) async throws -> Bool {
        switch try await macs.requestRunners(.markUnregistering(runner: runner, repositoryID: repositoryID), from: id) {
        case .canRemoveRunner(let allowed): allowed
        default: throw HostLinkError.unexpectedReply
        }
    }

    func configureJobRunner(_ runner: String, repositoryID: Int, labels: [String], developerDirectory: String?) async throws {
        try await change(.configureJobRunner(runner: runner, repositoryID: repositoryID, labels: labels, developerDirectory: developerDirectory))
    }
    func retainRegistration(_ runner: String) async throws { try await change(.retainRegistration(runner: runner)) }

    func markRemoved(_ runner: String) async throws { try await change(.markRemoved(runner: runner)) }

    func markLabelsApplied(_ labels: [String]) async throws { try await change(.markLabelsApplied(labels)) }

    private func change(_ request: RunnerRequest) async throws {
        guard case .completed = try await macs.requestRunners(request, from: id) else { throw HostLinkError.unexpectedReply }
    }
}

/// The Macs that this Mac paired with, and whether each one can be reached: the managed runners, or the
/// coordinator paired with a paired Mac.
@MainActor @Observable
final class PairedMacs: MacList {
    enum Status: Codable, Equatable, Sendable {
        /// The Mac does not advertise this pairing's service on the local network.
        case notFound
        case checking
        case online
        /// The Mac no longer has this pairing.
        case rejected
        /// The Mac runs another version of the app, and one of the Macs cannot read the other's messages.
        case incompatible(VersionMismatch)
        case unreachable(String)
    }

    /// A Mac that waits to pair.
    struct PairableMac: Identifiable, Equatable {
        let id: String
        let name: String
        let endpoint: NWEndpoint
        /// The version of the Mac's messages.
        var version = HostLink.version
    }

    /// The code that the person compares with the one the Mac shows while pairing.
    struct CodeConfirmation: Codable, Equatable, Sendable {
        let macName: String
        let code: String
        var isConfirmed = false
    }

    /// How often paired Macs are checked while they are found on the network.
    static let statusInterval = Duration.seconds(60)
    /// How often the browser for paired Macs is checked for a denial of local network access. A browser that ran
    /// this long is replaced after the shortest retry delay.
    static let accessCheckInterval = Duration.seconds(60)
    /// How often a Mac's settings are read while its pane is shown, so that its job counts stay current.
    static let settingsInterval = Duration.seconds(5)
    /// How long a Mac has to apply a change. A lower job limit removes idle Simulators before the Mac replies, and
    /// installing a runner registers it with GitHub.
    static let changeTimeout = Duration.seconds(300)
    /// How long a Mac has to download the official runner archive.
    static let downloadTimeout = Duration.seconds(900)
    /// How often a coordinator is asked for its sign-in code while GitHub has not issued it.
    static let signInCodeInterval = Duration.milliseconds(500)

    private let store: any SecretStore
    private let name: String
    /// What this Mac does with the Macs it pairs with.
    let role: PairingRole
    @ObservationIgnored private(set) lazy var clientJobs = ClientJobs()
    private let browses: Bool
    private let version: Int
    @ObservationIgnored var clientAudit: AuditQueue?
    @ObservationIgnored var sendingAudit: [UUID: Task<Void, Never>] = [:]
    private let clientID: UUID?
    private let openURL: @MainActor (URL) -> Bool
    private(set) var pairingsUnavailable = false
    private(set) var macs: [PairedMac] = [] {
        didSet {
            for mac in oldValue where !macs.contains(where: { $0.id == mac.id }) {
                managingHost?.github.dispatch.unpair(mac.id)
                if let managingHost {
                    for jobs in managingHost.github.native.values { jobs.unpair(mac.id) }
                }
            }
            AuditOperation.$current.withValue(nil) {
                if packageServiceStarted { updatePackageListeners() }
                managingHost?.management.updateGrantedListeners()
            }
        }
    }
    private var packageServiceStarted = false
    private var packageListeners: [UUID: Task<Void, Never>] = [:]
    private(set) var statuses: [HostPairing.ID: Status] = [:]
    /// Kept while a Mac is not found, so that its pane can show when the settings were last read.
    private(set) var settings: [HostPairing.ID: PairedMacSettings] = [:]
    private(set) var pairableMacs: [PairableMac] = []
    /// How many sheets and clients look for Macs that wait to pair.
    private var discoveryUsers = 0
    /// Whether this Mac lists the Macs that wait to pair.
    var isDiscovering: Bool { discoveryUsers > 0 }
    var hasDiscoveryTask: Bool { pairableBrowsing != nil }
    /// The paired Mac reaches the runners through its paired coordinator.
    private var relayed: [HostPairing.ID: RelayedMacs] = [:]
    private(set) var pairingMessage: String? {
        didSet { unconfirmedRemoval = nil }
    }

    /// A Mac that this Mac removed without telling it. The Mac keeps accepting this Mac until the person ends the
    /// pairing there.
    struct UnconfirmedRemoval: Codable, Equatable, Sendable {
        let mac: HostPairing.ID
        /// What `message` starts with about the removal.
        let report: String
    }

    // Commands and relayed replies include the latest outcome even after the window dismisses it.
    private(set) var unconfirmedRemoval: UnconfirmedRemoval?

    enum RemovedMac {
        case host(hostID: UUID)
        case runner(hostID: UUID?)

        var hostID: UUID? {
            switch self {
            case .host(let id): id
            case .runner(let id): id
            }
        }
    }

    private var removalNotices: [(mac: RemovedMac, text: String)] = []
    var removalNotice: String? { removalNotices.last?.text }

    func showRemovalNotice(for mac: RemovedMac, named macName: String) {
        let instruction = switch mac {
        case .host: "In Macs & Access on \(macName), remove \(name) under Paired Macs."
        case .runner: "In Settings on \(macName), turn on Coordinator and choose Stop Management."
        }
        removalNotices.append((mac, "Couldn’t confirm disconnection from \(macName). \(instruction)"))
    }

    func clearRemovalNotices(for hostID: UUID) {
        guard removalNotices.contains(where: { $0.mac.hostID == hostID }) else { return }
        removalNotices.removeAll { $0.mac.hostID == hostID }
    }

    func dismissRemovalNotice() { _ = removalNotices.popLast() }

    private var browsingError: (any Error)?
    /// The error of the browser for paired Macs while macOS denies it local network access.
    private var localNetworkDenial: (any Error)? { browsingError.flatMap { HostLink.isLocalNetworkDenial($0) ? $0 : nil } }
    var paneMessage: String? { browsingError.map(Self.browsingProblem) }
    var message: String? {
        let messages = [pairingMessage ?? unconfirmedRemoval?.report, paneMessage].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }
    private(set) var discoveryMessage: String?
    private(set) var codeConfirmation: CodeConfirmation?
    private var confirmation: (id: UUID, continuation: CheckedContinuation<Void, any Error>)?
    /// Whether this Mac is pairing with a Mac. One pairing shows its code at a time.
    private(set) var isPairing = false
    private var activePairingRemovals = 0
    var pairingWorkForUpdate: Int { (isPairing ? 1 : 0) + activePairingRemovals }
    private var outgoingActions: Set<UUID> = []
    var outgoingActionsForUpdate: Int { outgoingActions.count }
    var configurationWorkForUpdate: Int { outgoingActions.count + settings.values.reduce(0) { $0 + $1.pendingConfigurationCount } }
    static let alreadyPairing = HostLinkError.refused("\(HostPane.macName) is already pairing with a Mac.")
    @ObservationIgnored weak var managingHost: HostSettingsModel?
    // A failed write still leaves a usable status report. Dispatch must also see the write error.
    @ObservationIgnored private var deliveries: [UUID: Task<Void, Never>] = [:]
    private typealias SettingsUpdate = (report: HostSettingsReport, syncError: (any Error)?, attempted: HostJobOptions?)
    private var updates: [UUID: (endpoint: NWEndpoint, changeCount: Int?, requiresSwiftBuild: Bool, task: Task<SettingsUpdate, any Error>)] = [:]
    private var endpoints: [HostPairing.ID: NWEndpoint] = [:]
    func endpoint(for mac: PairedMac) -> NWEndpoint? { endpoints[mac.id] }

    func isFinding(_ mac: PairedMac) -> Bool {
        localNetworkDenial == nil && nativeStatus(of: mac.id) == .checking
    }
    /// Every management service found, by pairing ID. A Mac advertises its new pairing before this coordinator saves it.
    private var advertised: [HostPairing.ID: NWEndpoint] = [:]
    private var advertisedMismatches: [HostPairing.ID: VersionMismatch] = [:]
    @ObservationIgnored private var statusChecks: [HostPairing.ID: Task<Void, Never>] = [:]
    private(set) var isShuttingDown = false
    private var browsing: Task<Void, Never>?
    private var searching = true
    @ObservationIgnored private var discoveryDeadline: Task<Void, Never>?
    @ObservationIgnored private(set) var clientUpdates: RefreshTask?
    @ObservationIgnored private var slotReads: [UUID: Task<RunnerMacStatus, Never>] = [:]
    @ObservationIgnored private var historyRead: (coordinator: UUID, task: Task<HostLinkReply, any Error>)?
    @ObservationIgnored private var currentBrowser: NetworkBrowser<Bonjour>?
    private var pairableBrowsing: Task<Void, Never>?

    /// - Parameters:
    ///   - browses: Whether to find Macs with Bonjour. Tests pass endpoints instead.
    ///   - version: The version of this Mac's messages.
    ///   - clientID: Identifies this Mac to the coordinator that it pairs with, across pairings. Without one, the
    ///     coordinator keeps the paired Mac's earlier pairings.
    ///   - openURL: Opens GitHub's pages in this Mac's browser for a coordinator that a paired Mac shows.
    init(
        store: any SecretStore, name: String, role: PairingRole, browses: Bool = true, version: Int = HostLink.version,
        clientID: UUID? = nil, openURL: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) {
        self.store = store
        self.name = name
        self.role = role
        self.browses = browses
        self.version = version
        self.clientID = clientID
        self.openURL = openURL
        do {
            macs = try readPairings()
            for mac in macs { settings[mac.id] = PairedMacSettings() }
        } catch {
            pairingsUnavailable = true
            pairingMessage = "Could not read the paired Macs: \(error.localizedDescription)"
        }
    }

    /// The paired Mac of an installation, which keeps its coordinator in the Keychain.
    convenience init(clientOf installation: HostInstallation, browses: Bool = true) {
        self.init(
            store: KeychainSecretStore.clientHost(hostRoot: installation.hostRoot), name: HostPane.macName, role: .client,
            browses: browses, clientID: installation.clientID
        )
        clientAudit = installation.clientAuditQueue
    }

    var clientHost: PairedMac? { role == .client ? macs.first : nil }

    // The service supplies this credential from managing-host. It is never a paired Mac-hosts entry.
    private(set) var grantedHost: PairedMac?

    var submitters: Set<UUID> {
        Set([clientHost?.id, grantedHost?.id, clientJobs.localService?.hostID].compactMap { $0 })
    }

    func continuingAccess(afterRemoving id: UUID) -> String? {
        guard let grant = grantedHost, mac(id)?.hostID == grant.hostID else { return nil }
        return "This Mac will still show the group through management. Results from this pairing will no longer appear here."
    }

    func clientDestination(_ id: UUID) -> PairedMac? {
        if let host = grantedHost, host.id == id { return host }
        return clientHost?.id == id ? clientHost : nil
    }

    func useGrant(_ host: PairedMac?) {
        guard host != grantedHost else { return }
        if let old = grantedHost {
            setEndpoint(nil, for: old.id)
            forgetSettings(of: old.id)
            clientJobs.notifications?.removeAll(for: old.id)
        }
        grantedHost = host
        if let host { settings[host.id] = PairedMacSettings() }
        updateDiscovery()
    }

    private(set) var disconnectingHost: HostPairing.ID?

    private func readPairings() throws -> [PairedMac] {
        guard let data = try store.read() else { return [] }
        let saved = try JSONDecoder().decode([PairedMac].self, from: data)
        guard role != .client || saved.count <= 1 else {
            throw HostSettingsError("A client can pair with only one coordinator.")
        }
        return saved
    }

    func mac(_ id: HostPairing.ID) -> PairedMac? {
        if let host = grantedHost, host.id == id { return host }
        return macs.first { $0.id == id }
    }
    func nativeStatus(of id: HostPairing.ID) -> Status {
        if mac(id)?.pairing.needsPairing == true { return .rejected }
        if let browsingError {
            if let grantedHost, mac(id)?.hostID == grantedHost.hostID { return .unreachable(Self.browsingProblem(browsingError)) }
            return .checking
        }
        let status = statuses[id] ?? (searching && settings[id] != nil ? .checking : .notFound)
        if status == .online, settings[id]?.publicVM != nil { return .notFound }
        return status
    }
    func settings(of id: HostPairing.ID) -> PairedMacSettings? { settings[id] }
    var pairedWith: MacReference { .thisMac }
    private func activeGrant(for mac: PairedMac) -> ClientGrant? {
        guard role == .coordinator, let grant = mac.clientGrant, grant.managementID == mac.id,
              grant.coordinatorID == managingHost?.management.hostID, !mac.pairing.needsPairing,
              grant.key.count == 32, grant.key != mac.pairing.key,
              settings[mac.id]?.publicVM == nil, settings[mac.id]?.revokedGrant != grant.id else { return nil }
        return grant
    }

    func runnerID(for client: UUID) -> UUID? {
        macs.first { activeGrant(for: $0)?.id == client }?.id
    }

    func identifySubmitters(in report: inout RunReport) {
        for index in report.runs.indices where report.runs[index].finishedAt == nil {
            let client = report.runs[index].id.client
            report.runs[index].submittingRunnerID = runnerID(for: client)
        }
    }

    var runnerClients: [HostPairing] {
        macs.compactMap { activeGrant(for: $0)?.pairing(named: $0.name) }
    }

    /// Dispatch and archive runners only need their management pairing.
    var nativeMacs: [PairedMac] {
        macs.compactMap { settings[$0.id]?.publicVM == nil ? PairedMac(pairing: $0.pairing, hostID: $0.hostID) : nil }
    }
    var listedMacs: [ListedMac] { macs.map(\.listed) + [grantedHost?.listed].compactMap { $0 } }
    var waitingMacs: [WaitingMac] {
        pairableMacs.map { mac in
            WaitingMac(
                id: mac.id, name: mac.name,
                // The Mac answers only its own version, so the Macs could not exchange settings after they paired.
                mismatch: VersionMismatch(theirs: mac.version, own: version)
            )
        }
    }

    /// The coordinator’s runners as shown on the paired Mac.
    func macsManaged(by host: HostPairing.ID) -> RelayedMacs {
        if let macs = relayed[host] { return macs }
        let macs = RelayedMacs(hosts: self, host: host)
        relayed[host] = macs
        return macs
    }

    /// The menu bar keeps showing the coordinator’s status after the paired Mac closes.
    func startClientUpdates() {
        let updates = RefreshTask()
        clientUpdates = updates
        updates.poll { [weak self] in
            if let id = self?.clientHost?.id { await self?.refresh(id) }
        }
    }

    /// Finds the paired Macs on the local network. Browsing waits for the first pairing, so a Mac that paired with
    /// no Macs does not ask for local network access.
    func start() {
        guard !isShuttingDown else { return }
        if role == .coordinator, browses, managingHost != nil {
            packageServiceStarted = true
            updatePackageListeners()
        }
        guard browses, browsing == nil, grantedHost != nil || !macs.isEmpty else { return }
        browsing = Task {
            await withTaskGroup { group in
                group.addTask {
                    while true {
                        do { try await Task.sleep(for: Self.statusInterval) } catch { return }
                        await self.checkFoundMacs()
                    }
                }
                await maintainBrowsing { try await self.browsePairedMacs() }
                group.cancelAll()
            }
        }
    }

    /// Keeps a browser for the paired Macs running, and starts another when one ends.
    ///
    /// A browser that macOS denies local network access waits with `kDNSServiceErr_PolicyDenied`. At login after an
    /// update to macOS 27.3, macOS denied the browser of an app that the Local Network setting allowed, and that
    /// browser kept waiting while browsers that started later were allowed. A browser that is still denied at a
    /// check is therefore replaced. Remove the checks once such a browser browses again by itself.
    ///
    /// - Parameters:
    ///   - interval: How often the running browser is checked.
    ///   - browse: Runs one browser until it fails, and reports its states to `browsingStateChanged(_:)`.
    func maintainBrowsing(
        checkingAccessEvery interval: Duration = accessCheckInterval, _ browse: @escaping @MainActor () async throws -> Void
    ) async {
        await HostLink.maintainService(onFailure: { error in
            currentBrowser = nil
            discoveryDeadline?.cancel()
            searching = true
            browsingError = error
            managementServicesChanged([])
        }) {
            try await withThrowingTaskGroup { group in
                group.addTask { try await self.startBrowser(browse) }
                group.addTask {
                    while true {
                        try await Task.sleep(for: interval)
                        if let denial = await self.localNetworkDenial { throw denial }
                    }
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        }
    }

    /// Browsing that was stopped before the task for its browser ran starts no browser. The browser would replace
    /// the one of the browsing that started since.
    private func startBrowser(_ browse: @MainActor () async throws -> Void) async throws {
        try Task.checkCancellation()
        try await browse()
    }

    private func browsePairedMacs() async throws {
        let browser = NetworkBrowser(for: .bonjour(HostLink.managementService, includeTxtRecord: true))
        currentBrowser = browser
        browser.onStateUpdate { browser, state in
            guard self.currentBrowser === browser else { return }
            self.browsingStateChanged(state)
        }
        try await browser.run { [weak browser] found in
            guard let browser, self.currentBrowser === browser else { return }
            self.managementServicesChanged(found)
        }
    }

    func browsingStateChanged(_ state: NetworkBrowser<Bonjour>.State, discoveryTimeout: Duration = HostLink.requestTimeout) {
        switch state {
        case .waiting(let error):
            discoveryDeadline?.cancel()
            searching = true
            browsingError = error
        case .ready:
            browsingError = nil
            // Bonjour can report other services first, or no changes at all. Give unseen pairings
            // the same discovery time as a direct lookup, starting only when browsing is ready.
            discoveryDeadline?.cancel()
            discoveryDeadline = Task { [weak self] in
                do { try await Task.sleep(for: discoveryTimeout) } catch { return }
                self?.searching = false
            }
        default: return
        }
        // On resuming, the browser reports changes. Probe previously advertised endpoints even if none moved.
        advertisedServicesChanged()
    }

    private func updatePackageListeners() {
        for id in packageListeners.keys where mac(id) == nil {
            packageListeners.removeValue(forKey: id)?.cancel()
        }
        for mac in macs where packageListeners[mac.id] == nil && !mac.pairing.needsPairing {
            let pairing = mac.pairing
            let state = settings[mac.id]
            packageListeners[mac.id] = Task {
                let showFailure: @MainActor (any Error) -> Void = { error in
                    state?.packageListenerError = "Could not serve packages: " + error.localizedDescription
                }
                await HostLink.maintainService(onFailure: showFailure) {
                    try await HostLink.listen(
                        key: pairing.coordinatorKey, identity: pairing.id.uuidString,
                        advertising: .bonjour(name: PackageFetch.serviceName(pairing.id), type: HostLink.managementService),
                        ready: { _ in state?.packageListenerError = nil }, waiting: showFailure, connected: { _ in }
                    ) { request, reply, next in
                        try await self.answerPackageRequest(request, from: pairing, reply: reply, next: next)
                    }
                }
            }
        }
    }

    /// A dedicated VM worker keeps the management pairing but loses native client access.
    func allowsCompilerCache(_ request: CompilerRequest, from pairing: HostPairing) -> Bool {
        guard let mac = mac(pairing.id), mac.pairing == pairing else { return false }
        switch request {
        case .openClient: return activeGrant(for: mac) != nil
        case .open(let repository, let isPublic, let job):
            if isPublic == true || activeGrant(for: mac) != nil { return true }
            guard isPublic == false, let github = managingHost?.github,
                  let scope = github.compilerScope(repository: repository, isPublic: false) else { return false }
            return github.dispatch.servesPrivateCache(scope, on: mac.id, job: job)
        case .read(let scope, _, _):
            return scope.isPublic || activeGrant(for: mac) != nil ||
                managingHost?.github.dispatch.servesPrivateCache(scope, on: mac.id) == true
        case .offer(let scope, _):
            return scope.isPublic || activeGrant(for: mac) != nil || request.isVMOffer(from: mac.id)
        case .upload: return false // Only accepted inside the original offer.
        }
    }

    func answerPackageRequest(
        _ request: HostLinkRequest, from pairing: HostPairing, reply send: @escaping @Sendable (HostLinkReply) async throws -> Void,
        next: @escaping @Sendable () async throws -> HostLinkRequest
    ) async throws {
        let reply: @Sendable (HostLinkReply) async throws -> Void = { message in
            try await HostLink.within(.seconds(PackageFetch.idleTimeout)) { try await send(message) }
        }
        guard let owner = managingHost, owner.management.coordinator == nil, mac(pairing.id)?.pairing == pairing else {
            return try await reply(.refused("This Mac is no longer paired with that coordinator."))
        }
        if case .deliverAudit(let batch) = request {
            try await owner.receiveAudit(batch, from: pairing)
            try await reply(.completed)
            return
        }
        func vmPlan(pinned: Int?, supportsPrivateVM: Bool?) -> PublicRunnerPlan {
            var plan = owner.github.publicPlan(for: pairing.id)
            plan.repositories.removeAll { repository in
                (pinned != nil && repository.id != pinned) || (repository.allowsNativeRunner && supportsPrivateVM != true)
            }
            let ids = Set(plan.repositories.map(\.id))
            plan.listening.formIntersection(ids)
            plan.errors = plan.errors.filter { ids.contains($0.key) }
            return plan
        }
        func recordVM(_ id: Int?, _ state: RunnerServiceState, details: PublicRunnerStatus.Details? = nil, activity: [RunnerMetricSample] = []) {
            if settings[pairing.id]?.publicVM?.state != state {
                owner.recordChange("runner.publicAvailability", mac: pairing.id, details: ["state": state.rawValue], repository: id)
            }
            let title = id.map { id in owner.github.selectableRepositories.first { $0.id == id }?.fullName }
                ?? PublicRunnerStatus.poolTitle(details?.repositories ?? [])
            settings[pairing.id]?.show(
                publicVM: PublicRunnerStatus(repositoryID: id ?? PublicRunnerStatus.poolTarget, repository: title, state: state, details: details),
                activity: activity, expiresAfter: Self.settingsInterval * 6
            ) { [weak owner] in
                owner?.recordChange("runner.publicAvailability", mac: pairing.id, details: ["state": "offline"], repository: id)
            }
            // A dedicated service reports on the reverse connection. A native service that runs
            // VMs includes them in its own settings instead.
            if let mac = mac(pairing.id), mac.clientGrant != nil {
                do {
                    try replaceGrant(on: mac, with: nil)
                    settings[pairing.id]?.clientGrantError = nil
                } catch {
                    settings[pairing.id]?.clientGrantError = "Could not remove client access: \(error.localizedDescription)"
                }
            }
        }
        switch request {
        case .nativeReport(let report):
            let plan: NativePlan
            do { plan = try await owner.github.nativePlan(report, from: pairing.id) }
            catch { return try await reply(.refused(error.localizedDescription)) }
            return try await reply(.nativePlan(plan))
        case .nativeReady(let offer):
            let slot = GitHubJobDispatch.Slot(mac: pairing.id, number: offer.number)
            try await owner.github.native[offer.workload]!.transfer(slot, pinned: nil, native: offer, reply: reply, next: next) {
                self.mac(pairing.id)?.pairing == pairing && owner.management.coordinator == nil
            }
            return
        case .nativeFinished(let kind, let number, let id, let error, let usage):
            do { try await owner.github.finishNative(.init(mac: pairing.id, number: number), workload: kind, id: id, error: error, usage: usage) }
            catch { return try await reply(.refused(error.localizedDescription)) }
            return try await reply(.completed)
        case .publicRepositories(let pinned, let supportsPrivateVM):
            return try await reply(.publicRunnerPlan(vmPlan(pinned: pinned, supportsPrivateVM: supportsPrivateVM), change: nil))
        case .publicVMReady(let number, let pinned, let supportsSwiftBuild, let supportsPrivateVM):
            guard PublicRunnerStatus.supportedVMCounts.contains(number) else { throw HostLinkError.rejected }
            let slot = GitHubJobDispatch.Slot(mac: pairing.id, number: number)
            try await owner.github.dispatch.transfer(slot, pinned: pinned, supportsSwiftBuild: supportsSwiftBuild,
                                                      supportsPrivateVM: supportsPrivateVM == true, reply: reply, next: next) {
                self.mac(pairing.id)?.pairing == pairing && owner.management.coordinator == nil
            }
            return
        case .publicVMFinished(let number, let id, let error, let usage):
            do {
                try owner.github.dispatch.restoreIfNeeded(in: owner.installation.hostRoot)
                try await owner.github.dispatch.finish(.init(mac: pairing.id, number: number), id: id, error: error, usage: usage)
            } catch { return try await reply(.refused(error.localizedDescription)) }
            return try await reply(.completed)
        case .publicRunnerReport(let id, let state, let details, let activity):
            // Only the requesting coordinator receives the result, never a paired Mac or a guest.
            var report = details
            report.receipt?.nativeRepositoryIDs = nil
            recordVM(id, state, details: report, activity: activity)
            let change = settings[pairing.id]?.publicRunnerChange(nativeRepositoryIDs: details.receipt?.nativeRepositoryIDs)
            return try await reply(.publicRunnerPlan(vmPlan(pinned: id, supportsPrivateVM: details.supportsPrivateVM), change: change))
        default: break
        }
        if case .developmentSigning(let job) = request {
            let value: HostLinkReply
            do {
                let signing = try await owner.developmentSigning(for: job, on: pairing.id)
                guard mac(pairing.id)?.pairing == pairing else { throw HostLinkError.rejected }
                value = .developmentSigning(signing)
            } catch { value = .refused(error.localizedDescription) }
            return try await reply(value)
        }
        if case .signingJob(let repository, let runner, let publicVM, let first) = request {
            let signing = ReleaseSigning(repository: repository, runner: runner, publicVM: publicVM)
            try await signing.respond(to: first, on: owner, mac: pairing.id, paired: true, send: { try await reply(.signingFrame($0)) }) {
                try await HostLink.within(.seconds(120)) {
                    guard case .signingFrame(let frame) = try await next() else { throw HostLinkError.unexpectedReply }
                    return frame
                }
            }
            return
        }
        if case .compilerCache(let operation) = request {
            do {
                guard allowsCompilerCache(operation, from: pairing) else { throw HostLinkError.rejected }
                if case .offer(let scope, _) = operation, !scope.isPublic, !operation.isVMOffer(from: pairing.id),
                   settings[pairing.id]?.runnerInventory == nil {
                    throw HostAvailability.busy
                }
                try await owner.sharedCompilerCache.respond(to: operation, paired: {
                    self.allowsCompilerCache(operation, from: pairing)
                }, ownsRunner: { job, scope in
                    job.belongs(to: pairing.id, scope: scope, runners: self.settings(of: pairing.id)?.runnerInventory ?? [])
                }, reply: reply, next: next)
            } catch HostAvailability.busy {
                // Close before the missing-key acknowledgment, so an uploading runner can
                // retain this batch through a short coordinator handoff.
                throw CancellationError()
            } catch {
                try await reply(.refused("Compiler cache unavailable."))
            }
            return
        }
        guard case .fetchPackage(let fetch) = request else {
            return try await reply(.refused("Expected a package fetch."))
        }
        do { try await owner.github.servePackage(fetch, reply: reply, next: next) }
        catch {
            if error is CancellationError { throw error }
            try await reply(.refused(error.localizedDescription))
            throw error
        }
    }

    func shutDown() async {
        isShuttingDown = true
        clientUpdates?.stop()
        historyRead?.task.cancel()
        packageServiceStarted = false
        var tasks = [browsing, pairableBrowsing].compactMap { $0 } + statusChecks.values + packageListeners.values + sendingAudit.values
        tasks.append(contentsOf: deliveries.values)
        sendingAudit.removeAll()
        packageListeners.removeAll()
        let slots = slotReads.values
        slotReads.removeAll()
        let updates = self.updates.values.map(\.task)
        statusChecks.removeAll()
        stopBrowsing()
        pairableBrowsing = nil
        for task in tasks { task.cancel() }
        for read in slots { read.cancel() }
        for update in updates { update.cancel() }
        if role == .client { await clientJobs.shutDown() }
        for task in tasks { await task.value }
        for read in slots { _ = await read.value }
        for update in updates { _ = await update.result }
    }

    /// Lists Macs that wait to pair with a Mac of this role until `stopDiscoveringPairableMacs()`. This Mac keeps
    /// looking until everyone who started has stopped.
    func discoverPairableMacs() {
        discoveryUsers += 1
        guard discoveryUsers == 1 else { return }
        discoveryMessage = nil
        guard browses else { return }
        pairableBrowsing = Task {
            // The browser calls these handlers on the main actor, where they are created.
            let browser = NetworkBrowser(for: .bonjour(HostLink.pairingService, includeTxtRecord: true))
                .onStateUpdate { _, state in
                    guard case .waiting(let error) = state else { return }
                    self.showDiscoveryWaiting(error)
                }
            do {
                try await browser.run { found in
                    // A Mac waits for one role, and refuses a request for the other.
                    self.pairableMacsChanged(found.filter { $0.txtRecord[HostLink.roleKeyName] == self.role.discoveryID }.map {
                        // A Mac that advertises no version runs one from before messages carried a version.
                        PairableMac(
                            id: $0.id, name: $0.name, endpoint: $0.nwEndpoint,
                            version: $0.txtRecord[HostLink.versionKeyName].flatMap { Int($0) } ?? 0
                        )
                    })
                }
            } catch is CancellationError {
            } catch {
                showDiscoveryWaiting(error)
            }
            if !Task.isCancelled { pairableBrowsing = nil }
        }
    }

    func stopDiscoveringPairableMacs() {
        guard discoveryUsers > 0 else { return }
        discoveryUsers -= 1
        guard discoveryUsers == 0 else { return }
        pairableBrowsing?.cancel()
        pairableBrowsing = nil
        pairableMacs = []
        discoveryMessage = nil
    }

    /// Pairs with a Mac that `pairableMacs` lists.
    func pair(with id: WaitingMac.ID, access: MacAccess = .developer) async throws -> ListedMac {
        guard let mac = pairableMacs.first(where: { $0.id == id }) else {
            throw HostLinkError.unreachable("The Mac is no longer waiting to pair.")
        }
        if let mismatch = VersionMismatch(theirs: mac.version, own: version) { throw HostLinkError.incompatible(mismatch) }
        return try await pair(at: mac.endpoint, access: access).listed
    }

    /// Pairs a paired Mac with its first coordinator or adds a runner to the group.
    ///
    /// The pairing finishes after the person confirms `codeConfirmation` with `confirmCode()` and allows the
    /// pairing on the Mac.
    @discardableResult
    func pair(at endpoint: NWEndpoint, access: MacAccess = .developer) async throws -> PairedMac {
        try (managingHost ?? clientJobs.localService?.settings)?.requireConfigurationAdmission()
        guard !isPairing else { throw Self.alreadyPairing }
        try checkClientHasNoHost()
        let request = UUID()
        managingHost?.recordChange("pairing.runnerRequested", "requested", operation: request)
        var accepted = false
        isPairing = true
        defer {
            if !accepted { managingHost?.recordChange("pairing.runnerEnded", Task.isCancelled ? "cancelled" : "failed", operation: request) }
            isPairing = false
            codeConfirmation = nil
        }
        let (pairing, hostID) = try await HostLink.requestPairing(
            at: endpoint, pairingID: UUID(), requesterName: name, role: role, version: version, clientID: clientID, access: access
        ) { macName, code in
            try await self.waitForConfirmation(of: code, from: macName)
            // The coordinator replaces this Mac's earlier pairing once it has the confirmation. Another process may
            // have paired the paired Mac while this one showed the code, and that pairing has to stay.
            try await self.checkClientHasNoHost()
        }
        let macName = pairing.name
        let mac = PairedMac(pairing: pairing, hostID: hostID)
        // A command can pair another Mac while the person is comparing codes.
        let next: [PairedMac]
        do {
            if role == .client {
                next = [mac]
                try store.insert(JSONEncoder().encode(next))
                if browses { HostControl.clientHostChanged() }
            } else {
                let saved = try readPairings()
                next = saved.filter { $0.hostID != hostID } + [mac]
                try save(next)
            }
        } catch {
            var detail = "\(macName) paired, but this Mac could not save the pairing: \(error.localizedDescription)"
            if role == .client {
                do {
                    try await unpair(mac, at: RemoteOperationClient.find(mac))
                    detail += " The coordinator removed the new client registration."
                } catch {
                    detail += " The coordinator could not remove the registration: \(error.localizedDescription) \(Self.endingInstruction(on: macName, role: role))."
                }
                reload()
            } else {
                detail += " \(Self.endingInstruction(on: macName, role: role)), then pair again."
            }
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: detail])
        }
        pairingMessage = nil
        updatePairings(next)
        accepted = true
        managingHost?.recordChange("pairing.runnerAdded", mac: mac.id, operation: request)
        return mac
    }

    /// A client pairs with one coordinator, which it reads from the store that its other processes save to.
    private func checkClientHasNoHost() throws {
        guard role == .client, let existing = try readPairings().first else { return }
        throw HostSettingsError("Disconnect \(existing.name) before pairing this Mac with another coordinator.")
    }

    /// Pairs with a Mac that `pairableMacs` lists, for a command: the code that the Mac shows is compared with this
    /// Mac's in place of a person comparing the two.
    ///
    /// - Parameters:
    ///   - showCode: Called with this Mac's code once the Macs exchanged keys.
    ///   - otherCode: Returns the code that the Mac shows. The pairing ends without a pairing if it differs. It is
    ///     not waited for once the Mac refused or left.
    func pair(
        with id: WaitingMac.ID, access: MacAccess = .developer, showCode: (CodeConfirmation) throws -> Void,
        otherCode: @escaping @MainActor () async throws -> String
    ) async throws -> ListedMac {
        // Set when a task ended. The pairing ends before a code is shown, or while the other code is awaited, if the
        // Mac refuses or leaves.
        final class Outcome<Value> { var result: Result<Value, any Error>? }
        let paired = Outcome<ListedMac>()
        let pairing = Task {
            do { paired.result = .success(try await pair(with: id, access: access)) } catch { paired.result = .failure(error) }
        }
        let other = Outcome<String>()
        var reading: Task<Void, Never>?
        do {
            while codeConfirmation == nil {
                if let result = paired.result { return try result.get() }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let shown = codeConfirmation else { throw HostLinkError.unexpectedReply }
            try showCode(shown)
            reading = Task {
                do { other.result = .success(try await otherCode()) } catch { other.result = .failure(error) }
            }
            while other.result == nil {
                if let result = paired.result {
                    _ = try result.get()
                    throw HostLinkError.unexpectedReply
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let code = try other.result?.get(), code == shown.code else {
                let code = (try? other.result?.get()) ?? ""
                throw HostLinkError.refused(
                    "\(shown.macName) shows the code \(code), and this Mac shows \(shown.code) for it. The Macs did not pair."
                )
            }
            confirmCode()
            await pairing.value
            guard let result = paired.result else { throw HostLinkError.unexpectedReply }
            return try result.get()
        } catch {
            reading?.cancel()
            pairing.cancel()
            await pairing.value
            throw error
        }
    }

    /// Reads the paired Macs again after another process changed them in the store, as a command does for a
    /// client that is open, so that this list is not saved over that change.
    func reload() {
        let saved: [PairedMac]
        do {
            saved = try readPairings()
        } catch {
            pairingsUnavailable = true
            pairingMessage = "Could not read the paired Macs: \(error.localizedDescription)"
            return
        }
        updatePairings(saved)
    }

    private func updatePairings(_ saved: [PairedMac]) {
        pairingsUnavailable = false
        guard saved != macs else { return }
        for mac in macs where !saved.contains(where: { $0.id == mac.id }) {
            managingHost?.finishReports(for: mac)
            setEndpoint(nil, for: mac.id)
            forgetSettings(of: mac.id)
            if role == .client { clientJobs.notifications?.removeAll(for: mac.id) }
        }
        for mac in saved where settings[mac.id] == nil {
            settings[mac.id] = PairedMacSettings()
            clearRemovalNotices(for: mac.hostID)
        }
        macs = saved
        AuditOperation.$current.withValue(nil) { updateDiscovery() }
    }

    private func updateDiscovery() {
        if role == .client { clientJobs.keepJobs(for: submitters) }
        if grantedHost == nil && macs.isEmpty {
            stopBrowsing()
        } else if browsing == nil {
            start()
        } else {
            advertisedServicesChanged()
        }
    }

    private func stopBrowsing() {
        browsing?.cancel()
        browsing = nil
        currentBrowser = nil
        discoveryDeadline?.cancel()
        searching = true
        browsingError = nil
        managementServicesChanged([])
    }

    /// Confirms that the Mac being paired shows the same code as `codeConfirmation`.
    func confirmCode() {
        guard var codeConfirmation, !codeConfirmation.isConfirmed, let confirmation else { return }
        codeConfirmation.isConfirmed = true
        self.codeConfirmation = codeConfirmation
        self.confirmation = nil
        confirmation.continuation.resume()
    }

    private func waitForConfirmation(of code: String, from macName: String) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                confirmation = (id, continuation)
                codeConfirmation = CodeConfirmation(macName: macName, code: code)
            }
        } onCancel: {
            Task { @MainActor in
                guard let confirmation = self.confirmation, confirmation.id == id else { return }
                self.confirmation = nil
                confirmation.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func unpair(_ mac: PairedMac) async throws {
        try await unpair(mac, at: removalEndpoint(for: mac))
    }

    private func unpair(_ mac: PairedMac, at endpoint: NWEndpoint) async throws {
        let reply = try await send(.unpair, to: mac, at: endpoint)
        if case .refused(let message) = reply { throw HostLinkError.refused(message) }
        guard case .unpaired = reply else { throw HostLinkError.unexpectedReply }
    }

    /// The failure of a request to a Mac whose service is not known, with the reason when this Mac cannot browse.
    private func notFound(_ mac: PairedMac) -> HostLinkError {
        .unreachable(browsingError.map(Self.browsingProblem) ?? "\(mac.name) was not found on the local network.")
    }

    private func removalEndpoint(for mac: PairedMac) async throws -> NWEndpoint {
        if let endpoint = endpoints[mac.id] { return endpoint }
        if browses, mac.id == grantedHost?.id { return try await RemoteOperationClient.find(mac) }
        throw notFound(mac)
    }

    /// Refreshes the report used by both removal dialogs. If no count is available, show why.
    func checkRuns(on id: HostPairing.ID, beforeRemoving mac: ListedMac) async -> String? {
        do {
            guard let host = self.mac(id) else { throw CancellationError() }
            // A background read may have started before the work this dialog must count.
            let endpoint = try await removalEndpoint(for: host)
            let reply = try await clientReply(.runs, from: host, at: endpoint)
            guard case .runs = reply else { throw HostLinkError.unexpectedReply }
            return nil
        } catch {
            return "Couldn’t check for runs in progress on \(mac.name)."
        }
    }

    func removalImpact(of mac: ListedMac) async -> String? {
        switch role {
        case .coordinator:
            guard let managingHost else { return nil }
            return managingHost.activeRuns.work(on: mac).message(on: mac.name, uncertain: true)
        case .client:
            let warning = await checkRuns(on: mac.id, beforeRemoving: mac)
            let jobs = clientJobs.jobs.filter { $0.host.id == mac.id }
            let count = jobs.count(where: \.canStop)
            var sentences: [String] = []
            if count > 0 {
                sentences.append("\(count) \(count == 1 ? "run" : "runs") you started on \(mac.name) will stop.")
            }
            // Disconnecting can interrupt the download. Once unpacking starts, the results are already here.
            let transfers = jobs.count { $0.stage == .receiving && $0.task?.isCancelled == false }
            if let message = InterruptedWork(transfers: transfers).message(uncertain: true) { sentences.append(message) }
            // A command has its own process. Its connection ends only if the coordinator gets the request.
            var other = InterruptedWork()
            if let report = settings[mac.id]?.lastRuns, status(of: mac.id) != .rejected {
                let local = Set(jobs.map(\.id))
                for run in report.runs where run.id.client == mac.id && !local.contains(run.id) {
                    other.include(run)
                }
                // The report names the archive's creator. Any client can request a later upload.
                other.uploads = report.distributions?.count {
                    $0.needsUploadAuthorization && ($0.stage == .preparing || $0.operatorID == mac.id)
                } ?? 0
            }
            if let message = other.message(on: mac.name, uncertain: true) ?? warning { sentences.append(message) }
            return sentences.isEmpty ? nil : sentences.joined(separator: " ")
        }
    }

    /// Ends the pairing on both Macs. A Mac that cannot be told keeps accepting this Mac until the person ends the
    /// pairing there.
    func remove(_ id: HostPairing.ID) async {
        guard let mac = macs.first(where: { $0.id == id }) else { return }
        do { try (managingHost ?? clientJobs.localService?.settings)?.requireConfigurationAdmission() }
        catch { settings[id]?.removalError = error.localizedDescription; return }
        activePairingRemovals += 1
        defer { activePairingRemovals -= 1 }
        if role == .client { disconnectingHost = id }
        defer { disconnectingHost = nil }
        var notice: String?
        if mac.pairing.needsPairing {
            notice = Self.missingKeyNotice(on: mac.name, role: role)
        } else if status(of: id) != .rejected {
            do {
                try await unpair(mac)
            } catch {
                notice = "\(mac.name) could not be told: \(error.localizedDescription) \(Self.remainingAccess(for: role))"
            }
        }
        // Telling the Mac took a moment, in which another process may have changed the list.
        do {
            let saved = try readPairings()
            let next = saved.filter { $0.id != id }
            if saved != next {
                try save(next)
                managingHost?.recordChange("pairing.runnerRemoved", mac: id,
                                           details: ["confirmed": String(notice == nil)])
            }
            updatePairings(next)
            pairingMessage = nil
            unconfirmedRemoval = notice.map { UnconfirmedRemoval(mac: id, report: $0) }
            if notice != nil {
                let removed: RemovedMac = role == .coordinator ? .runner(hostID: mac.hostID) : .host(hostID: mac.hostID)
                showRemovalNotice(for: removed, named: mac.name)
            }
        } catch {
            managingHost?.recordChange("pairing.runnerRemoved", "failed", mac: id, reason: "saveFailed")
            pairingMessage = ["Could not remove \(mac.name): \(error.localizedDescription)", notice].compactMap { $0 }.joined(separator: " ")
            settings[id]?.removalError = pairingMessage
        }
    }

    func synchronizedSettings(beforeRegistering id: HostPairing.ID) async throws -> HostSettingsReport {
        guard let mac = mac(id), let endpoint = endpoints[id] else { throw HostLinkError.unreachable("The runner is offline.") }
        return try await synchronizedSettings(of: mac, at: endpoint)
    }

    func synchronizedSettings(of mac: PairedMac, at endpoint: NWEndpoint, for command: RemoteOperation.Command? = nil) async throws -> HostSettingsReport {
        let update = try await updateSettings(of: mac, at: endpoint, requiresSwiftBuild: command?.overridesSwiftBuild != true)
        if let error = update.syncError { throw error }
        return update.report
    }

    func revokeGrant(authenticatedBy pairing: HostPairing) throws {
        guard let mac = macs.first(where: { activeGrant(for: $0)?.pairing(named: $0.name) == pairing }) else {
            throw HostLinkError.rejected
        }
        // An answer sent before Stop Management must not cause a replacement grant.
        updates[mac.id]?.task.cancel()
        try replaceGrant(on: mac, with: nil)
    }

    private func replaceGrant(on mac: PairedMac, with grant: ClientGrant?) throws {
        if let previous = mac.clientGrant {
            settings[mac.id]?.revokedGrant = previous.id
            managingHost?.management.updateGrantedListeners()
        }
        var saved = try readPairings()
        guard let index = saved.firstIndex(where: { $0.id == mac.id }), saved[index] == mac else {
            throw HostSettingsError("The management pairing changed.")
        }
        saved[index].clientGrant = grant
        try save(saved)
        updatePairings(saved)
        if let previous = mac.clientGrant {
            managingHost?.recordChange("pairing.grantRevoked", mac: mac.id, details: ["grantID": previous.id.uuidString])
        }
        if let grant {
            managingHost?.recordChange("pairing.grantIssued", mac: mac.id, details: ["grantID": grant.id.uuidString])
        }
    }

    /// The management connection has already authenticated the native service and returned its settings.
    /// Persist before sending, so a lost reply or a restart retries exactly the same credential.
    private func grantClient(to mac: PairedMac, generation: UUID?, installed: UUID?,
                                owner: HostSettingsModel, link: HostLink.Exchange) async throws {
        try owner.management.prepareLocalSubmission()
        let grant: ClientGrant
        if let saved = activeGrant(for: mac), saved.generation == generation {
            grant = saved
            if installed == grant.id { return }
        } else {
            grant = ClientGrant(managementID: mac.id, coordinatorID: owner.management.hostID,
                                   generation: generation, id: UUID(),
                                   key: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
            try replaceGrant(on: mac, with: grant)
        }
        var outcome = "unknown"
        defer { owner.recordChange("pairing.grantInstalled", outcome, mac: mac.id, details: ["grantID": grant.id.uuidString]) }
        let result = try await link.request(.installClientGrant(grant))
        if case .refused(let message) = result {
            outcome = "refused"
            throw HostSettingsError(message)
        }
        guard case .completed = result else { throw HostLinkError.unexpectedReply }
        outcome = "succeeded"
    }

    private func requireEndpoint(_ endpoint: NWEndpoint, of mac: PairedMac) throws {
        guard !Task.isCancelled, !isShuttingDown else { throw CancellationError() }
        guard endpoints[mac.id] == endpoint else { throw HostLinkError.unreachable("\(mac.name)'s address changed.") }
    }

    private func readNativeSettings(of mac: PairedMac, at endpoint: NWEndpoint,
                                    owner: HostSettingsModel) async throws -> HostSettingsReport {
        if let mismatch = advertisedMismatches[mac.id] { throw HostLinkError.incompatible(mismatch) }
        let changes = settings[mac.id]?.changeCount
        return try await HostLink.within(HostLink.requestTimeout) { [self] in
            try await HostLink.exchange(with: endpoint, key: mac.pairing.symmetricKey,
                                        identity: mac.id.uuidString, version: version) { @MainActor [self] link in
                let reply = try await link.request(.settings(.read))
                guard case .nativeSettings(let report, let hostID, let generation, let installed) = reply else {
                    return try reply.settingsReport()
                }
                guard hostID == mac.hostID, let current = self.mac(mac.id), current.pairing == mac.pairing,
                      let state = settings[mac.id] else { throw CancellationError() }
                try requireEndpoint(endpoint, of: mac)
                // An edit can overtake a successful read. readStatus skips the stale snapshot.
                // A later service report must also win over this read for grant issuance.
                guard state.changeCount == changes else { return report }
                if state.publicVM != nil { state.show(publicVM: nil) }
                do {
                    try await AuditOperation.$current.withValue(.init(source: "system")) {
                        try await grantClient(to: current, generation: generation, installed: installed, owner: owner, link: link)
                    }
                    state.clientGrantError = nil
                } catch {
                    if !Task.isCancelled { state.clientGrantError = "Could not grant client access: \(error.localizedDescription)" }
                }
                return report
            }
        }
    }

    private func updateSettings(of mac: PairedMac, at endpoint: NWEndpoint, requiresSwiftBuild: Bool = true) async throws -> SettingsUpdate {
        guard let owner = managingHost else {
            return (try await requestSettings(.read, from: mac, at: endpoint), nil, nil)
        }
        while let update = updates[mac.id] {
            if update.endpoint == endpoint, update.changeCount == settings[mac.id]?.changeCount,
               update.requiresSwiftBuild == requiresSwiftBuild {
                return try await update.task.value
            }
            if !requiresSwiftBuild, update.requiresSwiftBuild, update.endpoint == endpoint {
                // A command with its own service can start while the default package
                // is downloading, provided the other defaults are already current.
                let report = try await readNativeSettings(of: mac, at: endpoint, owner: owner)
                try requireEndpoint(endpoint, of: mac)
                if var desired = owner.jobOptions?.enabledEntries, let applied = report.jobOptions, report.jobOptionsReadError == nil {
                    desired.swiftBuild = applied.swiftBuild
                    if desired == applied { return (report, nil, nil) }
                }
            }
            _ = await update.task.result
            try requireEndpoint(endpoint, of: mac)
        }
        guard !isShuttingDown, !Task.isCancelled else { throw CancellationError() }
        let update = Task<SettingsUpdate, any Error> {
            defer { updates[mac.id] = nil }
            var current = try await readNativeSettings(of: mac, at: endpoint, owner: owner)
            var attempted: HostJobOptions?
            do {
                while true {
                    try requireEndpoint(endpoint, of: mac)
                    guard var desired = owner.jobOptions?.enabledEntries else {
                        throw HostSettingsError(owner.jobOptionsReadError ?? "Could not read the coordinator's job defaults.")
                    }
                    if let error = current.jobOptionsReadError { throw HostSettingsError(error) }
                    // An explicit service only needs the other defaults. Preserve the runner's
                    // selection until the next normal sync, even if its package needs repair.
                    if !requiresSwiftBuild { desired.swiftBuild = current.jobOptions?.swiftBuild }
                    let sendPackage = requiresSwiftBuild && desired.swiftBuild != nil &&
                        (current.jobOptions?.swiftBuild != desired.swiftBuild || current.swiftBuildInstalled != true)
                    // The previous connection may still be unpacking a superseded release.
                    // Confirm matching settings once to invalidate that pending write.
                    if current.jobOptions == desired && !sendPackage && current.isInstallingSwiftBuild != true {
                        return (current, nil, attempted)
                    }
                    guard current.jobOptions != nil else {
                        throw HostSettingsError("Could not read job defaults on \(mac.name).")
                    }
                    attempted = desired
                    let archive = sendPackage ? try desired.swiftBuild?.archive(in: owner.installation.hostRoot) : nil
                    let request = HostLinkRequest.syncJobOptions(desired, archive: archive)
                    let reply = try await send(request, to: mac, at: endpoint, timeout: request.replyTimeout)
                    if case .operation(.busy) = reply { throw HostAvailability.busy }
                    if case .refused(let reason) = reply { throw HostLinkError.refused(reason) }
                    guard case .settings(let saved) = reply, saved.jobOptions == desired,
                          !requiresSwiftBuild || desired.swiftBuild == nil || saved.swiftBuildInstalled == true else { throw HostLinkError.unexpectedReply }
                    current = saved
                }
            } catch {
                return (current, error, attempted)
            }
        }
        updates[mac.id] = (endpoint, settings[mac.id]?.changeCount, requiresSwiftBuild, update)
        return try await update.value
    }

    func settingsSyncErrors() -> [String] {
        var seen: Set<String> = []
        return macs.flatMap { mac in
            let state = settings[mac.id]
            return [state?.jobOptionsSyncError, state?.packageListenerError, state?.clientGrantError].compactMap { $0 }.map { "\(mac.name): \($0)" }
        }.filter { seen.insert($0).inserted }
    }

    /// A save targets a paired Mac. Once discovery moves it, verify at the replacement address once.
    /// An acknowledgment survives a disconnect. Later discoveries retry any outstanding changes.
    private func deliverJobOptions(to mac: PairedMac, at first: NWEndpoint, attempted: inout HostJobOptions?) async throws -> HostSettingsReport {
        func deliver(at endpoint: NWEndpoint) async throws -> HostSettingsReport {
            attempted = nil
            let update = try await updateSettings(of: mac, at: endpoint)
            attempted = update.attempted
            if let error = update.syncError { throw error }
            return update.report
        }
        do {
            let saved = try await deliver(at: first)
            if endpoints[mac.id] == first || endpoints[mac.id] == nil { return saved }
        }
        catch {
            guard let current = endpoints[mac.id], current != first else { throw error }
        }
        guard let replacement = endpoints[mac.id] else { throw HostLinkError.unreachable("The Mac is offline.") }
        let confirmed = try await deliver(at: replacement)
        if let current = endpoints[mac.id], current != replacement {
            throw HostLinkError.unreachable("\(mac.name)'s address changed again before its settings could be confirmed.")
        }
        return confirmed
    }

    // Overlapping saves can share one read. Only the values actually sent can have been refused.
    static func deliveryFailure(expected: HostJobOptions?, attempted: HostJobOptions?,
                                current: HostJobOptions?, refused: Bool) -> String {
        guard let attempted, attempted != expected else { return refused ? "refused" : "unknown" }
        return current == expected ? "pending" : "superseded"
    }

    // A settings reply acknowledges the local commit. Each Mac may need its own
    // package transfer, which must not hold up that reply or another runner.
    func distributeJobOptions() {
        guard !isShuttingDown else { return }
        let expected = managingHost?.jobOptions?.enabledEntries
        for mac in macs {
            guard let endpoint = endpoints[mac.id] else {
                if settings[mac.id]?.publicVM == nil {
                    managingHost?.recordChange("configuration.defaultsApplied", "pending", mac: mac.id, reason: "offline")
                }
                continue
            }
            let id = UUID()
            deliveries[id] = Task {
                defer { deliveries[id] = nil }
                guard !Task.isCancelled else { return }
                var attempted: HostJobOptions?
                do {
                    let report = try await deliverJobOptions(to: mac, at: endpoint, attempted: &attempted)
                    let outcome = report.jobOptions == expected ? "succeeded" : "superseded"
                    managingHost?.recordChange("configuration.defaultsApplied", outcome, mac: mac.id)
                    settings[mac.id]?.jobOptionsSyncError = nil
                } catch {
                    let refused: Bool = if case .refused = error as? HostLinkError { true } else { false }
                    let outcome = Self.deliveryFailure(expected: expected, attempted: attempted,
                                                       current: managingHost?.jobOptions?.enabledEntries, refused: refused)
                    managingHost?.recordChange("configuration.defaultsApplied", outcome, mac: mac.id)
                    settings[mac.id]?.jobOptionsSyncError = error.localizedDescription
                }
            }
        }
    }

    /// Reads the settings of the Mac at `endpoint`, which also shows whether it accepts this Mac. Browsing calls this
    /// when a paired Mac is found.
    func checkStatus(of id: HostPairing.ID, at endpoint: NWEndpoint) async {
        await startStatusCheck(of: id, at: endpoint)?.value
    }

    private func startStatusCheck(of id: HostPairing.ID, at endpoint: NWEndpoint) -> Task<Void, Never>? {
        guard !isShuttingDown, !Task.isCancelled, let mac = mac(id) else { return nil }
        setEndpoint(endpoint, for: id)
        if let check = statusChecks[id] { return check }
        if statuses[id] == nil || statuses[id] == .notFound { statuses[id] = .checking }
        // The shared read outlives individual callers.
        let task = Task {
            await readStatus(of: mac, at: endpoint, synchronize: true)
            if !Task.isCancelled { statusChecks[id] = nil }
        }
        statusChecks[id] = task
        return task
    }

    // A client reading the pane has a settings deadline. Discovery and dispatch own
    // synchronization, which may still be transferring a package on a separate connection.
    func refreshReport(_ id: HostPairing.ID) async {
        guard !isShuttingDown, !Task.isCancelled, let mac = mac(id), let endpoint = endpoints[id] else { return }
        await readStatus(of: mac, at: endpoint, synchronize: false)
    }

    private func readStatus(of mac: PairedMac, at endpoint: NWEndpoint, synchronize: Bool) async {
        let id = mac.id
        let changeCount = settings[id]?.changeCount
        let status: Status
        var report: HostSettingsReport?
        var github: GitHubReport?
        var managed: ManagedMacsReport?
        do {
            switch role {
            case .coordinator where !synchronize:
                report = try await requestSettings(.read, from: mac, at: endpoint)
            case .coordinator:
                let update = try await updateSettings(of: mac, at: endpoint)
                guard !Task.isCancelled else { return }
                report = update.report
                settings[id]?.jobOptionsSyncError = update.syncError?.localizedDescription
            case .client:
                if let mismatch = advertisedMismatches[id] { throw HostLinkError.incompatible(mismatch) }
                // One refresh owns one authenticated connection. Keep earlier replies if a later read fails.
                try await HostLink.exchange(
                    with: endpoint, key: mac.pairing.symmetricKey, identity: id.uuidString, version: version
                ) { @MainActor link in
                    report = try await link.request(.settings(.read)).settingsReport()
                    github = try await link.request(.github(.read)).githubReport()
                    managed = try await link.request(.macs(.read(refreshing: nil))).managedMacsReport()
                }
            }
            status = .online
        } catch HostLinkError.rejected {
            status = .rejected
        } catch HostLinkError.incompatible(let mismatch) {
            status = .incompatible(mismatch)
        } catch {
            status = .unreachable(error.localizedDescription)
        }
        // The pairing or endpoint may have changed while the request was in flight.
        guard !Task.isCancelled, self.mac(id) != nil, endpoints[id] == endpoint else { return }
        if statuses[id] != status {
            managingHost?.recordChange("runner.availability", mac: id, details: ["state": status.auditName])
        }
        statuses[id] = status
        if let report, let settings = settings[id], settings.changeCount == changeCount, !settings.isChanging {
            if settings.publicVM != nil { settings.show(publicVM: nil) }
            settings.show(report)
            if let github { settings.show(github) }
        }
        if let managed { macsManaged(by: id).show(managed) }
        if role == .client, status == .online { scheduleActionsAudit(to: mac) }
    }

    /// Applies the job limit and Simulator retention edited for a Mac, after the checks that the Mac's own window
    /// makes.
    ///
    /// - Returns: Whether the Mac saved a different job limit, so that its runner registrations need updating.
    @discardableResult
    func applyPoolConfiguration(of id: HostPairing.ID) async -> Bool {
        guard let mac = mac(id), let settings = settings[id] else { return false }
        return await settings.applyPoolConfiguration(on: mac.name) { changes in
            try await self.requestSettings(.configureRunner(changes), from: mac)
        }
    }

    func saveStorageDirectory(of id: HostPairing.ID) async {
        guard let mac = mac(id), let settings = settings[id] else { return }
        await settings.saveStorageDirectory(on: mac.name) { directory in
            try await self.requestSettings(.saveStorage(directory: directory), from: mac)
        }
    }

    func saveXcodeSelection(of id: HostPairing.ID) async {
        guard let mac = mac(id), let settings = settings[id] else { return }
        await settings.saveXcodeSelection(on: mac.name) { developerDirectory in
            try await self.requestSettings(.saveXcode(developerDirectory: developerDirectory), from: mac)
        }
    }

    func saveJobOptions(_ edits: HostJobOptions.Edits, of id: HostPairing.ID) async throws {
        guard let mac = mac(id), let settings = settings[id] else { throw HostLinkError.unexpectedReply }
        try await settings.saveJobOptions {
            try await self.requestSettings(.saveJobDefaults(edits), from: mac)
        }
    }

    func saveBuildService(of id: HostPairing.ID) async {
        guard let mac = mac(id), let settings = settings[id] else { return }
        await settings.saveBuildService(on: mac.name) { path in
            try await self.requestSettings(.saveBuildService(path: path), from: mac)
        }
    }

    @discardableResult
    func saveRunnerLabels(of id: HostPairing.ID) async -> Bool {
        guard let mac = mac(id), let settings = settings[id] else { return false }
        return await settings.saveRunnerLabels(on: mac.name) { labels in
            try await self.requestSettings(.saveRunnerLabels(labels), from: mac)
        }
    }

    func setPaused(_ isPaused: Bool, of id: HostPairing.ID) async {
        guard let mac = mac(id), let settings = settings[id] else { return }
        await settings.setPaused(isPaused, on: mac.name) { isPaused in
            try await AuditOperation.$current.withValue(AuditOperation.current ?? .init()) {
                let event = self.managingHost?.pauseEvent(isPaused, mac: id)
                do {
                    settings.show(try await self.requestSettings(.setPaused(isPaused), from: mac))
                    self.managingHost?.recordRemotePause(event)
                } catch {
                    self.managingHost?.recordRemotePause(event, error: error)
                    throw error
                }
            }
        }
    }

    func setWorkloadPaused(_ isPaused: Bool, workload: RunnerWorkload, of id: HostPairing.ID) async {
        guard let mac = mac(id), let settings = settings[id] else { return }
        await settings.setPaused(isPaused, workload: workload, on: mac.name) { value in
            try await AuditOperation.$current.withValue(AuditOperation.current ?? .init()) {
                let event = self.managingHost?.pauseEvent(value, workload: workload, mac: id)
                do {
                    settings.show(try await self.requestSettings(.setWorkloadPaused(value, workload: workload), from: mac))
                    self.managingHost?.recordRemotePause(event)
                } catch {
                    self.managingHost?.recordRemotePause(event, error: error)
                    throw error
                }
            }
        }
    }

    func prepareVM(_ setup: VMSetupRequest, on id: HostPairing.ID) async throws {
        _ = try await relay(.prepareVM(setup), to: id)
    }

    func changePublic(_ operation: PublicRunnerChange.Operation, target: PublicRunnerChange.Target, of id: HostPairing.ID) async throws {
        try managingHost?.requireConfigurationAdmission()
        guard let settings = settings[id] else { throw HostLinkError.unreachable("The Mac is no longer paired.") }
        try await AuditOperation.$current.withValue(AuditOperation.current ?? .init()) {
            var event: AuditEvent?
            if case .setPaused(let paused) = operation { event = managingHost?.pauseEvent(paused, vm: target, mac: id) }
            do {
                if settings.report?.publicVM?.target == target, settings.publicVM == nil {
                    _ = try await relay(.changeVM(operation, target: target), to: id)
                } else {
                    let previous = settings.publicVM?.details
                    do { try await settings.requestPublicChange(operation, target: target) }
                    catch {
                        if let field = HostSettingsRequest.changeVM(operation, target: target).auditedField {
                            managingHost?.recordChange("configuration." + field, error is HostSettingsError ? "refused" : "unknown", mac: id)
                        }
                        throw error
                    }
                    if let field = HostSettingsRequest.changeVM(operation, target: target).auditedField {
                        managingHost?.recordSetting(field, previous: previous?.auditValues(field) ?? [:],
                                                    current: settings.publicVM?.details?.auditValues(field) ?? [:], mac: id)
                    }
                }
                managingHost?.recordRemotePause(event)
            } catch {
                managingHost?.recordRemotePause(event, error: error)
                throw error
            }
        }
    }

    func restart(_ id: HostPairing.ID) async {
        guard let mac = mac(id), let settings = settings[id] else { return }
        let request: HostSettingsRequest = (settings.report?.activeVMJobs ?? 0) > 0 ? .restartStoppingVMs : .restart
        await settings.restart(on: mac.name) { try await self.requestSettings(request, from: mac) }
    }

    /// Changes a Mac's settings for a paired Mac, and shows the result in this coordinator's pane for the Mac as well.
    func relay(_ request: HostSettingsRequest, to id: HostPairing.ID) async throws -> HostSettingsReport {
        guard let mac = mac(id), let settings = settings[id] else {
            if let field = request.auditedField {
                managingHost?.recordChange("configuration." + field, "refused", mac: id, reason: "unpaired")
            }
            throw HostLinkError.unreachable("The Mac is no longer paired.")
        }
        settings.beginChange()
        defer { settings.endChange() }
        if case .setWorkloadPaused = request {
            guard let report = settings.report else { throw HostSettingsError("\(mac.name) has no native queue settings.") }
            guard report.pausedWorkloads != nil else {
                throw HostSettingsError("Update XcodeHomeRunner on \(mac.name) to pause individual workloads.")
            }
        }
        let report = try await requestSettings(request, from: mac)
        settings.show(report)
        return report
    }

    /// Reads a Mac's settings now, if it is found on the network.
    func refresh(_ id: HostPairing.ID) async {
        if let endpoint = endpoints[id] { await checkStatus(of: id, at: endpoint) }
    }

    private func send(
        _ request: HostLinkRequest, to mac: PairedMac, at endpoint: NWEndpoint, timeout: Duration = HostLink.requestTimeout
    ) async throws -> HostLinkReply {
        if let mismatch = advertisedMismatches[mac.id] { throw HostLinkError.incompatible(mismatch) }
        if request.requiresReplyBeforeHostUpdate {
            let id: UUID
            switch request {
            case .keyRequest(let request, _), .cancelPreparation(let request): id = request
            default: id = UUID()
            }
            return try await withOutgoingAction(id) {
                try await HostLink.send(request, to: endpoint, key: mac.pairing.symmetricKey, identity: mac.id.uuidString, version: version,
                                        timeout: timeout)
            }
        }
        return try await HostLink.send(
            request, to: endpoint, key: mac.pairing.symmetricKey, identity: mac.id.uuidString, version: version,
            timeout: timeout
        )
    }

    private func withOutgoingAction<Result: Sendable>(_ id: UUID, operation: @MainActor () async throws -> Result) async throws -> Result {
        let owns = !outgoingActions.contains(id)
        if owns {
            try (managingHost ?? clientJobs.localService?.settings)?.requireConfigurationAdmission()
            outgoingActions.insert(id)
        }
        defer { if owns { outgoingActions.remove(id) } }
        return try await operation()
    }

    func keyReply(_ action: KeyRequest, on host: PairedMac) async throws -> HostLinkReply {
        let id = UUID()
        return try await withOutgoingAction(id) {
            try Task.checkCancellation()
            // Obtain the receipt even if Cancel is pressed while the request is in flight.
            var result = try await Task { try await clientReply(.keyRequest(id, action), from: host) }.value
            do {
                while case .pendingKeyRequest(let pending) = result {
                    guard id == pending else { throw HostLinkError.unexpectedReply }
                    try await HostLink.clock.sleep(for: .seconds(1))
                    result = try await clientReply(.keyRequest(id, nil), from: host)
                }
                return result
            } catch where Task.isCancelled {
                switch action {
                case .distribution(.prepare), .distribution(.start):
                    let reply = try await Task { try await clientReply(.cancelPreparation(id), from: host) }.value
                    if case .distribution = reply { return reply }
                    throw CancellationError()
                default: throw error
                }
            }
        }
    }

    func distribution(_ request: DistributionRequest, on host: PairedMac,
                      beginActivity: RunActivity.Begin = RunActivity.begin) async throws -> DistributionReport {
        let endActivity: (() -> Void)? = switch request {
        case .start, .upload, .cancel: beginActivity()
        default: nil
        }
        defer { endActivity?() }
        let answer: HostLinkReply = switch request {
        case .list, .cancel, .output: try await clientReply(.distribution(request), from: host)
        default: try await keyReply(.distribution(request), on: host)
        }
        guard case .distribution(let report) = answer else {
            throw HostLinkError.unexpectedReply
        }
        // A log reply carries no history.
        if case .output = request { return report }
        settings[host.id]?.lastRuns.distributions = report.runs.filter { $0.stage.inProgress }
        return report
    }

    func clientReply(_ request: HostLinkRequest, from host: PairedMac) async throws -> HostLinkReply {
        guard clientDestination(host.id) == host, let endpoint = endpoints[host.id] else { throw notFound(host) }
        if case .runs = request {
            if let historyRead, historyRead.coordinator == host.id { return try await historyRead.task.value }
            let task = Task {
                defer { if !Task.isCancelled { historyRead = nil } }
                return try await clientReply(request, from: host, at: endpoint)
            }
            historyRead = (host.id, task)
            return try await task.value
        }
        return try await clientReply(request, from: host, at: endpoint)
    }

    private func clientReply(_ request: HostLinkRequest, from host: PairedMac, at endpoint: NWEndpoint) async throws -> HostLinkReply {
        let answer = try await send(request, to: host, at: endpoint, timeout: request.replyTimeout)
        if case .refused(let reason) = answer { throw HostSettingsError(reason) }
        if case .runs(let report) = answer, !Task.isCancelled {
            settings[host.id]?.lastRuns = RunReport(
                runs: report.runs.filter { $0.finishedAt == nil },
                distributions: report.distributions?.filter { $0.stage.inProgress }
            )
        }
        return answer
    }

    private func requestSettings(
        _ request: HostSettingsRequest, from mac: PairedMac, at endpoint: NWEndpoint? = nil
    ) async throws -> HostSettingsReport {
        let field = request.auditedField
        if managingHost != nil, request.isChange, AuditOperation.current == nil {
            return try await AuditOperation.$current.withValue(.init()) {
                try await requestSettings(request, from: mac, at: endpoint)
            }
        }
        do {
            guard let endpoint = endpoint ?? endpoints[mac.id] else { throw notFound(mac) }
            let command: HostLinkRequest = managingHost != nil && request.isChange
                ? .applySettings(request, operation: AuditOperation.current?.id ?? UUID())
                : .settings(request)
            let report = try await send(command, to: mac, at: endpoint, timeout: command.replyTimeout).settingsReport()
            if let field {
                managingHost?.recordSetting(field, previous: report.previousAuditValues ?? [:], current: report.auditValues(field), mac: mac.id)
            }
            return report
        } catch {
            if let field {
                let refused: Bool = if case .refused = error as? HostLinkError { true } else { false }
                managingHost?.recordChange("configuration." + field, refused ? "refused" : "unknown", mac: mac.id)
            }
            throw error
        }
    }

    /// Starts the coordinator's GitHub sign-in and, once GitHub issued its code, opens GitHub's page for it in this Mac's
    /// browser.
    func signIn(to id: HostPairing.ID) async {
        guard let mac = mac(id), let settings = settings[id], var report = await changeGitHub(.signIn, of: id) else { return }
        // The coordinator answers before GitHub issues the code, so the sign-in can be cancelled while it waits.
        while report.isConnecting, report.signInCode == nil {
            let changeCount = settings.changeCount
            do {
                try await Task.sleep(for: Self.signInCodeInterval)
                report = try await requestGitHub(.read, from: mac)
            } catch is CancellationError {
                return
            } catch {
                settings.githubError = PairedMacSettings.changeFailure(error, on: mac.name)
                return
            }
            // A change made meanwhile, such as cancelling, already showed newer settings than this read.
            guard settings.changeCount == changeCount, !settings.isChanging else { return }
            settings.show(report)
        }
        if let code = report.signInCode, !openURL(code.verificationURI) {
            settings.githubError = "Could not open your browser."
        }
    }

    func cancelSignIn(to id: HostPairing.ID) async { await changeGitHub(.cancelSignIn, of: id) }
    func signOut(of id: HostPairing.ID, confirmedLogin: String) async {
        await changeGitHub(.disconnectAccount(confirmedLogin), of: id)
    }
    func reloadRepositories(of id: HostPairing.ID) async { await changeGitHub(.reloadRepositories, of: id) }

    /// Sends explicit edits, or asks the coordinator to retry registration against its current saved selection.
    func applyRepositorySelection(_ selection: RepositoryEdits?, of id: HostPairing.ID) async {
        await changeGitHub(selection.map(GitHubRequest.editRepositories) ?? .retryPrivateRunnerRegistration, of: id)
    }

    func setCacheBranch(_ branch: String?, repository: Int, login: String, of id: HostPairing.ID) async throws {
        guard await changeGitHub(.setCacheBranch(repository: repository, login: login, branch: branch), of: id) != nil else {
            throw HostSettingsError(settings[id]?.githubError ?? "The coordinator is not ready to update GitHub settings.")
        }
    }

    /// Opens the page that chooses the repositories of the coordinator's GitHub App, in this Mac's browser.
    func addRepositories(to id: HostPairing.ID, organization: Bool = false) {
        guard let settings = settings[id], let github = settings.github else { return }
        let url = organization ? github.addOrganizationURL : github.installationURL
        settings.githubError = openURL(url) ? nil : "Could not open your browser."
    }

    /// Sends a change to a coordinator's GitHub settings and shows the settings that the coordinator answers with.
    @discardableResult
    private func changeGitHub(_ request: GitHubRequest, of id: HostPairing.ID) async -> GitHubReport? {
        guard let mac = mac(id), let settings = settings[id], !settings.isChangingGitHub else { return nil }
        settings.isChangingGitHub = true
        settings.beginChange()
        defer {
            settings.isChangingGitHub = false
            settings.endChange()
        }
        do {
            let report = try await requestGitHub(request, from: mac)
            settings.githubError = nil
            settings.show(report)
            return report
        } catch {
            settings.githubError = PairedMacSettings.changeFailure(error, on: mac.name)
            return nil
        }
    }

    private func requestGitHub(_ request: GitHubRequest, from mac: PairedMac) async throws -> GitHubReport {
        guard let endpoint = endpoints[mac.id] else { throw notFound(mac) }
        let request = HostLinkRequest.github(request)
        return try await send(request, to: mac, at: endpoint, timeout: request.replyTimeout).githubReport()
    }

    /// Sends the paired Mac’s request for information about managed runners.
    func requestManagedMacs(_ request: ManagedMacsRequest, from id: HostPairing.ID) async throws -> ManagedMacsReport {
        guard let mac = mac(id) else { throw HostLinkError.unreachable("The Mac is no longer paired.") }
        guard let endpoint = endpoints[id] else { throw notFound(mac) }
        let request = HostLinkRequest.macs(request)
        return try await send(request, to: mac, at: endpoint, timeout: request.replyTimeout).managedMacsReport()
    }

    func runtimes(_ request: SimulatorRuntimeRequest, on id: HostPairing.ID) async throws -> SimulatorRuntimeReply {
        try await runtimes(request, on: nil, through: id)
    }

    func runtimes(_ request: SimulatorRuntimeRequest, on managed: HostPairing.ID?, through id: HostPairing.ID) async throws -> SimulatorRuntimeReply {
        guard let mac = mac(id), let endpoint = endpoints[id] else { throw HostLinkError.unreachable("The Mac was not found.") }
        let message = HostLinkRequest.simulatorRuntimes(request, mac: managed)
        return try await send(message, to: mac, at: endpoint, timeout: message.replyTimeout).runtimeReply()
    }

    func readActivity(of id: HostPairing.ID, after clock: RunnerMetricSample.SampleClock?) async throws -> [RunnerMetricSample] {
        if let settings = settings[id], settings.publicVM != nil {
            return settings.resourceHistory.samples(after: clock)
        }
        return try await readActivity(of: nil, through: id, after: clock)
    }

    func readActivity(
        of managedMac: HostPairing.ID?, through id: HostPairing.ID, after clock: RunnerMetricSample.SampleClock?
    ) async throws -> [RunnerMetricSample] {
        guard let mac = mac(id), let endpoint = endpoints[id] else { throw HostLinkError.unreachable("The Mac was not found.") }
        let request = HostLinkRequest.activity(mac: managedMac, after: clock)
        switch try await send(request, to: mac, at: endpoint, timeout: request.replyTimeout) {
        case .activity(let samples): return samples
        case .refused(let reason): throw HostLinkError.refused(reason)
        default: throw HostLinkError.unexpectedReply
        }
    }

    /// Ask the assigned runner on its authenticated management connection.
    /// Never take the device identifier from the checkout or a job request.
    func provisioningDevice(on id: HostPairing.ID) async throws -> Data {
        guard let runner = mac(id) else { throw HostLinkError.rejected }
        guard let endpoint = endpoints[id] else { throw notFound(runner) }
        let reply = try await send(.provisioningDevice, to: runner, at: endpoint)
        guard mac(id)?.pairing == runner.pairing else { throw HostLinkError.rejected }
        if case .refused(let message) = reply { throw HostLinkError.refused(message) }
        guard case .provisioningDevice(let device) = reply else { throw HostLinkError.unexpectedReply }
        return device
    }

    /// Sends a request about a Mac's runner folders, and throws the Mac's refusal.
    func requestRunners(_ request: RunnerRequest, from id: HostPairing.ID) async throws -> HostLinkReply {
        guard let mac = mac(id) else { throw HostLinkError.unreachable("The Mac is no longer paired.") }
        guard let endpoint = endpoints[mac.id] else { throw notFound(mac) }
        let request = HostLinkRequest.runners(request)
        let reply = try await send(request, to: mac, at: endpoint, timeout: request.replyTimeout)
        if case .refused(let message) = reply { throw HostLinkError.refused(message) }
        return reply
    }

    /// How the person ends this pairing on the other Mac.
    private static func endingInstruction(on macName: String, role: PairingRole) -> String {
        switch role {
        case .coordinator: "Choose Stop Management on \(macName)"
        case .client: "Remove this Mac under Paired Macs on \(macName)"
        }
    }

    private static func missingKeyNotice(on mac: String, role: PairingRole) -> String {
        "This Mac could not notify \(mac). \(endingInstruction(on: mac, role: role)) to finish disconnecting."
    }

    private static func remainingAccess(for role: PairingRole) -> String {
        switch role {
        case .coordinator: "It accepts this Mac as its coordinator until you choose Stop Management on it."
        case .client: "It accepts this Mac as a paired Mac until you remove this Mac under Paired Macs on it."
        }
    }

    private func save(_ macs: [PairedMac]) throws {
        if macs.isEmpty { try store.remove() }
        else { try store.write(JSONEncoder().encode(macs)) }
        if role == .client, browses { HostControl.clientHostChanged() }
    }

    private func setEndpoint(_ endpoint: NWEndpoint?, for id: HostPairing.ID) {
        guard endpoints[id] != endpoint else { return }
        if historyRead?.coordinator == id {
            historyRead?.task.cancel()
            historyRead = nil
        }
        slotReads.removeValue(forKey: id)?.cancel()
        statusChecks.removeValue(forKey: id)?.cancel()
        statuses[id] = nil
        endpoints[id] = endpoint
    }

    /// Forgets what was read from a Mac that left the list.
    private func forgetSettings(of id: HostPairing.ID) {
        settings[id] = nil
        relayed[id] = nil
    }

    private func managementServicesChanged(_ found: [Bonjour.Endpoint]) {
        advertised = [:]
        let previous = advertisedMismatches
        advertisedMismatches = [:]
        for service in found {
            guard let value = service.txtRecord[HostLink.pairingKeyName], let id = UUID(uuidString: value) else { continue }
            advertised[id] = service.nwEndpoint
            let remote = service.txtRecord[HostLink.versionKeyName].flatMap { Int($0) } ?? 0
            advertisedMismatches[id] = VersionMismatch(theirs: remote, own: version)
            if advertisedMismatches[id] != previous[id] { setEndpoint(nil, for: id) }
        }
        advertisedServicesChanged()
    }

    /// Checks the paired Macs whose service appeared or moved, and forgets the status of the ones no longer found.
    private func advertisedServicesChanged() {
        let current = browsingError == nil ? advertised.filter {
            role == .client ? clientDestination($0.key) != nil : mac($0.key) != nil
        } : [:]
        let previous = endpoints
        for id in previous.keys where current[id] == nil {
            setEndpoint(nil, for: id)
            if browsingError == nil, currentBrowser != nil {
                statuses[id] = .notFound
                managingHost?.recordChange("runner.availability", mac: id, details: ["state": "notFound"])
            }
        }
        for (id, endpoint) in current where previous[id] != endpoint {
            setEndpoint(endpoint, for: id)
            statuses[id] = .checking
            _ = startStatusCheck(of: id, at: endpoint)
        }
    }

    /// The coordinator window and client requests share each live slot probe. A settings read
    /// can contain an older pool snapshot and cannot replace the probe.
    func readRunnerSlots(for selected: Set<UUID>? = nil) async -> [RunnerMacStatus] {
        let reads = nativeMacs.filter { selected?.contains($0.id) ?? true }.map { mac in
            if let read = slotReads[mac.id] { return read }
            let read = Task { [endpoint = endpoints[mac.id]] in
                defer { if !Task.isCancelled { slotReads[mac.id] = nil } }
                do {
                    guard let endpoint else {
                        if status(of: mac.id) == .checking { return runnerStatus(of: mac.listed) }
                        throw HostLinkError.unreachable(mac.name)
                    }
                    let reply = try await send(.runnerSlots, to: mac, at: endpoint, timeout: HostLinkRequest.runnerSlots.replyTimeout)
                    guard case .runnerSlots(let slots, let vm) = reply else { throw HostLinkError.unexpectedReply }
                    return RunnerMacStatus(id: mac.id, name: mac.name, slots: slots, publicVM: vm)
                } catch {
                    let slots = RunnerSlots(state: .unknown, available: nil, reason: error.localizedDescription)
                    return RunnerMacStatus(id: mac.id, name: mac.name, slots: slots)
                }
            }
            slotReads[mac.id] = read
            return read
        }
        var samples: [RunnerMacStatus] = []
        for read in reads { samples.append(await read.value) }
        if let selected {
            // Dedicated services push reports with their existing expiry instead of answering native probes.
            samples += macs.filter { selected.contains($0.id) && settings[$0.id]?.publicVM != nil }.map { runnerStatus(of: $0.listed) }
        }
        return samples
    }

    /// Only updating an assigned Mac needs recovery diagnostics from a full settings read.
    /// Keep those reports local to this decision, separate from the normal shared slot probe.
    func readRunnerSlotsForUpdate(native: Set<UUID>, publicVM: Set<UUID>) async -> [(sample: RunnerMacStatus, report: HostSettingsReport?)] {
        let samples = await readRunnerSlots(for: native.union(publicVM))
        let reads = samples.map { sample in Task { () -> (sample: RunnerMacStatus, report: HostSettingsReport?) in
            guard let id = sample.id, let mac = mac(id), let endpoint = endpoints[id], status(of: id) == .online,
                  !sample.isDedicatedVM, native.contains(id) || (publicVM.contains(id) && sample.publicVM == nil) else { return (sample, nil) }
            return (sample, try? await requestSettings(.read, from: mac, at: endpoint))
        } }
        defer { for read in reads { read.cancel() } }
        var reports: [(sample: RunnerMacStatus, report: HostSettingsReport?)] = []
        for read in reads { reports.append(await read.value) }
        return reports
    }

    private func checkFoundMacs() {
        guard clientUpdates == nil else { return }
        // A Mac installing Swift Build must not set the refresh rate of the other Macs.
        for (id, endpoint) in endpoints { _ = startStatusCheck(of: id, at: endpoint) }
    }

    /// Lists the Macs found waiting to pair. Browsing calls this, and tests call it in place of Bonjour.
    func pairableMacsChanged(_ found: [PairableMac]) {
        guard isDiscovering else { return }
        discoveryMessage = nil
        pairableMacs = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func showDiscoveryWaiting(_ error: any Error) {
        guard pairableBrowsing != nil else { return }
        discoveryMessage = Self.browsingProblem(error)
    }

    private static func browsingProblem(_ error: any Error) -> String {
        if HostLink.isLocalNetworkDenial(error) { return HostLink.localNetworkDenialMessage }
        return "Could not look for Macs on the local network: \(error.localizedDescription)"
    }
}

private extension HostLink.Exchange {
    @MainActor func request(_ request: HostLinkRequest) async throws -> HostLinkReply {
        try await HostLink.within(request.replyTimeout) {
            try await send(request)
            return try await receive()
        }
    }
}

private extension HostLinkReply {
    func settingsReport() throws -> HostSettingsReport {
        switch self {
        case .settings(let report), .nativeSettings(let report, _, _, _): return report
        case .refused(let message): throw HostLinkError.refused(message)
        default: throw HostLinkError.unexpectedReply
        }
    }

    func githubReport() throws -> GitHubReport {
        switch self {
        case .github(let report): return report
        case .refused(let message): throw HostLinkError.refused(message)
        default: throw HostLinkError.unexpectedReply
        }
    }

    func managedMacsReport() throws -> ManagedMacsReport {
        switch self {
        case .macs(let report): return report
        case .refused(let message): throw HostLinkError.refused(message)
        default: throw HostLinkError.unexpectedReply
        }
    }
}

extension HostLinkRequest {
    fileprivate var requiresReplyBeforeHostUpdate: Bool {
        if requiresAdmin { return true }
        switch self {
        case .keyRequest, .cancelPreparation, .cancelKeyJob, .access(.set), .applySettings: return true
        case .distribution(let request):
            switch request { case .list, .output: return false; default: return true }
        default: return false
        }
    }

    /// How long a paired Mac has to answer the request. A Mac answers a read at once, and a change once it applied
    /// it, which can take a download or a call to GitHub.
    @MainActor var replyTimeout: Duration {
        switch self {
        case .applySettings, .deliverAudit, .audit(.retention): PairedMacs.changeTimeout
        case .audit(.list), .runs, .settings(.read), .syncJobOptions(_, nil), .installClientGrant, .github(.read), .provisioningDevice:
            HostLink.requestTimeout
        case .keyRequest, .cancelPreparation, .cancelKeyJob, .access, .repositoryEntries, .distribution, .buildArchive, .archiveChunk, .actions, .actionSummary, .settings, .syncJobOptions(_, .some), .github, .nativeReport, .nativeReady, .nativePrepared, .nativeFinished, .publicRepositories, .publicVMReady, .requestSwiftBuild, .runnerReceived, .publicVMFinished, .publicRunnerReport, .fetchPackage, .packageData, .packageEnd, .compilerCache, .developmentSigning, .signingJob, .signingFrame:
            PairedMacs.changeTimeout
        case .macs(let request):
            // The coordinator reads or changes one of its Macs before it answers, within its own time limits.
            switch request {
            case .read(refreshing: nil), .discover, .pair, .confirmCode, .cancelPairing: HostLink.requestTimeout
            case .read, .listRunners: HostLink.requestTimeout * 3
            case .prepareVM, .changePublic, .changeHostedVM, .configureRunner, .configureSharedRunner, .saveStorage, .saveXcode, .saveBuildService, .saveRunnerLabels, .setPaused, .setWorkloadPaused, .restart, .restartStoppingVMs,
                 .remove:
                PairedMacs.changeTimeout
            }
        case .runners(let request):
            switch request {
            case .prepareArchive: PairedMacs.downloadTimeout
            case .installPrivateRunner: PairedMacs.changeTimeout
            default: HostLink.requestTimeout
            }
        case .simulatorRuntimes(.list, _), .simulatorRuntimes(.install, _): PairedMacs.changeTimeout
        case .simulatorRuntimes(_, let mac): mac == nil ? HostLink.requestTimeout : HostLink.requestTimeout * 2
        case .runnerSlots: HostLink.requestTimeout * 2
        case .activity(let mac, _): mac == nil ? HostLink.requestTimeout : HostLink.requestTimeout * 2
        case .operation, .unpair:
            HostLink.requestTimeout
        }
    }
}
