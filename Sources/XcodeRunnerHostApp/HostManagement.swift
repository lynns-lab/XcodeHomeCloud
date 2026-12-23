import CryptoKit
import Foundation
import Network
import Observation
import SecretsManagerKit
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// This Mac's pairings with its manager and with the dashboards that show it, and the connections they
/// make.
@MainActor @Observable
final class HostManagement {
    /// How long this Mac waits to pair, in seconds.
    static let pairingDuration: TimeInterval = 300

    struct PairingWindow: Equatable {
        let id = UUID()
        /// What the Mac that pairs through this window may do.
        let role: PairingRole
        let expiresAt: Date
        /// The Mac asking to pair. One Mac can ask at a time.
        var request: PairingPrompt?
        /// The listening port, for connections that do not use Bonjour.
        var port: NWEndpoint.Port?
    }

    /// A wait for a Mac to pair that is over, and the pairing that it ended with.
    struct EndedPairing: Equatable {
        let window: UUID
        /// `nil` when no Mac paired: the wait's time ran out, or it was cancelled or its request refused.
        let paired: HostPairing.ID?
    }

    /// A Mac's request to pair, which the person allows after checking that both Macs show the same code.
    struct PairingPrompt: Equatable {
        /// The request's connection.
        let id: UUID
        let requesterName: String
        /// `nil` until the Macs exchange keys.
        var code: String?
        var isAllowed = false
    }

    /// What this Mac keeps about the Macs paired with it.
    struct Record: Codable {
        /// Identifies this Mac to the Macs that pair with it, across pairings.
        let hostID: UUID
        var manager: HostPairing?
        var dashboards: [HostPairing] = []
        var keyAdministrators: [UUID: Data]?
        var dashboardGrant: DashboardGrant?
        // A dedicated service can start and stop while the manager is unreachable.
        var nativeGeneration: UUID?
    }

    private let store: any SecretStore
    let name: String
    private let advertises: Bool
    private let listeningEndpoint: NWEndpoint?
    private let version: Int
    private(set) var hostID = UUID()
    private(set) var manager: HostPairing?
    private(set) var isStoppingManagement = false
    @ObservationIgnored private weak var dashboardClient: PairedMacs?
    private(set) var dashboardGrant: DashboardGrant?
    private var nativeGeneration: UUID?
    private var hasReadPairings = false
    private var hasStoredIdentity = false
    /// The Macs that show this Mac in their window. They change its settings and leave its runners to this Mac or
    /// its manager.
    private(set) var dashboards: [HostPairing] = []
    private var keyAdministrators: [UUID: Data] = [:] {
        didSet {
            guard hasReadPairings else { return }
            for id in Set(oldValue.keys).union(keyAdministrators.keys) where oldValue[id] != keyAdministrators[id] {
                settings?.recordKeyAccess(keyAdministrators[id] == nil ? "revokeAdministrator" : "grantAdministrator",
                                          "succeeded", dashboard: id)
            }
        }
    }

    func mayManageKeys(_ dashboard: HostPairing) -> Bool {
        guard let key = dashboard.key, !dashboard.needsPairing else { return false }
        return keyAdministrators[dashboard.id] == Data(SHA256.hash(data: key))
    }

    var availableKeyAdministrators: [HostPairing] {
        (dashboards + (settings?.managedMacs.runnerDashboards ?? [])).filter { !$0.needsPairing }
    }

    func requireKeyReapproval() throws -> (@MainActor @Sendable () throws -> Void)? {
        guard !keyAdministrators.isEmpty else { return nil }
        let previous = keyAdministrators
        var record = try recordForChange()
        record.keyAdministrators = nil
        try store.write(JSONEncoder().encode(record))
        keyAdministrators = [:]
        return { [self] in
            var outcome = "failed"
            defer { settings?.recordChange("keys.approvalRollback", outcome, restricted: true) }
            var current = try recordForChange()
            let candidates = availableKeyAdministrators
            let unchanged = previous.filter { id, digest in
                guard let key = candidates.first(where: { $0.id == id })?.key else { return false }
                return digest == Data(SHA256.hash(data: key))
            }
            let restored = unchanged.merging(keyAdministrators) { _, new in new }
            current.keyAdministrators = restored
            try store.write(JSONEncoder().encode(current))
            keyAdministrators = restored
            outcome = unchanged.count == previous.count ? "succeeded" : "partial"
        }
    }

    // Local UI only. A new pairing or runner dashboard grant has a different ID.
    func allowKeyAdministration(_ allow: Bool, for id: UUID) throws {
        var saved = false
        defer {
            if !saved {
                settings?.recordKeyAccess(allow ? "grantAdministrator" : "revokeAdministrator", "failed", dashboard: id)
            }
        }
        try restorePairingsIfNeeded()
        let candidates = availableKeyAdministrators
        guard manager == nil, let key = candidates.first(where: { $0.id == id })?.key else {
            throw HostSettingsError("Select a current dashboard on the manager.")
        }
        var record = try recordForChange()
        var approved = keyAdministrators.filter { id, _ in candidates.contains { $0.id == id && mayManageKeys($0) } }
        approved[id] = allow ? Data(SHA256.hash(data: key)) : nil
        record.keyAdministrators = approved
        try store.write(JSONEncoder().encode(record))
        keyAdministrators = approved
        saved = true
    }

    private(set) var pairingWindow: PairingWindow?
    /// How the last wait for a Mac to pair ended, for a command that follows the wait it started or confirmed.
    private(set) var endedPairing: EndedPairing?
    /// Each pairing's listening port, for connections that do not use Bonjour.
    private(set) var ports: [HostPairing.ID: NWEndpoint.Port] = [:]
    /// The paired Macs whose last request came from a version of the app that this Mac does not read. This Mac does
    /// not answer them.
    private(set) var versionMismatches: [HostPairing.ID: VersionMismatch] = [:]
    /// Why the last pairing window closed without pairing.
    var pairingMessage: String? { pairingOutcome?.message }
    private var pairingOutcome: (role: PairingRole, message: String)?
    private var pairingError: (role: PairingRole, message: String)?
    private var listeningErrors: [HostPairing.ID: String] = [:]

    func pairingMessage(for role: PairingRole) -> String? {
        guard pairingOutcome?.role == role, pairingMessage != pairingError?.message else { return nil }
        return pairingMessage
    }

    var errorMessage: String? { errorMessage(for: nil) }

    /// Commands ask for all errors. General shows each error in the section for that pairing.
    func errorMessage(for role: PairingRole?) -> String? {
        var errors: [String] = []
        if let pairingError, role == nil || role == pairingError.role { errors.append(pairingError.message) }
        errors += listeningErrors.compactMap { id, message in
            let listenerRole: PairingRole = id == manager?.id ? .manager : .dashboard
            return role == nil || role == listenerRole ? message : nil
        }.sorted()
        return errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    /// Answers the paired Macs' requests to read and change this Mac's settings and runners.
    @ObservationIgnored weak var settings: HostSettingsModel?
    /// Outlives a window that closed when the Macs paired, until the asking Mac gets the reply.
    private var pairingTask: (window: UUID, task: Task<Void, Never>)?
    private var decision: (request: UUID, continuation: CheckedContinuation<Void, any Error>)?
    private var listeners: [HostPairing.ID: Task<Void, Never>] = [:]

    /// The manager's listening port.
    var managementPort: NWEndpoint.Port? { manager.flatMap { ports[$0.id] } }

    /// - Parameters:
    ///   - advertises: Whether listeners register Bonjour services. Tests connect to the listening ports instead.
    ///   - version: The version of this Mac's messages.
    init(
        store: any SecretStore, name: String, advertises: Bool = true, version: Int = HostLink.version,
        listeningEndpoint: NWEndpoint? = nil
    ) {
        self.store = store
        self.name = name
        self.advertises = advertises
        self.listeningEndpoint = listeningEndpoint
        self.version = version
        do { try readPairings() }
        catch { pairingError = (.manager, "Could not read this Mac's pairing: \(error.localizedDescription)") }
    }

    private func readPairings() throws {
        let record = try store.read().map { try JSONDecoder().decode(Record.self, from: $0) }
        if let record { hostID = record.hostID }
        hasStoredIdentity = record != nil
        manager = record?.manager
        dashboardGrant = record?.dashboardGrant
        nativeGeneration = record?.nativeGeneration
        dashboards = record?.dashboards ?? []
        keyAdministrators = record?.keyAdministrators ?? [:]
        dashboardClient?.useGrant(grantedHost)
        hasReadPairings = true
        pairingError = nil
    }

    private func recordForChange() throws -> Record {
        if let data = try store.read() {
            let record = try JSONDecoder().decode(Record.self, from: data)
            guard record.hostID == hostID, record.manager == manager, record.dashboards == dashboards,
                  (record.keyAdministrators ?? [:]) == keyAdministrators,
                  record.dashboardGrant == dashboardGrant, record.nativeGeneration == nativeGeneration else {
                throw HostSettingsError("This Mac’s pairings changed. Reopen XcodeHomeRunner.")
            }
            return record
        }
        guard hasReadPairings, !hasStoredIdentity else { throw HostSettingsError("Cannot read this Mac’s pairings.") }
        return Record(hostID: hostID)
    }

    /// The dedicated service owns the installation lock before it touches the record or starts a guest.
    static func dedicatedManager(in store: any SecretStore) throws -> HostPairing {
        guard let data = try store.read() else { throw HostSettingsError("Pair this Mac with a manager first.") }
        var record = try JSONDecoder().decode(Record.self, from: data)
        guard let manager = record.manager else { throw HostSettingsError("Pair this Mac with a manager first.") }
        if record.dashboardGrant != nil {
            record.dashboardGrant = nil
            record.nativeGeneration = UUID()
            do { try store.write(JSONEncoder().encode(record)) }
            catch { throw HostSettingsError("Cannot start public VMs until dashboard access is cleared. \(error.localizedDescription)") }
        }
        return manager
    }

    func attachDashboard(_ client: PairedMacs) {
        dashboardClient = client
        client.dashboardJobs.localService = self
        client.useGrant(grantedHost)
    }

    var grantedHost: PairedMac? {
        guard let manager, !manager.needsPairing, let grant = dashboardGrant,
              grant.managementID == manager.id, grant.generation == nativeGeneration, grant.key.count == 32 else { return nil }
        return PairedMac(pairing: grant.pairing(named: manager.name), hostID: grant.managerID)
    }

    private func install(_ grant: DashboardGrant, from pairing: HostPairing) throws {
        guard !isStoppingManagement, manager == pairing, grant.managementID == pairing.id, grant.generation == nativeGeneration,
              grant.id != pairing.id, grant.key.count == 32, grant.key != pairing.key else {
            throw HostSettingsError("This grant does not belong to the current management pairing.")
        }
        if dashboardGrant == grant { return }
        var record = try recordForChange()
        record.dashboardGrant = grant
        try store.write(JSONEncoder().encode(record))
        dashboardGrant = grant
        dashboardClient?.useGrant(grantedHost)
    }

    /// A local submission uses the same identity after relaunch even on a manager that has never paired.
    func prepareLocalSubmission() throws {
        try restorePairingsIfNeeded()
        guard manager == nil else { throw HostSettingsError("Start a run on the manager.") }
        if !hasStoredIdentity {
            try store.insert(JSONEncoder().encode(Record(hostID: hostID)))
            hasStoredIdentity = true
        }
    }

    /// A submitter is identified by its listener, never by a field in a request.
    func dashboard(_ id: UUID) -> HostPairing? {
        if id == hostID, manager == nil, hasStoredIdentity {
            return HostPairing(id: hostID, name: name, key: nil)
        }
        if let paired = dashboards.first(where: { $0.id == id }) { return paired }
        guard manager == nil else { return nil }
        return settings?.managedMacs.runnerDashboards.first { $0.id == id }
    }

    /// Keychain may first become available after the service starts.
    func restorePairingsIfNeeded() throws {
        guard !hasReadPairings else { return }
        try readPairings()
        managementChanged()
        start()
    }

    /// Accepts the connections of the Macs paired with this Mac.
    private func managementChanged() {
        if settings?.auditDelivery != nil { settings?.bindAuditDestination() }
        dashboardClient?.useGrant(grantedHost)
        settings?.refreshJobOptions()
        settings?.github.managementChanged()
        updateGrantedListeners()
    }

    private var started = false
    private var grantedListeners: [UUID: HostPairing] = [:]

    func updateGrantedListeners() {
        guard started else { return }
        let current = manager == nil ? settings?.managedMacs.runnerDashboards ?? [] : []
        for (id, pairing) in grantedListeners where !current.contains(pairing) {
            if mayManageKeys(pairing) { settings?.recordKeyAccess("administratorUnavailable", "succeeded", dashboard: id) }
            stopListening(to: id)
            grantedListeners[id] = nil
            settings?.managedMacsRelay.stopPairing(from: id)
        }
        for pairing in current where listeners[pairing.id] == nil && pairing.id != hostID {
            grantedListeners[pairing.id] = pairing
            listen(to: pairing, as: .dashboard)
        }
    }

    func start() {
        started = true
        if let manager { listen(to: manager, as: .manager) }
        for dashboard in dashboards { listen(to: dashboard, as: .dashboard) }
        updateGrantedListeners()
    }

    private func nativeSettings(_ settings: HostSettingsModel) async -> HostLinkReply {
        let answer = await settings.answer(.read)
        guard case .settings(let report) = answer else { return answer }
        return .nativeSettings(report, hostID: hostID, generation: nativeGeneration, installed: dashboardGrant?.id)
    }

    private func accepts(_ pairing: HostPairing, as role: PairingRole) -> Bool {
        guard listeners[pairing.id] != nil else { return false }
        switch role {
        case .manager: return manager == pairing && !isStoppingManagement
        case .dashboard: return dashboard(pairing.id) == pairing
        }
    }

    private func listen(to pairing: HostPairing, as role: PairingRole) {
        guard listeners[pairing.id] == nil else { return }
        guard !pairing.needsPairing else {
            listeningErrors[pairing.id] = "Disconnect \(pairing.name) and pair again to accept connections."
            return
        }
        let txtRecord = NWTXTRecord([HostLink.pairingKeyName: pairing.id.uuidString, HostLink.versionKeyName: String(version)])
        // This Mac advertises one service for each pairing, and a service name has to be its only one of that type.
        let serviceName = role == .manager ? name : pairing.id.uuidString
        listeners[pairing.id] = Task {
            await HostLink.maintainService(onFailure: { error in
                showListeningFailure(error, for: pairing)
            }) {
                try await HostLink.listen(
                    key: pairing.symmetricKey, identity: pairing.id.uuidString, version: version,
                    advertising: advertises ? .bonjour(name: serviceName, type: HostLink.managementService, txtRecord: txtRecord) : nil,
                    localEndpoint: listeningEndpoint,
                    ready: { port in self.listenerIsReady(port, for: pairing.id) },
                    waiting: { error in self.showListeningFailure(error, for: pairing) },
                    connected: { version in await self.connected(pairing.id, version: version) }
                ) { request, reply, next in
                    guard await self.accepts(pairing, as: role) else { throw HostLinkError.rejected }
                    switch request {
                    case .installDashboardGrant(let grant):
                        guard role == .manager else { return try await reply(.refused("Only the manager can grant dashboard access.")) }
                        do { try await self.install(grant, from: pairing) }
                        catch { return try await reply(.refused(error.localizedDescription)) }
                        try await reply(.completed)
                    case .simulatorRuntimes(let request, let mac):
                        guard let settings = await self.settings, mac == nil || role == .dashboard else {
                            try await reply(.refused("This Mac cannot manage runtimes on the requested runner."))
                            return
                        }
                        try await reply(settings.answerRuntimes(request, mac: mac))
                    case .activity(let mac, let clock):
                        guard let settings = await self.settings else {
                            try await reply(.refused("\(self.name) cannot share its activity."))
                            return
                        }
                        if let mac {
                            guard role == .dashboard else {
                                try await reply(.refused("You need dashboard access to view the runners on \(self.name)."))
                                return
                            }
                            let answer: HostLinkReply
                            do { answer = .activity(try await settings.managedMacs.readActivity(of: mac, after: clock)) }
                            catch { answer = .refused(error.localizedDescription) }
                            try await reply(answer)
                        } else {
                            try await reply(.activity(await settings.resourceHistory.samples(after: clock)))
                        }
                    case .nativeReport, .nativeReady, .nativePrepared, .nativeFinished, .publicRepositories, .publicVMReady, .runnerReceived, .publicVMFinished, .publicRunnerReport, .fetchPackage, .packageData, .packageEnd, .compilerCache, .signingJob, .signingFrame:
                        try await reply(.refused("Use the manager’s package service."))
                    case .deliverAudit(let batch):
                        guard role == .dashboard, let settings = await self.settings else { throw HostLinkError.rejected }
                        try await settings.receiveActionsAudit(batch, from: pairing)
                        try await reply(.completed)
                    case .runnerSlots:
                        guard let settings = await self.settings else {
                            try await reply(.refused("\(self.name) cannot report runner slots."))
                            return
                        }
                        let slots = await settings.readRunnerSlots()
                        try await reply(.runnerSlots(slots, publicVM: await settings.publicVM))
                    case .syncJobOptions(let options):
                        guard role == .manager, let settings = await self.settings else {
                            try await reply(.refused("Only the manager can supply job defaults."))
                            return
                        }
                        do {
                            try await settings.applyJobOptions(options, from: pairing.id)
                            try await reply(.settings(await HostSettingsReport(settings)))
                        } catch { try await reply(.refused(error.localizedDescription)) }
                    case .applySettings(let request, let operation):
                        guard role == .manager, let settings = await self.settings, request.isChange else {
                            return try await reply(.refused("Only the manager can forward an edit."))
                        }
                        if case .saveJobOptions = request { return try await reply(.refused("Edit job defaults on the manager.")) }
                        try await AuditOperation.$current.withValue(.init(id: operation, requester: pairing.id, requesterName: pairing.name)) {
                            let answer = await settings.answer(request, requester: pairing.id)
                            let status = if case .refused = answer { "refused" } else { "acknowledged" }
                            await settings.queueAcknowledgment(operation, outcome: status, to: pairing)
                            let delivery: Result<Void, any Error>
                            do { try await reply(answer); delivery = .success(()) } catch { delivery = .failure(error) }
                            await settings.finish(request, answeredWith: answer, registersRunners: false)
                            try delivery.get()
                        }
                    case .settings(let request):
                        guard let settings = await self.settings else {
                            try await reply(.refused("\(self.name) cannot share its settings."))
                            return
                        }
                        if case .saveJobOptions = request, role != .dashboard {
                            try await reply(.refused("Edit job defaults on the manager."))
                            return
                        }
                        if role == .manager, case .read = request {
                            try await reply(self.nativeSettings(settings))
                            return
                        }
                        try await AuditOperation.$current.withValue(.init(requester: pairing.id, requesterName: pairing.name)) {
                            let answer = await settings.answer(request, requester: pairing.id)
                            // The change is saved, so what follows it does not depend on the reply arriving.
                            let delivery: Result<Void, any Error>
                            do { delivery = .success(try await reply(answer)) } catch { delivery = .failure(error) }
                            if request.isChange { await settings.recordDelivery(delivery) }
                            // The manager updates GitHub registrations after changing a runner’s limit or labels.
                            // For dashboard requests, this Mac handles the update as it would for a local edit.
                            await settings.finish(request, answeredWith: answer, registersRunners: role == .dashboard)
                            try delivery.get()
                        }
                    case .github(let request):
                        // A manager registers this Mac's runners from its own sign-in and selection.
                        guard role == .dashboard, let github = await self.settings?.github else {
                            try await reply(.refused(role == .dashboard
                                ? "\(self.name) cannot share its GitHub settings."
                                : "\(self.name) shares its GitHub settings only with a dashboard."))
                            return
                        }
                        try await AuditOperation.$current.withValue(.init(requester: pairing.id, requesterName: pairing.name)) {
                            let answer = await github.answer(request)
                            // The selection is saved, so registering its runners does not depend on the reply arriving.
                            let delivery: Result<Void, any Error>
                            do { delivery = .success(try await reply(answer)) } catch { delivery = .failure(error) }
                            if request.updatesRunnerRegistrations { await self.settings?.recordDelivery(delivery) }
                            if request.updatesRunnerRegistrations, case .github = answer { await github.synchronizeSavedSelection() }
                            try delivery.get()
                        }
                    case .macs(let request):
                        // The manager relays dashboard requests to its runners.
                        guard role == .dashboard, let settings = await self.settings else {
                            try await reply(.refused(role == .dashboard
                                ? "\(self.name) cannot share its runner list."
                                : "You need dashboard access to view the runners on \(self.name)."))
                            return
                        }
                        try await AuditOperation.$current.withValue(.init(requester: pairing.id, requesterName: pairing.name)) {
                            let answer = await settings.managedMacsRelay.answer(request, from: pairing.id, on: settings)
                            // The limit is saved, so registering runners for it does not depend on the reply arriving.
                            let delivery: Result<Void, any Error>
                            do { delivery = .success(try await reply(answer.reply)) } catch { delivery = .failure(error) }
                            if request.isChange { await settings.recordDelivery(delivery) }
                            if answer.registrationsChanged { await settings.github.synchronize() }
                            try delivery.get()
                        }
                    case .actions(let repository, let attempt):
                        guard role == .dashboard, let settings = await self.settings else {
                            try await reply(.refused("You need dashboard access to view GitHub Actions."))
                            return
                        }
                        try await reply(settings.github.actions(in: repository, attempt: attempt))
                    case .actionSummary(let repository, let attempt, let refresh):
                        guard role == .dashboard, let settings = await self.settings else {
                            try await reply(.refused("You need dashboard access to view GitHub Actions."))
                            return
                        }
                        try await withThrowingTaskGroup(of: Void.self) { group in
                            group.addTask {
                                let summary = await settings.github.actionSummary(in: repository, attempt: attempt, refresh: refresh == true)
                                try Task.checkCancellation()
                                try await reply(summary)
                            }
                            group.addTask {
                                _ = try await next()
                                throw HostLinkError.unexpectedReply
                            }
                            // Send the reply before cancelling the read, which closes this connection.
                            defer { group.cancelAll() }
                            _ = try await group.next()
                        }
                    case .archiveChunk:
                        try await reply(.refused("Start an archive first."))
                    case .buildArchive(let job):
                        guard role == .manager, let settings = await self.settings, await settings.management.manager?.id == pairing.id else {
                            try await reply(.refused("Only the manager can schedule an archive."))
                            return
                        }
                        try await settings.acceptArchive(job, next: next, reply: reply)
                    case .releaseKeys:
                        try await reply(.refused("Update XcodeHomeRunner to manage keys on this manager."))
                    case .keyRequest(let id, let request):
                        guard role == .dashboard, let settings = await self.settings else { return try await reply(.refused("Dashboard required.")) }
                        try await reply(settings.keyJobs.reply(id, request: request, dashboard: pairing.id, on: settings))
                    case .cancelPreparation(let id):
                        guard role == .dashboard, let settings = await self.settings else { return try await reply(.refused("Dashboard required.")) }
                        try await reply(settings.keyJobs.cancelPreparation(id, dashboard: pairing.id, on: settings))
                    case .cancelKeyJob(let id):
                        guard role == .dashboard, let settings = await self.settings else { return try await reply(.refused("Dashboard required.")) }
                        do {
                            try await settings.keyJobs.cancel(id, from: pairing.id)
                            try await reply(.runs(settings.runReport(for: pairing.id)))
                        } catch { try await reply(.refused(error.localizedDescription)) }
                    case .repositoryEntries(let request):
                        guard role == .dashboard, let settings = await self.settings else {
                            try await reply(.refused("You need dashboard access to edit repository settings."))
                            return
                        }
                        let answer: HostLinkReply
                        do { answer = .repositoryEntries(try await settings.repositoryEntries(request, from: pairing.id)) }
                        catch { answer = .refused(error.localizedDescription) }
                        try await reply(answer)
                    case .distribution(let request):
                        guard role == .dashboard, let settings = await self.settings, await settings.management.manager == nil else {
                            try await reply(.refused("You need dashboard access to the manager to request distribution."))
                            return
                        }
                        let answer: HostLinkReply
                        do {
                            switch request {
                            case .list, .output, .cancel:
                                answer = .distribution(try await settings.distribution.answer(request, from: pairing.id, settings: settings))
                            default: answer = .refused("Update XcodeHomeRunner before requesting distribution.")
                            }
                        }
                        catch { answer = .refused(error.localizedDescription) }
                        try await reply(answer)
                    case .audit(let request):
                        guard role == .dashboard, let settings = await self.settings else {
                            return try await reply(.refused("Only a dashboard can query the manager’s audit log."))
                        }
                        try await reply(settings.answerAudit(request, from: pairing.id))
                    case .runs:
                        guard role == .dashboard, let settings = await self.settings else {
                            try await reply(.refused("You need dashboard access to read run history."))
                            return
                        }
                        try await reply(.runs(settings.runReport(for: pairing.id)))
                    case .runners(let request):
                        guard role == .manager, let github = await self.settings?.github else {
                            try await reply(.refused(role == .manager
                                ? "\(self.name) cannot share its runners."
                                : "\(self.name) changes its runners only for its manager."))
                            return
                        }
                        try await reply(await github.answer(request))
                    case .operation(.monitorSubmission(let id, let token)):
                        guard let settings = await self.settings else {
                            try await reply(.refused("This Mac cannot hold an execution request."))
                            return
                        }
                        try await settings.operations.holdSubmission(id, from: pairing.id, token: token, next: next, reply: reply)
                    case .operation(.start(let operation)):
                        guard operation.repositoryEnvironment == nil, case .xcode(let build) = operation.command, role == .dashboard, let settings = await self.settings else {
                            try await reply(.refused("\(self.name) runs builds only for a dashboard."))
                            return
                        }
                        guard await !settings.isPaused else {
                            try await reply(.refused("\(self.name) is paused and takes no new jobs."))
                            return
                        }
                        if let reason = await settings.macOSTestUnavailableReason(for: build) {
                            try await reply(.refused(reason))
                            return
                        }
                        let cacheRepositoryID = await settings.github.compilationCacheRepositoryID(for: operation.githubRepository)
                        let run = HostRun(operation: operation, dashboard: pairing)
                        let history = await settings.operations.history
                        let send = await history.tracking(run, reply: reply)
                        do {
                            try await settings.operations.run(operation, for: pairing.id, workload: build.workload,
                                                              jobStorage: settings.jobStorage(for: build.workload, command: operation.command),
                                                              cacheRepositoryID: cacheRepositoryID, next: next, reply: send)
                            await history.interrupt(run.id)
                        } catch HostAvailability.unavailable(let reason) {
                            try await send(.refused(reason))
                        } catch {
                            await history.interrupt(run.id)
                            throw error
                        }
                    case .operation(.workflow(let operation, let dispatch)):
                        guard case .workflow = operation.command, role == (dispatch ? .dashboard : .manager),
                              let settings = await self.settings else {
                            try await reply(.refused("This pairing cannot start that workflow."))
                            return
                        }
                        if dispatch { try await reply(.operation(.dispatching)) }
                        try await settings.dispatch(operation, from: pairing.id, includingManagedMacs: dispatch,
                                                    allowRuntimeDownload: false, next: next, reply: reply)
                    case .operation(.dispatch(let operation, let allowDownload)), .operation(.startIfAvailable(let operation, let allowDownload)):
                        let dispatch: Bool
                        if case .operation(.dispatch) = request { dispatch = true } else { dispatch = false }
                        guard case .xcode = operation.command, role == (dispatch ? .dashboard : .manager),
                              let settings = await self.settings else {
                            try await reply(.refused("\(self.name) cannot accept this operation from this pairing."))
                            return
                        }
                        if dispatch { try await reply(.operation(.dispatching)) }
                        try await settings.dispatch(
                            operation, from: pairing.id, includingManagedMacs: dispatch, allowRuntimeDownload: allowDownload,
                            next: next, reply: reply
                        )
                    case .operation:
                        // These follow a start that this Mac took, on its connection.
                        try await reply(.refused("\(self.name) has no operation that this message belongs to."))
                    case .unpair:
                        if role == .dashboard, await !self.dashboards.contains(pairing) {
                            return try await AuditOperation.$current.withValue(.init(requester: pairing.id, requesterName: pairing.name)) {
                                try await self.revokeGrant(authenticatedBy: pairing, reply: reply)
                            }
                        }
                        // Replying after the pairing is removed keeps the other Mac from forgetting a Mac that still
                        // accepts it.
                        let removal = await AuditOperation.$current.withValue(.init(requester: pairing.id, requesterName: pairing.name)) {
                            await self.forget(pairing.id)
                        }
                        if case .failure(let error) = removal {
                            try await reply(.refused("\(self.name) could not remove the pairing: \(error.localizedDescription)"))
                            return
                        }
                        // The pairing is already removed, so a lost reply does not keep it.
                        try? await reply(.unpaired)
                        await self.stopListening(to: pairing.id)
                    }
                }
            }
        }
    }

    private func revokeGrant(
        authenticatedBy pairing: HostPairing, reply: @Sendable (HostLinkReply) async throws -> Void
    ) async throws {
        guard let settings, grantedListeners[pairing.id] == pairing else { throw HostLinkError.rejected }
        // Stop accepting requests now, but keep the connection long enough to acknowledge the save.
        let listener = listeners.removeValue(forKey: pairing.id)
        defer { listener?.cancel() }
        do { try settings.managedMacs.revokeGrant(authenticatedBy: pairing) }
        catch { return try await reply(.refused(error.localizedDescription)) }
        try await reply(.unpaired)
    }

    func shutDown() async {
        started = false
        let auditDelivery = settings?.auditDelivery
        settings?.auditDelivery = nil
        auditDelivery?.cancel()
        grantedListeners = [:]
        let tasks = [pairingTask?.task].compactMap { $0 } + listeners.values
        cancelPairing()
        pairingTask = nil
        listeners = [:]
        ports = [:]
        listeningErrors = [:]
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
        await auditDelivery?.value
    }

    /// Waits for a manager to ask to pair.
    func allowManagement() { allow(.manager) }

    /// Waits for a dashboard to ask to pair.
    func allowDashboard() { allow(.dashboard) }

    private func allow(_ role: PairingRole) {
        do { try waitToPair(as: role) }
        catch { pairingOutcome = (role, error.localizedDescription) }
    }

    func waitToPair(as role: PairingRole) throws(HostSettingsError) {
        guard pairingWindow == nil else {
            throw HostSettingsError("\(HostPane.macName) already waits for a Mac to pair. Cancel that wait first.")
        }
        do { try restorePairingsIfNeeded() }
        catch { throw HostSettingsError("Could not read this Mac's pairing: \(error.localizedDescription)") }
        if role == .manager, let manager {
            throw HostSettingsError("\(HostPane.macName) is managed by \(manager.name). Stop that management first.")
        }
        // A window that closed when the Macs paired or the person refused may still be sending its last reply.
        pairingTask?.task.cancel()
        let window = PairingWindow(role: role, expiresAt: .now.addingTimeInterval(Self.pairingDuration))
        pairingWindow = window
        pairingOutcome = nil
        let txtRecord = NWTXTRecord([HostLink.roleKeyName: role.rawValue, HostLink.versionKeyName: String(version)])
        let task = Task {
            do {
                try await withThrowingTaskGroup { group in
                    group.addTask {
                        try await HostLink.acceptPairing(
                            name: self.name, hostID: self.hostID, role: role, version: self.version,
                            advertising: self.advertises
                                ? .bonjour(name: self.name, type: HostLink.pairingService, txtRecord: txtRecord) : nil,
                            ready: { port in await self.pairingListenerIsReady(port, window: window.id) },
                            begin: { request, requesterName in
                                try await self.takeRequest(request, from: requesterName, window: window.id)
                            },
                            allow: { request, code in try await self.askToAllow(request, code: code) },
                            save: { pairing in try await self.pair(with: pairing, window: window.id) },
                            ended: { request in await self.pairingRequestEnded(request, window: window.id) }
                        )
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(Self.pairingDuration))
                        await self.closePairingWindow(
                            window.id, message: role == .manager ? "No manager paired in time." : "No dashboard paired in time."
                        )
                    }
                    try await group.next()
                }
            } catch is CancellationError {
            } catch {
                closePairingWindow(window.id, message: "Could not wait for pairing: \(error.localizedDescription)")
            }
        }
        pairingTask = (window.id, task)
    }

    func cancelPairing() {
        guard let window = pairingWindow else { return }
        closePairingWindow(window.id, message: nil)
    }

    /// Allows the Mac that asks to pair, after the person checks that both Macs show the same code.
    func allowPairing() {
        guard var request = pairingWindow?.request, request.code != nil, !request.isAllowed else { return }
        request.isAllowed = true
        pairingWindow?.request = request
        decide(request.id, .success(()))
    }

    /// Refuses the Mac that asks to pair and stops waiting, because an unexpected request can come from someone else
    /// on the network.
    func refusePairing() {
        guard let window = pairingWindow, let request = window.request else { return }
        // The listener stops once the asking Mac gets the refusal.
        pairingWindow = nil
        endedPairing = EndedPairing(window: window.id, paired: nil)
        let message = window.role == .manager
            ? "You did not allow \(request.requesterName) to manage this Mac."
            : "You did not allow \(request.requesterName) to show this Mac."
        pairingOutcome = (window.role, message)
        settings?.recordChange("pairing.decision", "refused", operation: request.id)
        decide(request.id, .failure(PairingRefusal("\(name) did not allow the pairing.")))
    }

    var stopManagementConsequence: String {
        let pairing = "This Mac will become a manager. Its current manager won’t be able to reconnect until you pair the Macs again."
        let submitted = dashboardClient?.dashboardJobs.activeJobs.filter { $0.id.dashboard == dashboardGrant?.id } ?? []
        var work = settings?.workFromManager(excluding: submitted.map(\.id.submission)) ?? InterruptedWork()
        work.runs += submitted.count(where: \.canStop)
        work.transfers += submitted.count { $0.stage == .receiving && $0.task?.isCancelled == false }
        return [work.message(), pairing].compactMap { $0 }.joined(separator: " ")
    }

    private var hasRunnerDashboards: Bool {
        manager == nil && settings?.managedMacs.runnerDashboards.isEmpty == false
    }

    func removalConsequence(of dashboard: HostPairing) -> String {
        var work = InterruptedWork()
        if let settings {
            for run in settings.operations.history.unfinishedRuns where run.id.dashboard == dashboard.id {
                work.include(run)
            }
            work.archives = settings.distribution.preparingArchiveCount(for: dashboard.id)
            if settings.distribution.pendingUploadDashboard == dashboard.id { work.uploads = 1 }
        }
        let pairing = if hasRunnerDashboards {
            "This dashboard pairing will stop working. Pair the Macs again to show this Mac on \(dashboard.name). If \(dashboard.name) is also a runner managed by this Mac, it can still show this group until you remove the runner."
        } else {
            "\(dashboard.name) can no longer connect to this Mac. To show this Mac there again, pair the Macs again."
        }
        return [work.message(), pairing].compactMap { $0 }.joined(separator: " ")
    }

    /// Forgets the manager. It can no longer connect until the Macs pair again.
    func stopManagement() async {
        guard let manager, !isStoppingManagement else { return }
        isStoppingManagement = true
        defer { isStoppingManagement = false }
        var notice: String?
        if let grant = grantedHost, let dashboardClient {
            do { try await dashboardClient.unpair(grant) }
            catch {
                notice = "Couldn’t confirm the end of dashboard access on \(manager.name). Remove this runner there. \(error.localizedDescription)"
            }
        }
        guard self.manager == manager, case .success = forget(manager.id) else { return }
        stopListening(to: manager.id)
        pairingOutcome = notice.map { (.manager, $0) }
    }

    /// Forgets a dashboard. It can no longer connect until the Macs pair again.
    func removeDashboard(_ id: HostPairing.ID) {
        guard dashboards.contains(where: { $0.id == id }), case .success = forget(id) else { return }
        stopListening(to: id)
    }

    /// Takes one request at a time, because each request lets the asking Mac try for a matching code.
    private func takeRequest(_ request: UUID, from requesterName: String, window: UUID) throws {
        guard pairingWindow?.id == window else { throw PairingRefusal("\(name) is no longer waiting to pair.") }
        guard pairingWindow?.request == nil else { throw PairingRefusal("\(name) is confirming another pairing.") }
        pairingWindow?.request = PairingPrompt(id: request, requesterName: requesterName)
        settings?.recordChange("pairing.requested", "requested", operation: request)
    }

    private func askToAllow(_ request: UUID, code: String) async throws {
        guard pairingWindow?.request?.id == request else { throw PairingRefusal("\(name) is no longer waiting to pair.") }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                decision = (request, continuation)
                pairingWindow?.request?.code = code
            }
        } onCancel: {
            Task { @MainActor in self.decide(request, .failure(CancellationError())) }
        }
    }

    private func decide(_ request: UUID, _ result: Result<Void, any Error>) {
        guard let decision, decision.request == request else { return }
        self.decision = nil
        switch result {
        case .success: settings?.recordChange("pairing.approved", operation: request)
        case .failure: break
        }
        decision.continuation.resume(with: result)
    }

    /// Keeps a pairing that the person allowed and the asking Mac confirmed.
    private func pair(with pairing: HostPairing, window: UUID) throws {
        // Closing the window here lets only one Mac pair through it.
        guard let open = pairingWindow, open.id == window else { throw PairingRefusal("\(name) is no longer waiting to pair.") }
        guard pairing.id != hostID, pairing.id != manager?.id, dashboard(pairing.id) == nil else {
            throw PairingRefusal("This pairing ID is already in use.")
        }
        var record = try recordForChange()
        // The pairings that this one replaces. A Mac has one manager. A dashboard pairs only while it keeps no
        // pairing, so its earlier one here is one that it removed without reaching this Mac, and whose key it deleted.
        let replaced: [HostPairing]
        switch open.role {
        case .manager:
            replaced = [manager].compactMap { $0 }
            record.manager = pairing
            record.dashboardGrant = nil
            record.nativeGeneration = nil
        case .dashboard:
            replaced = pairing.dashboardID.map { id in dashboards.filter { $0.dashboardID == id } } ?? []
            record.dashboards.removeAll { replaced.contains($0) }
            record.dashboards.append(pairing)
            for old in replaced { record.keyAdministrators?[old.id] = nil }
            record.keyAdministrators?[pairing.id] = nil
        }
        do {
            try store.write(JSONEncoder().encode(record))
            hasStoredIdentity = true
        } catch {
            pairingError = (open.role, "Could not save the pairing: \(error.localizedDescription)")
            throw PairingRefusal("\(name) could not save the pairing.")
        }
        settings?.recordChange("pairing.saved", details: ["pairingID": pairing.id.uuidString, "role": open.role.rawValue],
                               operation: open.request?.id)
        pairingWindow = nil
        endedPairing = EndedPairing(window: window, paired: pairing.id)
        for previous in replaced { stopListening(to: previous.id) }
        manager = record.manager
        dashboardGrant = record.dashboardGrant
        nativeGeneration = record.nativeGeneration
        dashboards = record.dashboards
        keyAdministrators = record.keyAdministrators ?? [:]
        if open.role == .manager { managementChanged() }
        listen(to: pairing, as: open.role)
    }

    private func pairingRequestEnded(_ request: UUID, window: UUID) {
        decide(request, .failure(CancellationError()))
        if let prompt = pairingWindow?.request, prompt.id == request {
            // Another request could try for a matching code again, so pairing stops instead.
            closePairingWindow(window, message: "Pairing stopped because \(prompt.requesterName) did not finish pairing.")
        } else if pairingWindow == nil, pairingTask?.window == window {
            // The window closed when the Macs paired or the person refused, and the asking Mac now has the reply.
            pairingTask?.task.cancel()
            pairingTask = nil
        }
    }

    private func forget(_ id: HostPairing.ID) -> Result<Void, any Error> {
        var record: Record
        do {
            record = try recordForChange()
            if record.manager?.id == id {
                record.manager = nil
                record.dashboardGrant = nil
                record.nativeGeneration = nil
            }
            record.dashboards.removeAll { $0.id == id }
            record.keyAdministrators?[id] = nil
            guard record.manager != manager || record.dashboards != dashboards else { return .success(()) }
            try store.write(JSONEncoder().encode(record))
            hasStoredIdentity = true
        } catch {
            pairingError = (id == manager?.id ? .manager : .dashboard, "Could not remove the pairing: \(error.localizedDescription)")
            return .failure(error)
        }
        settings?.recordChange("pairing.removed", details: ["pairingID": id.uuidString])
        let managerChanged = manager?.id != record.manager?.id
        manager = record.manager
        dashboardGrant = record.dashboardGrant
        nativeGeneration = record.nativeGeneration
        dashboards = record.dashboards
        keyAdministrators = record.keyAdministrators ?? [:]
        if managerChanged { managementChanged() }
        pairingError = nil
        return .success(())
    }

    private func stopListening(to id: HostPairing.ID) {
        listeners.removeValue(forKey: id)?.cancel()
        ports[id] = nil
        listeningErrors[id] = nil
        versionMismatches[id] = nil
    }

    /// Records whether a paired Mac's request came from a version of the app that this Mac reads.
    private func connected(_ id: HostPairing.ID, version: Int) {
        guard listeners[id] != nil else { return }
        versionMismatches[id] = VersionMismatch(theirs: version, own: self.version)
    }

    private func closePairingWindow(_ window: UUID, message: String?) {
        guard pairingTask?.window == window else { return }
        pairingTask?.task.cancel()
        pairingTask = nil
        guard let open = pairingWindow, open.id == window else { return }
        if let prompt = open.request {
            settings?.recordChange("pairing.incomplete", prompt.isAllowed ? "failed" : "cancelled",
                                   operation: prompt.id, reason: "confirmationIncomplete")
        }
        pairingWindow = nil
        endedPairing = EndedPairing(window: window, paired: nil)
        pairingOutcome = message.map { (open.role, $0) }
    }

    private func pairingListenerIsReady(_ port: NWEndpoint.Port, window: UUID) {
        guard pairingWindow?.id == window else { return }
        pairingWindow?.port = port
    }

    private func listenerIsReady(_ port: NWEndpoint.Port, for id: HostPairing.ID) {
        guard listeners[id] != nil else { return }
        ports[id] = port
        listeningErrors[id] = nil
    }

    private func showListeningFailure(_ error: any Error, for pairing: HostPairing) {
        guard listeners[pairing.id] != nil else { return }
        ports[pairing.id] = nil
        listeningErrors[pairing.id] = "Could not accept connections from \(pairing.name): \(error.localizedDescription)"
    }
}
