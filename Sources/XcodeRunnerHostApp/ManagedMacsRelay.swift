import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerKit

/// Reads or changes the Macs that a host manages, for a dashboard. The host answers with those Macs afterwards. The
/// dashboard has no pairing with them, so each request reaches them through the host's own pairing.
enum ManagedMacsRequest: Codable, Sendable {
    /// - Parameter refreshing: A Mac whose settings the host reads again first, because the dashboard shows its pane.
    case read(refreshing: HostPairing.ID?)
    case listRunners
    case changePublic(PublicRunnerChange.Operation, target: PublicRunnerChange.Target, mac: HostPairing.ID)
    case prepareVM(VMSetupRequest, mac: HostPairing.ID)
    case changeHostedVM(PublicRunnerChange.Operation, target: PublicRunnerChange.Target, mac: HostPairing.ID)
    case configurePool(HostExecutionPool.ConfigurationUpdate, mac: HostPairing.ID)
    case configureRunner(HostExecutionPool.ConfigurationUpdate, mac: HostPairing.ID)
    static func limits(_ update: HostExecutionPool.ConfigurationUpdate, mac: HostPairing.ID) -> Self {
        update.vmCount == nil ? .configurePool(update, mac: mac) : .configureRunner(update, mac: mac)
    }
    case saveStorage(directory: String, mac: HostPairing.ID)
    case saveXcode(developerDirectory: String?, mac: HostPairing.ID)
    case saveBuildService(path: String?, mac: HostPairing.ID)
    case saveRunnerLabels([String], mac: HostPairing.ID)
    case setPaused(Bool, mac: HostPairing.ID)
    case restart(mac: HostPairing.ID)
    case restartStoppingVMs(mac: HostPairing.ID)
    /// Ends the pairing between the host and a Mac.
    case remove(mac: HostPairing.ID)
    /// Lists the Macs that wait to pair with the host. The host keeps looking while dashboards keep asking.
    case discover
    /// Starts pairing the host with a waiting Mac. Later reads carry the code to confirm, and the result.
    ///
    /// - Parameter attempt: Names this pairing, so that the dashboard reads and cancels only its own.
    case pair(waitingMac: WaitingMac.ID, attempt: UUID)
    /// Confirms that the Mac being paired as `attempt` shows the same code as the report.
    case confirmCode(attempt: UUID)
    /// Stops the pairing that the dashboard started as `attempt`, if the host is still pairing for it.
    case cancelPairing(attempt: UUID)
}

/// A Mac's reported capacity for a new Xcode job. A job's Xcode and destination are checked at dispatch.
struct RunnerSlots: Codable, Equatable, Sendable {
    struct Workload: Codable, Equatable, Sendable, Identifiable {
        let id: String
        let limit: Int
        let active: Int
        let waiting: Int

        var name: String {
            switch RunnerWorkload(rawValue: id) {
            case .simulator: "Simulator"
            case .macOS: "macOS"
            case .checks: "Short checks"
            case nil: id
            }
        }

        var summary: String { Self.summary(limit: limit, active: active, waiting: waiting) }

        static func summary(limit: Int, active: Int, waiting: Int) -> String {
            let capacity = limit == 0 ? "Disabled" : "\(active) of \(limit) in use"
            let running = limit == 0 && active > 0 ? " · \(active) running" : ""
            return "\(capacity)\(running) · \(waiting) waiting"
        }
    }
    private(set) var workloads: [Workload]?

    var activity: String {
        guard state == "available" || state == "busy" else { return summary }
        if let waiting, waiting > 0 { return "\(active ?? 0) running · \(waiting) waiting" }
        if let active, active > 0 { return "\(active) running" }
        if limit == 0 { return "Disabled" }
        if workloads?.first(where: { $0.id == RunnerWorkload.macOS.rawValue })?.limit == 0 { return "macOS disabled" }
        return summary
    }

    var summary: String {
        switch state {
        case "available":
            if let available { return "\(available) free" }
        case "busy":
            if limit == 0 { return "Disabled" }
        case "unavailable", "unknown":
            if let reason { return reason }
        default: break
        }
        return state.capitalized
    }
    let state: String
    let available: Int?
    let limit: Int?
    let active: Int?
    let waiting: Int?
    let reason: String?

    init(state: String, available: Int? = 0, limit: Int? = nil, active: Int? = nil, waiting: Int? = nil, reason: String? = nil) {
        self.state = state
        self.available = available
        self.limit = limit
        self.active = active
        self.waiting = waiting
        self.reason = reason
    }

    init(pool: HostExecutionPool.Status?, additional: [RunnerWorkload: HostExecutionPool.Status] = [:], poolError: String?, storageError: String?) {
        let workloads = pool.map { [$0] + Array(additional.values) }
        let limit = workloads?.reduce(0) { $0 + $1.configuration.maximumConcurrentJobs }
        let active = workloads?.reduce(0) { $0 + $1.activeJobCount }
        let waiting = workloads?.reduce(0) { $0 + $1.waitingJobCount }
        if let storageError {
            self.init(state: "unavailable", limit: limit, active: active, waiting: waiting, reason: storageError)
        } else if let workloads {
            let free = workloads.reduce(0) { count, status in
                count + max(0, max(0, status.configuration.maximumConcurrentJobs - status.activeJobCount) - status.waitingJobCount)
            }
            self.init(state: free > 0 ? "available" : "busy", available: free, limit: limit, active: active, waiting: waiting)
        } else {
            self.init(state: "unknown", available: nil, reason: poolError ?? "No pool status.")
        }
        if let pool, !additional.isEmpty {
            self.workloads = RunnerWorkload.allCases.compactMap { kind in
                guard let status = kind == .simulator ? pool : additional[kind] else { return nil }
                return Workload(id: kind.rawValue, limit: status.configuration.maximumConcurrentJobs,
                                active: status.activeJobCount, waiting: status.waitingJobCount)
            }
        }
    }

    @MainActor func forHost(_ host: HostSettingsModel) -> Self {
        if host.isPaused || host.hostState != .running || host.activeStorageDirectory == nil {
            let reason = host.isPaused ? nil : (host.storageError ?? host.hostState.rawValue)
            var report = Self(state: host.isPaused ? "paused" : "unavailable", limit: limit, active: active,
                              waiting: waiting, reason: reason)
            report.workloads = workloads
            return report
        }
        return self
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

/// A dedicated public service reports over its pairing. It has no native job slots or editable host settings.
struct PublicRunnerStatus: Codable, Equatable, Sendable {
    static let label = "xcode-runnerkit-public"
    static let supportedVMCounts = 1...2

    // Older dashboards require a numeric target on every Mac. Zero is reserved for a pool,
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
        let guest: Guest?
        var hostSample: RunnerMetricSample
        var isPaused: Bool?
        var receipt: PublicRunnerChange.Receipt?
        var storage: Storage?
        var vmCount: Int?
        var slots: [Slot]?
        var repositories: [Repository]?
        var supportsNativeCheck: Bool?
        /// Older VM-only agents never shared a Mac with a native service.
        var hosted: Bool?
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
        return details?.slots?.filter { $0.state == .waitingForJob }.count ?? 0
    }

    var availability: String {
        guard let count = details?.vmCount, state != .offline, count > 0 else { return state.rawValue }
        return "\(readyCount) of \(count) ready · \(state.rawValue)"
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
}

extension RunnerServiceState {
    static let preparingVM = Self(rawValue: "Preparing VM")
    static let waitingForMemory = Self(rawValue: "Waiting for memory")
    static let waitingForJob = Self(rawValue: "Waiting for a job")
    static let startingJob = Self(rawValue: "Starting job")
    static let offline = Self(rawValue: "Offline")
}

struct RunnerMacStatus: Codable, Equatable, Identifiable, Sendable {
    var id: HostPairing.ID? = nil
    let name: String
    let slots: RunnerSlots
    var publicVM: PublicRunnerStatus?

    var isDedicatedVM: Bool { publicVM != nil && publicVM?.details?.hosted != true }

    /// An older poll cannot replace a new session or a newer update from the same worker.
    func withNativeCapacity(from poll: [RunnerMacStatus]) -> Self {
        guard !isDedicatedVM, let sample = poll.first(where: { $0.id == id && !$0.isDedicatedVM }) else { return self }
        var latest = publicVM
        if id != nil && sample.slots.state == "unknown" && sample.publicVM == nil {
            latest?.state = .offline
        }
        if let current = publicVM?.details?.hostSample.clock, publicVM?.state != .offline,
           let fresh = sample.publicVM, let next = fresh.details?.hostSample.clock,
           current.session == next.session, current.elapsed < next.elapsed {
            latest = fresh
        }
        return Self(id: id, name: name, slots: sample.slots, publicVM: latest)
    }
}

/// The Macs that a host manages, as its own window lists them and as it sends them to a dashboard.
struct ManagedMacsReport: Codable, Equatable, Sendable {
    struct Mac: Codable, Equatable, Identifiable, Sendable {
        let id: HostPairing.ID
        let name: String
        let status: PairedMacs.Status
        /// The settings that the host last read from the Mac.
        let settings: HostSettingsReport?
        let readAt: Date?
        /// Included when the CLI prints one Mac outside the full inventory.
        var publicVM: PublicRunnerStatus?
    }

    /// Names the host process that counts `revision`, which starts again when the host restarts.
    let session: UUID
    /// Orders one session's reports by when the host made them. Answers can arrive in another order, and an answer to
    /// a read can be older than the answer to a change that was sent before it.
    let revision: Int
    let macs: [Mac]
    /// Native capacity and public VM status, starting with the host. Older hosts only reported their pairings.
    var runnerMacs: [RunnerMacStatus]?
    let message: String?
    /// Whether the host can pair with another Mac. A host that another Mac manages cannot.
    let canAddMacs: Bool
    let waitingMacs: [WaitingMac]
    let discoveryMessage: String?
    /// The last pairing that the dashboard reading this report started.
    let pairingAttempt: UUID?
    /// The code of `pairingAttempt`, for that dashboard to compare and confirm.
    let codeConfirmation: PairedMacs.CodeConfirmation?
    /// Whether the host is still pairing for `pairingAttempt`.
    let isPairing: Bool
    /// The Mac that `pairingAttempt` added.
    let pairedMac: ListedMac?
    /// Why `pairingAttempt` failed.
    let pairingError: String?
}

/// Answers a dashboard's requests about the Macs that this host manages, with the operations of this host's own window.
@MainActor
final class ManagedMacsRelay {
    /// How long the host keeps listing waiting Macs after a dashboard last asked. A dashboard asks again while its
    /// sheet is open, and cannot always say that it closed.
    static let discoveryLifetime = Duration.seconds(10)

    private let session = UUID()
    private var revision = 0
    private var pairing: Task<Void, Never>?
    /// The last pairing that a dashboard started, and that dashboard. Only it reads, confirms, and cancels the pairing.
    private var pairingAttempt: (id: UUID, dashboard: HostPairing.ID)?
    /// An attempt that its dashboard cancelled before its request to start arrived on another connection.
    private var cancelledAttempt: UUID?
    private var pairedMac: ListedMac?
    private var pairingError: String?
    private var discovery: Task<Void, Never>?
    private var lastDiscoveryRequest = ContinuousClock.now

    /// What this host tells `dashboard` about its Macs now.
    func report(for dashboard: HostPairing.ID, on host: HostSettingsModel) -> ManagedMacsReport {
        let macs = host.managedMacs
        revision += 1
        // A pairing from this host's own Add Mac sheet, or from another dashboard, shows its code there.
        let attempt = pairingAttempt?.dashboard == dashboard ? pairingAttempt?.id : nil
        let isPairing = attempt != nil && pairing != nil
        let pairingNotices = [macs.message].compactMap { $0 }
        let notices = pairingNotices + macs.settingsSyncErrors()
        return ManagedMacsReport(
            session: session, revision: revision,
            macs: macs.macs.map { mac in
                let settings = macs.settings(of: mac.id)
                return .init(
                    id: mac.id, name: mac.name, status: macs.nativeStatus(of: mac.id), settings: settings?.report, readAt: settings?.readAt
                )
            },
            runnerMacs: [RunnerMacStatus(name: host.management.name, slots: host.runnerSlots, publicVM: host.publicVM)] + macs.listedMacs.map { macs.runnerStatus(of: $0) },
            message: notices.isEmpty ? nil : notices.joined(separator: "\n"),
            canAddMacs: host.canAddMacs, waitingMacs: macs.waitingMacs,
            discoveryMessage: macs.discoveryMessage, pairingAttempt: attempt,
            codeConfirmation: isPairing ? macs.codeConfirmation : nil, isPairing: isPairing,
            pairedMac: attempt != nil ? pairedMac : nil, pairingError: attempt != nil ? pairingError : nil
        )
    }

    /// - Parameter dashboard: The pairing of the dashboard that sent the request.
    /// - Returns: The reply, and whether a Mac saved an edited job limit or runner labels, so that this host updates
    ///   its runners as it does after the change in its own pane for the Mac.
    func answer(
        _ request: ManagedMacsRequest, from dashboard: HostPairing.ID, on host: HostSettingsModel
    ) async -> (reply: HostLinkReply, registrationsChanged: Bool) {
        let macs = host.managedMacs

        /// Changes a Mac's settings. When the Mac does not confirm the change, the dashboard shows what this host's own
        /// pane for the Mac shows: the change may or may not have been applied.
        func relay(_ request: HostSettingsRequest, to mac: HostPairing.ID) async throws {
            do {
                _ = try await macs.relay(request, to: mac)
            } catch {
                throw HostLinkError.refused(PairedMacSettings.changeFailure(error, on: macs.mac(mac)?.name ?? "The Mac"))
            }
        }

        func requireCanAddMacs() throws {
            guard host.canAddMacs else {
                throw HostLinkError.refused("\(HostPane.macName) is managed by another Mac, so it cannot add Macs.")
            }
        }

        var registrationsChanged = false
        do {
            switch request {
            case .listRunners:
                async let peers = macs.readRunnerSlots()
                let own = RunnerMacStatus(name: host.management.name, slots: await host.readRunnerSlots())
                let slots = [own] + (await peers)
                var inventory = report(for: dashboard, on: host)
                inventory.runnerMacs = inventory.runnerMacs?.map { $0.withNativeCapacity(from: slots) }
                return (.macs(inventory), false)
            case .read(let refreshing):
                if let refreshing { await macs.refresh(refreshing) }
            case .configurePool(let changes, let mac), .configureRunner(let changes, let mac):
                try await relay(.limits(changes), to: mac)
                // The dashboard sends a limit only when it was edited. This host's last read of the Mac may be older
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
                // Older dashboards send dedicated-agent commands for whole-Mac pauses and storage moves.
                guard let dedicated = macs.settings(of: mac), dedicated.publicVM?.target == target else {
                    throw HostSettingsError("Update XcodeHomeRunner before changing a Mac with hosted VMs.")
                }
                try await dedicated.requestPublicChange(operation, target: target)
            case .setPaused(let isPaused, let mac):
                try await relay(.setPaused(isPaused), to: mac)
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
                // This host's own Add Mac sheet, or another dashboard, may be pairing.
                guard pairing == nil, !macs.isPairing else { throw PairedMacs.alreadyPairing }
                pairingAttempt = (attempt, dashboard)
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
                guard pairingAttempt.map({ $0 == (attempt, dashboard) }) == true, pairing != nil else { break }
                macs.confirmCode()
            case .cancelPairing(let attempt):
                guard pairingAttempt.map({ $0 == (attempt, dashboard) }) == true else {
                    if pairingAttempt?.id != attempt { cancelledAttempt = attempt }
                    break
                }
                pairing?.cancel()
                await pairing?.value
            }
            return (.macs(report(for: dashboard, on: host)), registrationsChanged)
        } catch {
            return (.refused(error.localizedDescription), false)
        }
    }

    func shutDown() async {
        let tasks = [pairing, discovery]
        for task in tasks { task?.cancel() }
        for task in tasks { await task?.value }
    }

    /// Looks for waiting Macs for every dashboard that asks, alongside this host's own Add Mac sheet.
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
