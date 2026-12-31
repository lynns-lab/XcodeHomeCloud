import Foundation
import Observation
import XcodeRunnerKit

/// A client reads and changes runner settings through its coordinator without pairing with each runner.
@MainActor @Observable
final class RelayedMacs: MacList {
    /// How often the coordinator is asked while it lists waiting Macs or pairs with one.
    static let pairingInterval = Duration.milliseconds(500)

    // The paired Mac’s pairings own this list and discard it when the coordinator is removed.
    @ObservationIgnored private weak var hosts: PairedMacs?
    private let host: HostPairing.ID
    private var report: ManagedMacsReport?
    var session: UUID? { report?.session }
    var runnerMacs: [RunnerMacStatus]? { report?.runnerMacs }
    private var settings: [HostPairing.ID: PairedMacSettings] = [:]
    private var refreshError: String?
    private var discoveryError: String?
    private var discovering: Task<Void, Never>?
    /// The pairing that this Mac started on the coordinator. The coordinator pairs for one client at a time.
    private var pairingAttempt: UUID?
    /// The coordinator's session and revision of the report that is shown.
    private var shown: (session: UUID, revision: Int)?

    init(hosts: PairedMacs, host: HostPairing.ID) {
        self.hosts = hosts
        self.host = host
    }

    /// The paired Mac uses the same runner panes as the coordinator.
    let role = PairingRole.coordinator
    var pairedWith: MacReference { MacReference(name: hostName) }
    var relayIsOnline: Bool { hosts?.status(of: host) == .online }
    var listedMacs: [ListedMac] {
        var macs = report?.macs.map { ListedMac(id: $0.id, name: $0.name) } ?? []
        if let service = hosts?.clientJobs.localService, let id = localRunner(service),
           !macs.contains(where: { $0.id == id }) {
            macs.append(ListedMac(id: id, name: service.name))
        }
        return macs
    }

    /// A grant binds the coordinator to this pairing even before the first inventory reply.
    /// Older client pairings alone can only establish membership through that reply.
    func localRunner(_ service: HostManagement) -> UUID? {
        guard let id = service.coordinator?.id else { return nil }
        if let grant = service.grantedHost {
            guard hosts?.mac(host)?.hostID == grant.hostID else { return nil }
        } else if report?.macs.contains(where: { $0.id == id }) != true { return nil }
        if let reported = report?.macs.first(where: { $0.id == id })?.hostID, reported != service.hostID { return nil }
        return id
    }

    private var removalReport: String?
    var paneMessage: String? { refreshError ?? reportMessage }
    private var reportMessage: String? {
        guard let removalReport, let message = report?.message, message.hasPrefix(removalReport) else { return report?.message }
        let rest = message.dropFirst(removalReport.count).drop(while: { $0 == "\n" })
        return rest.isEmpty ? nil : String(rest)
    }
    /// Whether the coordinator can pair with another Mac. Managed runners cannot add other runners.
    var canAddMacs: Bool { report?.canAddMacs == true }
    var waitingMacs: [WaitingMac] { report?.waitingMacs ?? [] }
    var hasDiscoveryTask: Bool { discovering != nil }
    var discoveryMessage: String? { discoveryError ?? report?.discoveryMessage }
    /// The code of the pairing that this Mac started. Another client's pairing shows its code there.
    var codeConfirmation: PairedMacs.CodeConfirmation? {
        guard let pairingAttempt, report?.pairingAttempt == pairingAttempt else { return nil }
        return report?.codeConfirmation
    }

    func nativeStatus(of id: HostPairing.ID) -> PairedMacs.Status { report?.macs.first { $0.id == id }?.status ?? .notFound }
    func settings(of id: HostPairing.ID) -> PairedMacSettings? { settings[id] }

    func runtimes(_ request: SimulatorRuntimeRequest, on id: HostPairing.ID) async throws -> SimulatorRuntimeReply {
        guard let hosts else { throw CancellationError() }
        return try await hosts.runtimes(request, on: id, through: host)
    }

    func readActivity(of id: HostPairing.ID, after clock: RunnerMetricSample.SampleClock?) async throws -> [RunnerMetricSample] {
        guard let hosts else { throw CancellationError() }
        return try await hosts.readActivity(of: id, through: host, after: clock)
    }

    /// Shows what the coordinator answered, unless a report that the coordinator made later is already shown. Answers can arrive in
    /// another order, and the earlier one can list a Mac that was removed since, or settings from before a change.
    func show(_ report: ManagedMacsReport) {
        if let shown, shown.session == report.session, report.revision <= shown.revision { return }
        shown = (report.session, report.revision)
        refreshError = nil
        var next: [HostPairing.ID: PairedMacSettings] = [:]
        for mac in report.macs {
            let settings = settings[mac.id] ?? PairedMacSettings()
            next[mac.id] = settings
            if let read = mac.settings, let readAt = mac.readAt {
                // A change that is still being sent shows the settings that it saved.
                if settings.publicVM != nil { settings.show(publicVM: nil) }
                if !settings.isChanging { settings.show(read, readAt: readAt) }
            } else {
                settings.show(publicVM: report.runnerMacs.first { $0.id == mac.id && $0.isDedicatedVM }?.publicVM)
            }
            if let hostID = mac.hostID { hosts?.clearRemovalNotices(for: hostID) }
        }
        settings = next
        self.report = report
    }

    func refresh(_ id: HostPairing.ID) async {
        do { try await request(.read(refreshing: id)) }
        catch {
            if !Task.isCancelled { refreshError = error.localizedDescription }
        }
    }

    @discardableResult
    func applyPoolConfiguration(of id: HostPairing.ID) async -> Bool {
        guard let settings = settings[id], let mac = listedMacs.first(where: { $0.id == id }) else { return false }
        return await settings.applyPoolConfiguration(on: mac.name) { changes in
            try await self.change(.configureRunner(changes, mac: id), of: id)
        }
    }

    func saveStorageDirectory(of id: HostPairing.ID) async {
        guard let settings = settings[id], let mac = listedMacs.first(where: { $0.id == id }) else { return }
        await settings.saveStorageDirectory(on: mac.name) { directory in
            try await self.change(.saveStorage(directory: directory, mac: id), of: id)
        }
    }

    func saveXcodeSelection(of id: HostPairing.ID) async {
        guard let settings = settings[id], let mac = listedMacs.first(where: { $0.id == id }) else { return }
        await settings.saveXcodeSelection(on: mac.name) { developerDirectory in
            try await self.change(.saveXcode(developerDirectory: developerDirectory, mac: id), of: id)
        }
    }

    func saveBuildService(of id: HostPairing.ID) async {
        guard let settings = settings[id], let mac = listedMacs.first(where: { $0.id == id }) else { return }
        await settings.saveBuildService(on: mac.name) { path in
            try await self.change(.saveBuildService(path: path, mac: id), of: id)
        }
    }

    @discardableResult
    func saveRunnerLabels(of id: HostPairing.ID) async -> Bool {
        guard let settings = settings[id], let mac = listedMacs.first(where: { $0.id == id }) else { return false }
        return await settings.saveRunnerLabels(on: mac.name) { labels in
            try await self.change(.saveRunnerLabels(labels, mac: id), of: id)
        }
    }

    func setPaused(_ isPaused: Bool, of id: HostPairing.ID) async {
        guard let settings = settings[id], let mac = listedMacs.first(where: { $0.id == id }) else { return }
        await settings.setPaused(isPaused, on: mac.name) { isPaused in
            settings.show(try await self.change(.setPaused(isPaused, mac: id), of: id))
        }
    }

    func setWorkloadPaused(_ isPaused: Bool, workload: RunnerWorkload, of id: HostPairing.ID) async {
        guard let settings = settings[id], let mac = listedMacs.first(where: { $0.id == id }) else { return }
        await settings.setPaused(isPaused, workload: workload, on: mac.name) { value in
            settings.show(try await self.change(.setWorkloadPaused(value, workload: workload, mac: id), of: id))
        }
    }

    func prepareVM(_ setup: VMSetupRequest, on id: HostPairing.ID) async throws {
        try await request(.prepareVM(setup, mac: id))
    }

    func changePublic(_ operation: PublicRunnerChange.Operation, target: PublicRunnerChange.Target, of id: HostPairing.ID) async throws {
        if settings[id]?.report?.publicVM?.target == target {
            try await request(.changeHostedVM(operation, target: target, mac: id))
        } else {
            try await request(.changePublic(operation, target: target, mac: id))
        }
    }

    func restart(_ id: HostPairing.ID) async {
        guard let settings = settings[id], let mac = listedMacs.first(where: { $0.id == id }) else { return }
        let request: ManagedMacsRequest = (settings.report?.activeVMJobs ?? 0) > 0 ? .restartStoppingVMs(mac: id) : .restart(mac: id)
        await settings.restart(on: mac.name) { try await self.change(request, of: id) }
    }

    func removalImpact(of mac: ListedMac) async -> String? {
        guard let hosts else { return nil }
        let warning = await hosts.checkRuns(on: host, beforeRemoving: mac)
        let work = hosts.settings(of: host)?.lastRuns.work(on: mac)
        return work?.message(on: mac.name, uncertain: true) ?? warning
    }

    func remove(_ id: HostPairing.ID) async {
        let runner = report?.macs.first { $0.id == id }
        let response: ManagedMacsReport
        do {
            response = try await request(.remove(mac: id))
        } catch {
            settings[id]?.removalError = PairedMacSettings.changeFailure(error, on: pairedWith.subject)
            return
        }
        guard let runner else { return }
        if response.macs.contains(where: { $0.id == id }) {
            // The coordinator sends the removal outcome before any unrelated settings errors.
            removalReport = response.message?.components(separatedBy: "\n").first
            settings[id]?.removalError = removalReport ?? "Could not remove \(runner.name)."
            return
        }
        guard let removal = response.unconfirmedRemoval, removal.mac == id else { return }
        removalReport = removal.report
        hosts?.showRemovalNotice(for: .runner(hostID: runner.hostID), named: runner.name)
    }

    func discoverPairableMacs() {
        guard discovering == nil else { return }
        discoveryError = nil
        discovering = Task {
            // The coordinator lists the Macs that it finds, and stops looking once it is no longer asked.
            while true {
                do {
                    try await request(.discover)
                    discoveryError = nil
                } catch is CancellationError {
                    if !Task.isCancelled { discovering = nil }
                    return
                } catch {
                    discoveryError = PairedMacSettings.changeFailure(error, on: hostName ?? "The coordinator")
                }
                do { try await Task.sleep(for: Self.pairingInterval) } catch { return }
            }
        }
    }

    func stopDiscoveringPairableMacs() {
        discovering?.cancel()
        discovering = nil
        discoveryError = nil
    }

    /// Has the coordinator pair with a waiting Mac. The coordinator pairs while the person confirms the code on the paired Mac and
    /// allows the pairing on the Mac.
    func pair(with id: WaitingMac.ID, access: MacAccess = .developer) async throws -> ListedMac {
        guard access == .developer else { throw HostLinkError.rejected }
        guard let hosts else { throw CancellationError() }
        let attempt = UUID()
        pairingAttempt = attempt
        defer { if pairingAttempt == attempt { pairingAttempt = nil } }
        do {
            try await request(.pair(waitingMac: id, attempt: attempt))
            while true {
                try await Task.sleep(for: Self.pairingInterval)
                let report = try await request(.read(refreshing: nil))
                // Another client's pairing replaces this one's result once this one ended.
                guard report.pairingAttempt == attempt else { throw HostLinkError.unexpectedReply }
                if let mac = report.pairedMac { return mac }
                if let error = report.pairingError { throw HostLinkError.refused(error) }
                guard report.isPairing else { throw HostLinkError.unexpectedReply }
            }
        } catch {
            // The coordinator may still be pairing for this attempt, with no client left to show the code: this sheet was
            // cancelled, or a request to the coordinator failed. The task that ends here may be cancelled, so another one
            // tells the coordinator.
            Task {
                if let report = try? await hosts.requestManagedMacs(.cancelPairing(attempt: attempt), from: host) {
                    show(report)
                }
            }
            throw error
        }
    }

    func confirmCode() async throws {
        guard let pairingAttempt else { return }
        try await request(.confirmCode(attempt: pairingAttempt))
    }

    private var hostName: String? { hosts?.mac(host)?.name }

    /// Sends a request and shows what the coordinator answered.
    @discardableResult
    private func request(_ request: ManagedMacsRequest) async throws -> ManagedMacsReport {
        guard let hosts else { throw CancellationError() }
        let report = try await hosts.requestManagedMacs(request, from: host)
        show(report)
        return report
    }

    /// Sends a change to one Mac's settings and returns the settings that the Mac answered the coordinator with.
    private func change(_ change: ManagedMacsRequest, of id: HostPairing.ID) async throws -> HostSettingsReport {
        guard let settings = try await request(change).macs.first(where: { $0.id == id })?.settings else {
            throw HostLinkError.unexpectedReply
        }
        return settings
    }
}
