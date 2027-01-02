import ComputeKit
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerKit

/// The coordinator uses its runner pairings to handle client requests, then returns the updated list.
enum ManagedMacsRequest: Codable, Sendable {
    var isChange: Bool {
        switch self {
        case .read, .listRunners, .discover, .pair, .confirmCode, .cancelPairing: false
        default: true
        }
    }

    /// - Parameter refreshing: A Mac whose settings the coordinator reads again first, because the paired Mac shows its pane.
    case read(refreshing: HostPairing.ID?)
    case listRunners
    case changePublic(PublicRunnerChange.Operation, target: PublicRunnerChange.Target, mac: HostPairing.ID)
    case prepareVM(VMSetupRequest, mac: HostPairing.ID)
    case changeHostedVM(PublicRunnerChange.Operation, target: PublicRunnerChange.Target, mac: HostPairing.ID)
    case configureRunner(HostExecutionPool.ConfigurationUpdate, mac: HostPairing.ID)
    case configureSharedRunner(HostExecutionPool.ConfigurationUpdate, mac: HostPairing.ID)
    case saveStorage(directory: String, mac: HostPairing.ID)
    case saveXcode(developerDirectory: String?, mac: HostPairing.ID)
    case saveBuildService(path: String?, mac: HostPairing.ID)
    case saveRunnerLabels([String], mac: HostPairing.ID)
    case setPaused(Bool, mac: HostPairing.ID)
    case setWorkloadPaused(Bool, workload: RunnerWorkload, mac: HostPairing.ID)
    case restart(mac: HostPairing.ID)
    case restartStoppingVMs(mac: HostPairing.ID)
    /// Ends the pairing between the coordinator and a Mac.
    case remove(mac: HostPairing.ID)
    /// Lists the Macs that wait to pair with the coordinator. The coordinator keeps looking while clients keep asking.
    case discover
    /// Starts pairing the coordinator with a waiting Mac. Later reads carry the code to confirm, and the result.
    ///
    /// - Parameter attempt: Names this pairing, so that the paired Mac reads and cancels only its own.
    case pair(waitingMac: WaitingMac.ID, attempt: UUID)
    /// Confirms that the Mac being paired as `attempt` shows the same code as the report.
    case confirmCode(attempt: UUID)
    /// Stops the pairing that the paired Mac started as `attempt`, if the coordinator is still pairing for it.
    case cancelPairing(attempt: UUID)
}

extension RunnerSlots {
    @MainActor func forHost(_ host: HostSettingsModel) -> Self {
        var slots = self
        if let workloads = slots.workloads {
            for (index, workload) in workloads.enumerated() {
                let members = workload.sharedWorkloads.map { Array($0.keys) } ?? [workload.id]
                let admissions = Dictionary(uniqueKeysWithValues: members.map { id -> (String, Workload.Admission) in
                    let paused = host.isPaused || RunnerWorkload(rawValue: id).map(host.pausedWorkloads.contains) == true
                    return (id, paused ? .paused : .accepting)
                })
                slots.workloads?[index].admission = admissions.values.allSatisfy { $0 == .paused } ? .paused : .accepting
                if workload.sharedWorkloads != nil { slots.workloads?[index].sharedWorkloads = admissions }
            }
        }
        // Direct builds can still use the macOS slots, so keep the counts.
        if let volume = host.xcodeStorageAccess.deniedVolume,
           let index = workloads?.firstIndex(where: { $0.id == RunnerWorkload.macOS.rawValue && $0.limit > 0 }) {
            slots.workloads?[index].reason = "Xcode can’t read “\(volume)”. No GitHub jobs or direct tests."
        }
        if host.isPaused || host.hostState != .running || host.activeStorageDirectory == nil {
            let reason = host.isPaused ? nil : (host.storageError ?? host.hostState.rawValue)
            slots = Self(state: host.isPaused ? .paused : .unavailable, limit: limit, active: active,
                         waiting: waiting, reason: reason, workloads: slots.workloads, sharedSimulatorLimit: sharedSimulatorLimit)
        } else if (status == .available || status == .busy || status == .paused), let workloads = slots.workloads {
            let free = workloads.reduce(0) { $0 + $1.available }
            let enabled = workloads.filter { $0.limit > 0 }
            let allPaused = !enabled.isEmpty && enabled.allSatisfy { $0.admission == .paused }
            slots = Self(state: allPaused ? .nativePaused : free > 0 ? .available : .busy, available: free, limit: limit, active: active,
                         waiting: waiting, reason: reason, workloads: workloads, sharedSimulatorLimit: sharedSimulatorLimit)
        }
        slots.macFamily = RunnerMacFamily.current?.rawValue
        return slots
    }
}

/// One edit travels back with the next authenticated VM report. Its receipt confirms the write on the runner.
struct PublicRunnerChange: Codable, Sendable {
    struct Target: Codable, Equatable, Sendable {
        let session: UUID
        let repository: Int
    }

    enum Operation: Codable, Sendable {
        case setPaused(Bool)
        case saveStorage(directory: String)
        case setVMCount(Int)
        case checkNativeRunners(Set<Int>)
    }

    struct Receipt: Codable, Equatable, Sendable {
        let id: UUID
        let error: String?
        var nativeRepositoryIDs: Set<Int>?
    }

    let id: UUID
    let operation: Operation
}

/// A dedicated public service reports over its pairing. It has no native job slots or editable native runner settings.
struct PublicRunnerStatus: Codable, Equatable, Sendable {
    static let label = "xcode-runnerkit-public"
    static let supportedVMCounts = 1...2

    // Older clients require a numeric target on every Mac. Zero is reserved for a pool,
    // never used to request a GitHub grant. Its selection can change within one service session.
    static let poolTarget = 0
    let repositoryID: Int
    let repository: String?
    var state: RunnerServiceState
    var details: Details?

    struct Details: Codable, Equatable, Sendable {
        let cpuCount: Int
        let memoryBytes: UInt64
        let volumeFreeBytes: Int64?
        var volumeTotalBytes: Int64?
        var volumeUUID: String?
        let guest: Guest?
        var hostSample: RunnerMetricSample
        var macFamily: String?
        var isPaused: Bool?
        var receipt: PublicRunnerChange.Receipt?
        var storage: Storage?
        var vmCount: Int?
        var slots: [Slot]?
        var repositories: [Repository]?
        var hosted: Bool?
        var supportsPrivateVM: Bool?
    }

    struct Repository: Codable, Equatable, Sendable, Identifiable {
        let id: Int
        let fullName: String
        let error: String?
        var readyCount: Int?
    }

    struct Slot: Codable, Equatable, Sendable, Identifiable {
        let number: Int
        let state: RunnerServiceState
        let guest: Guest?
        let error: String?
        var repository: String?
        var id: Int { number }
    }

    struct Storage: Codable, Equatable, Sendable {
        let directory: URL
        let pending: URL?
        let volumes: [RunnerVolume]?
        let copying: Bool
        let error: String?
    }

    /// Captured by the trusted guest during preflight, before a workflow enters the VM.
    typealias Guest = VMGuestInfo

    var readyCount: Int {
        guard state != .offline, details?.isPaused != true else { return 0 }
        let waiting = details?.slots?.count { $0.state == .waitingForJob } ?? 0
        // Older runners also reported an unregistered guest as waiting. The same slots can
        // serve many repositories, so their per-repository counts must not be added.
        if let repositories = details?.repositories, repositories.allSatisfy({ $0.readyCount != nil }) {
            return min(waiting, repositories.compactMap(\.readyCount).max() ?? 0)
        }
        return waiting
    }

    func occupiedCount(excluding guests: Set<Int> = []) -> Int {
        let occupied: Set<RunnerServiceState> = [.startingJob, .running, .finishing]
        if let slots = details?.slots, !slots.isEmpty {
            return slots.count { occupied.contains($0.state) && !guests.contains($0.number) }
        }
        return occupied.contains(state) && guests.isEmpty ? 1 : 0
    }

    var availability: String? {
        guard state != .offline else { return nil }
        guard let count = details?.vmCount else { return state.rawValue }
        if count == 0 { return "Off" }
        if details?.isPaused == true { return "Paused" }
        return "\(readyCount) of \(count) ready"
    }

    var target: PublicRunnerChange.Target? {
        guard details?.isPaused != nil, let session = details?.hostSample.clock?.session else { return nil }
        return .init(session: session, repository: repositoryID)
    }

    var repositoryTitle: String { repository ?? "Repository \(repositoryID)" }

    static func poolTitle(_ repositories: [Repository]) -> String {
        guard let first = repositories.first else { return "No repositories" }
        return repositories.count == 1 ? first.fullName : "\(repositories.count) repositories"
    }

    static func listenerName(pairing: UUID, slot: Int) -> String {
        "xhr-public-\(pairing.uuidString.lowercased())" + (slot == 1 ? "" : "-\(slot)")
    }

    // GitHub returns HTTP 400 for scale set names longer than 64 characters, even during lookup.
    static func scaleSetName(coordinator: UUID, workload: RunnerWorkload? = nil) -> String {
        let kind = workload.map { String($0.rawValue.dropFirst("xcode-runnerkit-".count)) } ?? "public"
        // This name identifies the existing scale set on GitHub, including its pending jobs.
        return "xhr-\(kind)-manager-\(coordinator.uuidString.lowercased())"
    }
}

struct RunnerMacStatus: Codable, Equatable, Identifiable, Sendable {
    var id: HostPairing.ID? = nil
    let name: String
    let slots: RunnerSlots
    var publicVM: PublicRunnerStatus?

    var isDedicatedVM: Bool { publicVM != nil && publicVM?.details?.hosted != true }

    /// An older poll cannot replace a new session or a newer update from the same runner.
    @MainActor
    func withNativeCapacity(from poll: [RunnerMacStatus], managedBy macs: (any MacList)? = nil) -> Self {
        guard !isDedicatedVM, let sample = poll.first(where: { $0.id == id && !$0.isDedicatedVM }) else { return self }
        var latest = publicVM
        // Only a current settings report can confirm that the Mac has no hosted VM.
        if latest == nil, let id, let macs, macs.status(of: id) != .online || macs.settings(of: id)?.report == nil {
            latest = sample.publicVM
        }
        if id != nil && sample.slots.status == .unknown && sample.publicVM == nil {
            latest?.state = .offline
        }
        if let current = publicVM?.details?.hostSample.clock,
           let fresh = sample.publicVM, let next = fresh.details?.hostSample.clock,
           current.session == next.session, current.elapsed < next.elapsed {
            latest = fresh
        }
        var capacity = sample.slots
        if capacity.macFamily == nil { capacity.macFamily = slots.macFamily }
        return Self(id: id, name: name, slots: capacity, publicVM: latest)
    }
}

/// The runner list the coordinator displays and sends to clients.
struct ManagedMacsReport: Codable, Equatable, Sendable {
    struct Mac: Codable, Equatable, Identifiable, Sendable {
        let id: HostPairing.ID
        /// The Mac's identity across pairings. Earlier coordinators sent only the pairing ID.
        var hostID: UUID?
        let name: String
        let status: PairedMacs.Status
        /// The settings that the coordinator last read from the Mac.
        let settings: HostSettingsReport?
        let readAt: Date?
        /// Included when the CLI prints one Mac outside the full inventory.
        var publicVM: PublicRunnerStatus?
    }

    /// Names the coordinator process that counts `revision`, which starts again when the coordinator restarts.
    let session: UUID
    /// Orders one session's reports by when the coordinator made them. Answers can arrive in another order, and an answer to
    /// a read can be older than the answer to a change that was sent before it.
    let revision: Int
    var macs: [Mac]
    /// Native capacity and public VM status, starting with the coordinator.
    var runnerMacs: [RunnerMacStatus]
    let message: String?
    /// The runner that the coordinator removed last, if the coordinator could not tell it. An earlier coordinator reported this
    /// only in `message`.
    var unconfirmedRemoval: PairedMacs.UnconfirmedRemoval?
    /// Whether the coordinator can pair with another Mac. Managed runners cannot add other runners.
    let canAddMacs: Bool
    let waitingMacs: [WaitingMac]
    let discoveryMessage: String?
    /// The last pairing that the paired Mac reading this report started.
    let pairingAttempt: UUID?
    /// The code of `pairingAttempt`, for that client to compare and confirm.
    let codeConfirmation: PairedMacs.CodeConfirmation?
    /// Whether the coordinator is still pairing for `pairingAttempt`.
    let isPairing: Bool
    /// The Mac that `pairingAttempt` added.
    let pairedMac: ListedMac?
    /// Why `pairingAttempt` failed.
    let pairingError: String?
}

/// Handles client requests with the same operations the coordinator uses in its own window.
@MainActor
final class ManagedMacsRelay {
    /// How long the coordinator keeps listing waiting Macs after a paired Mac last asked. A client asks again while its
    /// sheet is open, and cannot always say that it closed.
    static let discoveryLifetime = Duration.seconds(10)

    private let session = UUID()
    private var revision = 0
    private var pairing: Task<Void, Never>?
    /// The last pairing that a paired Mac started, and that client. Only it reads, confirms, and cancels the pairing.
    private var pairingAttempt: (id: UUID, client: HostPairing.ID)?
    /// An attempt that its client cancelled before its request to start arrived on another connection.
    private var cancelledAttempt: UUID?
    private var pairedMac: ListedMac?
    private var pairingError: String?
    private var discovery: Task<Void, Never>?
    private var lastDiscoveryRequest = ContinuousClock.now

    /// What this coordinator tells `client` about its Macs now.
    func report(for client: HostPairing.ID, on host: HostSettingsModel) -> ManagedMacsReport {
        let macs = host.managedMacs
        revision += 1
        // A pairing from this coordinator's own Add Runner sheet, or from another Mac, shows its code there.
        let attempt = pairingAttempt?.client == client ? pairingAttempt?.id : nil
        let isPairing = attempt != nil && pairing != nil
        let pairingNotices = [macs.message].compactMap { $0 }
        let notices = pairingNotices + macs.settingsSyncErrors()
        return ManagedMacsReport(
            session: session, revision: revision,
            macs: macs.macs.map { mac in
                let settings = macs.settings(of: mac.id)
                return .init(
                    id: mac.id, hostID: mac.hostID, name: mac.name, status: macs.nativeStatus(of: mac.id),
                    settings: settings?.report, readAt: settings?.readAt
                )
            },
            runnerMacs: [RunnerMacStatus(name: host.management.name, slots: host.runnerSlots, publicVM: host.publicVM)] + macs.listedMacs.map { macs.runnerStatus(of: $0) },
            message: notices.isEmpty ? nil : notices.joined(separator: "\n"),
            unconfirmedRemoval: macs.unconfirmedRemoval,
            canAddMacs: host.canAddMacs, waitingMacs: macs.waitingMacs,
            discoveryMessage: macs.discoveryMessage, pairingAttempt: attempt,
            codeConfirmation: isPairing ? macs.codeConfirmation : nil, isPairing: isPairing,
            pairedMac: attempt != nil ? pairedMac : nil, pairingError: attempt != nil ? pairingError : nil
        )
    }

    func stopPairing(from client: UUID) {
        if pairingAttempt?.client == client { pairing?.cancel() }
    }

    private let commands = UUID()

    /// - Parameter requester: The authenticated client, or nil for the local settings service.
    /// - Returns: The reply, and whether a Mac saved an edited job limit or runner labels, so that this coordinator updates
    ///   its runners as it does after the change in its own pane for the Mac.
    func answer(
        _ request: ManagedMacsRequest, from requester: HostPairing.ID?, on host: HostSettingsModel
    ) async -> (reply: HostLinkReply, registrationsChanged: Bool) {
        let event: AuditEvent?
        switch request {
        case .setPaused(let paused, let mac):
            event = host.pauseEvent(paused, requester: requester, source: "service", mac: mac)
        case .setWorkloadPaused(let paused, let workload, let mac):
            event = host.pauseEvent(paused, workload: workload, requester: requester, source: "service", mac: mac)
        case .changePublic(.setPaused(let paused), let target, let mac), .changeHostedVM(.setPaused(let paused), let target, let mac):
            event = host.pauseEvent(paused, vm: target, requester: requester, source: "service", mac: mac)
        default: event = nil
        }
        var relayFailure: (any Error)?
        if let requester, host.management.client(requester) == nil {
            host.recordPause(event, succeeded: false)
            return (.refused("The paired Mac pairing changed."), false)
        }
        let client = requester ?? commands
        let macs = host.managedMacs

        /// Changes a Mac's settings. When the Mac does not confirm the change, the paired Mac shows what this coordinator's own
        /// pane for the Mac shows: the change may or may not have been applied.
        func relay(_ request: HostSettingsRequest, to mac: HostPairing.ID) async throws {
            do {
                _ = try await macs.relay(request, to: mac)
            } catch {
                relayFailure = error
                throw HostLinkError.refused(PairedMacSettings.changeFailure(error, on: macs.mac(mac)?.name ?? "The Mac"))
            }
        }

        func requireCanAddMacs() throws {
            guard host.canAddMacs else {
                throw HostLinkError.refused("\(HostPane.macName) is a managed runner and cannot add other runners.")
            }
        }

        var registrationsChanged = false
        do {
            if request.isChange {
                try host.requireConfigurationAdmission()
            }
            switch request {
            case .listRunners:
                async let peers = macs.readRunnerSlots()
                let own = RunnerMacStatus(name: host.management.name, slots: await host.readRunnerSlots())
                let slots = [own] + (await peers)
                var inventory = report(for: client, on: host)
                inventory.runnerMacs = inventory.runnerMacs.map { $0.withNativeCapacity(from: slots, managedBy: macs) }
                return (.macs(inventory), false)
            case .read(let refreshing):
                if let refreshing { await macs.refreshReport(refreshing) }
            case .configureRunner(let changes, let mac), .configureSharedRunner(let changes, let mac):
                try await relay(.configureRunner(changes), to: mac)
                // The paired Mac sends a limit only when it was edited. This coordinator's last read of the Mac may be older
                // than the limit that the edit replaced, so it does not decide whether the limit changed.
                registrationsChanged = changes.changesLimits
            case .saveStorage(let directory, let mac):
                try await relay(.saveStorage(directory: directory), to: mac)
            case .saveXcode(let developerDirectory, let mac):
                try await relay(.saveXcode(developerDirectory: developerDirectory), to: mac)
                registrationsChanged = true
            case .saveBuildService(let path, let mac):
                try await relay(.saveBuildService(path: path), to: mac)
            case .saveRunnerLabels(let labels, let mac):
                try await relay(.saveRunnerLabels(labels), to: mac)
                registrationsChanged = true
            case .prepareVM(let setup, let mac):
                try await relay(.prepareVM(setup), to: mac)
            case .changeHostedVM(let operation, let target, let mac):
                try await relay(.changeVM(operation, target: target), to: mac)
            case .changePublic(let operation, let target, let mac):
                guard let dedicated = macs.settings(of: mac), dedicated.publicVM?.target == target else {
                    if let field = HostSettingsRequest.changeVM(operation, target: target).auditedField {
                        host.recordChange("configuration." + field, "refused", mac: mac)
                    }
                    throw HostSettingsError("The VM runner changed. Refresh its settings and try again.")
                }
                if case .setPaused = operation {
                    try await dedicated.requestPublicChange(operation, target: target)
                } else {
                    try await macs.changePublic(operation, target: target, of: mac)
                }
            case .setPaused(let isPaused, let mac):
                try await relay(.setPaused(isPaused), to: mac)
            case .setWorkloadPaused(let isPaused, let workload, let mac):
                try await relay(.setWorkloadPaused(isPaused, workload: workload), to: mac)
            case .restartStoppingVMs(let mac):
                try await relay(.restartStoppingVMs, to: mac)
            case .restart(let mac):
                try await relay(.restart, to: mac)
            case .remove(let mac):
                await macs.remove(mac)
            case .discover:
                try requireCanAddMacs()
                lastDiscoveryRequest = .now
                discoverWhileAsked(on: macs)
            case .pair(let waitingMac, let attempt):
                try requireCanAddMacs()
                guard attempt != cancelledAttempt else { break }
                // This coordinator's own Add Runner sheet, or another Mac, may be pairing.
                guard pairing == nil, !macs.isPairing else { throw PairedMacs.alreadyPairing }
                pairingAttempt = (attempt, client)
                pairedMac = nil
                pairingError = nil
                pairing = Task {
                    do {
                        pairedMac = try await macs.pair(with: waitingMac)
                    } catch is CancellationError {
                    } catch {
                        pairingError = error.localizedDescription
                    }
                    pairing = nil
                }
            case .confirmCode(let attempt):
                guard pairingAttempt.map({ $0 == (attempt, client) }) == true, pairing != nil else { break }
                macs.confirmCode()
            case .cancelPairing(let attempt):
                guard pairingAttempt.map({ $0 == (attempt, client) }) == true else {
                    if pairingAttempt?.id != attempt { cancelledAttempt = attempt }
                    break
                }
                pairing?.cancel()
                await pairing?.value
            }
            host.recordRemotePause(event)
            return (.macs(report(for: client, on: host)), registrationsChanged)
        } catch {
            host.recordRemotePause(event, error: relayFailure ?? error)
            return (.refused(error.localizedDescription), false)
        }
    }

    func shutDown() async {
        let tasks = [pairing, discovery]
        for task in tasks { task?.cancel() }
        for task in tasks { await task?.value }
    }

    /// Looks for waiting Macs for every client that asks, alongside this coordinator's own Add Runner sheet.
    private func discoverWhileAsked(on macs: PairedMacs) {
        guard discovery == nil else { return }
        macs.discoverPairableMacs()
        discovery = Task {
            while lastDiscoveryRequest.duration(to: .now) < Self.discoveryLifetime {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
            discovery = nil
            macs.stopDiscoveringPairableMacs()
        }
    }
}
