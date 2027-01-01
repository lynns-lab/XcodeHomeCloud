import CryptoKit
import DistributionKit
import Foundation
import Network
import Observation
import SecretsManagerKit
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// This Mac's pairings with its coordinator and with the paired Macs that show it, and the connections they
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
        let access: MacAccess
        /// `nil` until the Macs exchange keys.
        var code: String?
        var isAllowed = false
    }

    /// What this Mac keeps about the Macs paired with it.
    struct Record: Codable {
        private enum CodingKeys: String, CodingKey {
            case hostID, nativeGeneration, administrators
            case coordinator = "manager"
            case clients = "dashboards"
            case clientGrant = "dashboardGrant"
        }
        /// Identifies this Mac to the Macs that pair with it, across pairings.
        let hostID: UUID
        var coordinator: HostPairing?
        var clients: [HostPairing] = []
        var administrators: [UUID: Data]?
        var clientGrant: ClientGrant?
        // A dedicated service can start and stop while the coordinator is unreachable.
        var nativeGeneration: UUID?
    }

    private let store: any SecretStore
    let name: String
    private let advertises: Bool
    private let listeningEndpoint: NWEndpoint?
    private let version: Int
    private(set) var hostID = UUID()
    private(set) var coordinator: HostPairing?
    private(set) var isStoppingManagement = false
    @ObservationIgnored private weak var clientPairing: PairedMacs?
    private(set) var clientGrant: ClientGrant?
    private var nativeGeneration: UUID?
    private var hasReadPairings = false
    private var hasStoredIdentity = false
    /// The Macs that show this Mac in their window. They change its settings and leave its runners to this Mac or
    /// its coordinator.
    private(set) var clients: [HostPairing] = []
    private var administrators: [UUID: Data] = [:] {
        didSet {
            guard hasReadPairings else { return }
            for id in Set(oldValue.keys).union(administrators.keys) where oldValue[id] != administrators[id] {
                if administrators[id] == nil { settings?.managedMacsRelay.stopPairing(from: id) }
                settings?.recordKeyAccess(administrators[id] == nil ? "revokeAdministrator" : "grantAdministrator",
                                          "succeeded", client: id)
            }
        }
    }

    func isAdmin(_ client: HostPairing) -> Bool {
        guard let key = client.key, !client.needsPairing else { return false }
        return administrators[client.id] == Data(SHA256.hash(data: key))
    }

    var pairedMacsForAccess: [HostPairing] {
        (clients + (settings?.managedMacs.runnerClients ?? [])).filter { !$0.needsPairing }
    }

    func resetAdminAccess() throws -> (@MainActor @Sendable () throws -> Void)? {
        guard !administrators.isEmpty else { return nil }
        let previous = administrators
        var record = try recordForChange()
        record.administrators = nil
        try store.write(JSONEncoder().encode(record))
        administrators = [:]
        return { [self] in
            var outcome = "failed"
            defer { settings?.recordChange("keys.approvalRollback", outcome, restricted: true) }
            var current = try recordForChange()
            let candidates = pairedMacsForAccess
            let unchanged = previous.filter { id, digest in
                guard let key = candidates.first(where: { $0.id == id })?.key else { return false }
                return digest == Data(SHA256.hash(data: key))
            }
            let restored = unchanged.merging(administrators) { _, new in new }
            current.administrators = restored
            try store.write(JSONEncoder().encode(current))
            administrators = restored
            outcome = unchanged.count == previous.count ? "succeeded" : "partial"
        }
    }

    func access(_ request: AccessRequest, from requester: HostPairing? = nil) throws -> AccessReport {
        try restorePairingsIfNeeded()
        guard coordinator == nil else { throw HostSettingsError("Manage access on the coordinator.") }
        if let requester, client(requester.id) != requester { throw HostLinkError.rejected }
        let admin = requester.map(isAdmin) ?? true
        if case .set(let id, let access) = request {
            var context = AuditOperation.current ?? AuditOperation()
            context.requester = requester?.id
            context.requesterName = requester?.name
            try AuditOperation.$current.withValue(context) {
                guard admin, id != requester?.id else {
                    settings?.recordKeyAccess(access == .admin ? "grantAdministrator" : "revokeAdministrator", "refused", client: id)
                    throw HostSettingsError("Only an Admin can change another Mac’s access.")
                }
                try setAdmin(access == .admin, for: id)
            }
        }
        return accessReport(admin: admin)
    }

    func accessReport(admin: Bool) -> AccessReport {
        let macs = pairedMacsForAccess.map {
            AccessReport.Mac(id: $0.id, name: $0.name, access: isAdmin($0) ? .admin : .developer,
                             runnerID: settings?.managedMacs.runnerID(for: $0.id))
        }
        return AccessReport(access: admin ? .admin : .developer, macs: macs)
    }

    func accessReply(_ request: AccessRequest, from requester: HostPairing? = nil) -> HostLinkReply {
        do { return .access(try access(request, from: requester)) }
        catch { return .refused(error.localizedDescription) }
    }

    func setAdmin(_ allow: Bool, for id: UUID) throws {
        var saved = false
        defer {
            if !saved {
                settings?.recordKeyAccess(allow ? "grantAdministrator" : "revokeAdministrator", "failed", client: id)
            }
        }
        try restorePairingsIfNeeded()
        let candidates = pairedMacsForAccess
        guard coordinator == nil, let key = candidates.first(where: { $0.id == id })?.key else {
            throw HostSettingsError("Select a Mac paired with this coordinator.")
        }
        var record = try recordForChange()
        var approved = administrators.filter { id, _ in candidates.contains { $0.id == id && isAdmin($0) } }
        approved[id] = allow ? Data(SHA256.hash(data: key)) : nil
        record.administrators = approved
        try store.write(JSONEncoder().encode(record))
        administrators = approved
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
            let listenerRole: PairingRole = id == coordinator?.id ? .coordinator : .client
            return role == nil || role == listenerRole ? message : nil
        }.sorted()
        return errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    /// Answers the paired Macs' requests to read and change this Mac's settings and runners.
    @ObservationIgnored weak var settings: HostSettingsModel?
    /// Outlives a window that closed when the Macs paired, until the asking Mac gets the reply.
    private var pairingTask: (window: UUID, task: Task<Void, Never>)?
    private var incomingPairingRequests: Set<UUID> = []
    var pairingWorkForUpdate: Int { incomingPairingRequests.count + (clientPairing?.pairingWorkForUpdate ?? 0) + (isStoppingManagement ? 1 : 0) }
    private var decision: (request: UUID, continuation: CheckedContinuation<Void, any Error>)?
    private var listeners: [HostPairing.ID: Task<Void, Never>] = [:]

    /// The coordinator's listening port.
    var managementPort: NWEndpoint.Port? { coordinator.flatMap { ports[$0.id] } }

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
        catch { pairingError = (.coordinator, "Could not read this Mac's pairing: \(error.localizedDescription)") }
    }

    private func readPairings() throws {
        let record = try store.read().map { try JSONDecoder().decode(Record.self, from: $0) }
        if let record { hostID = record.hostID }
        hasStoredIdentity = record != nil
        coordinator = record?.coordinator
        clientGrant = record?.clientGrant
        nativeGeneration = record?.nativeGeneration
        clients = record?.clients ?? []
        administrators = record?.administrators ?? [:]
        clientPairing?.useGrant(grantedHost)
        hasReadPairings = true
        pairingError = nil
    }

    private func recordForChange() throws -> Record {
        if let data = try store.read() {
            let record = try JSONDecoder().decode(Record.self, from: data)
            guard record.hostID == hostID, record.coordinator == coordinator, record.clients == clients,
                  (record.administrators ?? [:]) == administrators,
                  record.clientGrant == clientGrant, record.nativeGeneration == nativeGeneration else {
                throw HostSettingsError("This Mac’s pairings changed. Reopen XcodeHomeRunner.")
            }
            return record
        }
        guard hasReadPairings, !hasStoredIdentity else { throw HostSettingsError("Cannot read this Mac’s pairings.") }
        return Record(hostID: hostID)
    }

    /// The dedicated service owns the installation lock before it touches the record or starts a guest.
    static func dedicatedCoordinator(in store: any SecretStore) throws -> HostPairing {
        guard let data = try store.read() else { throw HostSettingsError("Pair this Mac with a coordinator first.") }
        var record = try JSONDecoder().decode(Record.self, from: data)
        guard let coordinator = record.coordinator else { throw HostSettingsError("Pair this Mac with a coordinator first.") }
        if record.clientGrant != nil {
            record.clientGrant = nil
            record.nativeGeneration = UUID()
            do { try store.write(JSONEncoder().encode(record)) }
            catch { throw HostSettingsError("Cannot start public VMs until client access is cleared. \(error.localizedDescription)") }
        }
        return coordinator
    }

    func attachClient(_ client: PairedMacs) {
        clientPairing = client
        client.clientJobs.localService = self
        client.useGrant(grantedHost)
    }

    var grantedHost: PairedMac? {
        guard let coordinator, !coordinator.needsPairing, let grant = clientGrant,
              grant.managementID == coordinator.id, grant.generation == nativeGeneration, grant.key.count == 32 else { return nil }
        return PairedMac(pairing: grant.pairing(named: coordinator.name), hostID: grant.coordinatorID)
    }

    private func install(_ grant: ClientGrant, from pairing: HostPairing) throws {
        guard !isStoppingManagement, coordinator == pairing, grant.managementID == pairing.id, grant.generation == nativeGeneration,
              grant.id != pairing.id, grant.key.count == 32, grant.key != pairing.key else {
            throw HostSettingsError("This grant does not belong to the current management pairing.")
        }
        if clientGrant == grant { return }
        var record = try recordForChange()
        record.clientGrant = grant
        try store.write(JSONEncoder().encode(record))
        clientGrant = grant
        clientPairing?.useGrant(grantedHost)
    }

    /// A local submission uses the same identity after relaunch even on a coordinator that has never paired.
    func prepareLocalSubmission() throws {
        try restorePairingsIfNeeded()
        guard coordinator == nil else { throw HostSettingsError("Start a run on the coordinator.") }
        if !hasStoredIdentity {
            try store.insert(JSONEncoder().encode(Record(hostID: hostID)))
            hasStoredIdentity = true
        }
    }

    /// A submitter is identified by its listener, never by a field in a request.
    func client(_ id: UUID) -> HostPairing? {
        if id == hostID, coordinator == nil, hasStoredIdentity {
            return HostPairing(id: hostID, name: name, key: nil)
        }
        if let paired = clients.first(where: { $0.id == id }) { return paired }
        guard coordinator == nil else { return nil }
        return settings?.managedMacs.runnerClients.first { $0.id == id }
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
        clientPairing?.useGrant(grantedHost)
        settings?.refreshJobOptions(managementChanged: true)
        settings?.github.managementChanged()
        updateGrantedListeners()
    }

    private var started = false
    private var grantedListeners: [UUID: HostPairing] = [:]

    func updateGrantedListeners() {
        guard started else { return }
        let current = coordinator == nil ? settings?.managedMacs.runnerClients ?? [] : []
        for (id, pairing) in grantedListeners where !current.contains(pairing) {
            if isAdmin(pairing) { settings?.recordKeyAccess("administratorUnavailable", "succeeded", client: id) }
            stopListening(to: id)
            grantedListeners[id] = nil
            settings?.managedMacsRelay.stopPairing(from: id)
        }
        for pairing in current where listeners[pairing.id] == nil && pairing.id != hostID {
            grantedListeners[pairing.id] = pairing
            listen(to: pairing, as: .client)
        }
    }

    func start() {
        started = true
        if let coordinator { listen(to: coordinator, as: .coordinator) }
        for client in clients { listen(to: client, as: .client) }
        updateGrantedListeners()
    }

    private func nativeSettings(_ settings: HostSettingsModel) async -> HostLinkReply {
        let answer = await settings.answer(.read)
        guard case .settings(let report) = answer else { return answer }
        return .nativeSettings(report, hostID: hostID, generation: nativeGeneration, installed: clientGrant?.id)
    }

    private func accepts(_ pairing: HostPairing, as role: PairingRole) -> Bool {
        guard listeners[pairing.id] != nil else { return false }
        switch role {
        case .coordinator: return coordinator == pairing && !isStoppingManagement
        case .client: return client(pairing.id) == pairing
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
        let serviceName = role == .coordinator ? name : pairing.id.uuidString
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
                    if role == .client, request.requiresAdmin, await !self.isAdmin(pairing) {
                        await self.settings?.recordAdminRefusal(request, from: pairing.id)
                        return try await reply(.refused("Admin access is required to change these settings."))
                    }
                    switch request {
                    case .provisioningDevice:
                        guard role == .coordinator else { throw HostLinkError.rejected }
                        let device: Data
                        do { device = try await DevelopmentSigning.provisioningDevice() }
                        catch { return try await reply(.refused(error.localizedDescription)) }
                        try await reply(.provisioningDevice(device))
                    case .installClientGrant(let grant):
                        guard role == .coordinator else { return try await reply(.refused("Only the coordinator can grant client access.")) }
                        do { try await self.install(grant, from: pairing) }
                        catch { return try await reply(.refused(error.localizedDescription)) }
                        try await reply(.completed)
                    case .simulatorRuntimes(let request, let mac):
                        guard let settings = await self.settings, mac == nil || role == .client else {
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
                            guard role == .client else {
                                try await reply(.refused("Pair this Mac with the coordinator to view the runners on \(self.name)."))
                                return
                            }
                            let answer: HostLinkReply
                            do { answer = .activity(try await settings.managedMacs.readActivity(of: mac, after: clock)) }
                            catch { answer = .refused(error.localizedDescription) }
                            try await reply(answer)
                        } else {
                            try await reply(.activity(await settings.resourceHistory.samples(after: clock)))
                        }
                    case .compilerCache(let operation):
                        guard role == .client, let settings = await self.settings else { throw HostLinkError.rejected }
                        do {
                            try await settings.sharedCompilerCache.serveClient(operation, authorized: {
                                self.accepts(pairing, as: role)
                            }, reply: reply, next: next)
                        } catch {
                            try await reply(.refused("Compiler cache unavailable. Check the coordinator’s repository selection."))
                        }
                    case .nativeReport, .nativeReady, .nativePrepared, .nativeFinished, .publicRepositories, .publicVMReady, .requestSwiftBuild, .runnerReceived, .publicVMFinished, .publicRunnerReport, .fetchPackage, .packageData, .packageEnd, .developmentSigning, .signingJob, .signingFrame:
                        try await reply(.refused("Use the coordinator’s package service."))
                    case .deliverAudit(let batch):
                        guard role == .client, let settings = await self.settings else { throw HostLinkError.rejected }
                        try await settings.receiveActionsAudit(batch, from: pairing)
                        try await reply(.completed)
                    case .runnerSlots:
                        guard let settings = await self.settings else {
                            try await reply(.refused("\(self.name) cannot report runner slots."))
                            return
                        }
                        let slots = await settings.readRunnerSlots()
                        try await reply(.runnerSlots(slots, publicVM: await settings.publicVM))
                    case .syncJobOptions(let options, let archive):
                        guard role == .coordinator, let settings = await self.settings else {
                            try await reply(.refused("Only the coordinator can supply job defaults."))
                            return
                        }
                        do {
                            try await settings.applyJobOptions(options, from: pairing.id, archive: archive)
                            try await reply(.settings(await HostSettingsReport(settings)))
                        } catch HostAvailability.busy {
                            try await reply(.operation(.busy))
                        } catch { try await reply(.refused(error.localizedDescription)) }
                    case .applySettings(let request, let operation):
                        guard role == .coordinator, let settings = await self.settings, request.isChange else {
                            return try await reply(.refused("Only the coordinator can forward an edit."))
                        }
                        if case .saveJobDefaults = request { return try await reply(.refused("Edit job defaults on the coordinator.")) }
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
                        if case .saveJobDefaults = request, role != .client {
                            try await reply(.refused("Edit job defaults on the coordinator."))
                            return
                        }
                        if role == .coordinator, case .read = request {
                            try await reply(self.nativeSettings(settings))
                            return
                        }
                        try await AuditOperation.$current.withValue(.init(requester: pairing.id, requesterName: pairing.name)) {
                            let answer = await settings.answer(request, requester: pairing.id)
                            // The change is saved, so what follows it does not depend on the reply arriving.
                            let delivery: Result<Void, any Error>
                            do { delivery = .success(try await reply(answer)) } catch { delivery = .failure(error) }
                            if request.isChange { await settings.recordDelivery(delivery) }
                            // The coordinator updates GitHub registrations after changing a runner’s limit or labels.
                            // For client requests, this Mac handles the update as it would for a local edit.
                            await settings.finish(request, answeredWith: answer, registersRunners: role == .client)
                            try delivery.get()
                        }
                    case .github(let request):
                        // A coordinator registers this Mac's runners from its own sign-in and selection.
                        guard role == .client, let github = await self.settings?.github else {
                            try await reply(.refused(role == .client
                                ? "\(self.name) cannot share its GitHub settings."
                                : "\(self.name) shares its GitHub settings only with a paired Mac."))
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
                        // The coordinator relays client requests to its runners.
                        guard role == .client, let settings = await self.settings else {
                            try await reply(.refused(role == .client
                                ? "\(self.name) cannot share its runner list."
                                : "Pair this Mac with the coordinator to view the runners on \(self.name)."))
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
                        guard role == .client, let settings = await self.settings else {
                            try await reply(.refused("Pair this Mac with the coordinator to view GitHub Actions."))
                            return
                        }
                        try await reply(settings.github.actions(in: repository, attempt: attempt))
                    case .actionSummary(let repository, let attempt, let refresh):
                        guard role == .client, let settings = await self.settings else {
                            try await reply(.refused("Pair this Mac with the coordinator to view GitHub Actions."))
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
                        guard role == .coordinator, let settings = await self.settings, await settings.management.coordinator?.id == pairing.id else {
                            try await reply(.refused("Only the coordinator can schedule an archive."))
                            return
                        }
                        try await settings.acceptArchive(job, next: next, reply: reply)
                    case .access(let request):
                        guard role == .client else { throw HostLinkError.rejected }
                        try await reply(self.accessReply(request, from: pairing))
                    case .keyRequest(let id, let request):
                        guard role == .client, let settings = await self.settings else { return try await reply(.refused("Pair this Mac with the coordinator first.")) }
                        try await settings.keyJobs.reply(id, request: request, client: pairing.id, on: settings, send: reply)
                    case .cancelPreparation(let id):
                        guard role == .client, let settings = await self.settings else { return try await reply(.refused("Pair this Mac with the coordinator first.")) }
                        try await settings.keyJobs.cancelPreparation(id, client: pairing.id, on: settings, send: reply)
                    case .cancelKeyJob(let id):
                        guard role == .client, let settings = await self.settings else { return try await reply(.refused("Pair this Mac with the coordinator first.")) }
                        do {
                            try await settings.keyJobs.cancel(id, from: pairing.id)
                            try await reply(.runs(settings.runReport(for: pairing.id)))
                        } catch { try await reply(.refused(error.localizedDescription)) }
                    case .repositoryEntries(let request):
                        guard role == .client, let settings = await self.settings else {
                            try await reply(.refused("You need Admin access to edit repository settings."))
                            return
                        }
                        let answer: HostLinkReply
                        do { answer = .repositoryEntries(try await settings.repositoryEntries(request, from: pairing.id)) }
                        catch { answer = .refused(error.localizedDescription) }
                        try await reply(answer)
                    case .distribution(let request):
                        guard role == .client, let settings = await self.settings, await settings.management.coordinator == nil else {
                            try await reply(.refused("Pair this Mac with the coordinator to request distribution."))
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
                        guard role == .client, let settings = await self.settings else {
                            return try await reply(.refused("Only a paired Mac can query the coordinator’s audit log."))
                        }
                        try await reply(settings.answerAudit(request, from: pairing.id))
                    case .runs:
                        guard role == .client, let settings = await self.settings else {
                            try await reply(.refused("Pair this Mac with the coordinator to read run history."))
                            return
                        }
                        try await reply(.runs(settings.runReport(for: pairing.id)))
                    case .runners(let request):
                        guard role == .coordinator, let github = await self.settings?.github else {
                            try await reply(.refused(role == .coordinator
                                ? "\(self.name) cannot share its runners."
                                : "\(self.name) changes its runners only for its coordinator."))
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
                        guard operation.repositoryEnvironment == nil, case .xcode(let build) = operation.command, role == .client, let settings = await self.settings else {
                            try await reply(.refused("\(self.name) runs builds only for a paired Mac."))
                            return
                        }
                        let pauseReason: @Sendable () async -> String = {
                            await settings.installation.isPaused()
                                ? "\(self.name) is paused and takes no new jobs."
                                : "The \(build.workload.commandName) queue on \(self.name) is paused and takes no new jobs."
                        }
                        guard await !settings.installation.isPaused(for: build.workload) else {
                            try await reply(.refused(pauseReason()))
                            return
                        }
                        if let reason = await settings.macOSTestUnavailableReason(for: build) {
                            try await reply(.refused(reason))
                            return
                        }
                        let cacheRepositoryID = await settings.github.compilationCacheRepositoryID(for: operation.githubRepository)
                        let run = HostRun(operation: operation, client: pairing)
                        let history = await settings.operations.history
                        let send = await history.tracking(run, reply: reply)
                        do {
                            try await settings.operations.run(operation, for: pairing.id, workload: build.workload,
                                                              jobStorage: settings.jobStorage(for: build.workload, command: operation.command),
                                                              cacheRepositoryID: cacheRepositoryID, next: next, reply: { answer in
                                if case .operation(.accepted) = answer {
                                    guard await !settings.installation.isPaused(for: build.workload) else {
                                        throw HostAvailability.unavailable(await pauseReason())
                                    }
                                }
                                try await send(answer)
                            })
                            await history.interrupt(run.id)
                        } catch HostAvailability.unavailable(let reason) {
                            try await send(.refused(reason))
                        } catch {
                            await history.interrupt(run.id)
                            throw error
                        }
                    case .operation(.workflow(let operation, let dispatch)):
                        guard case .workflow = operation.command, role == (dispatch ? .client : .coordinator),
                              let settings = await self.settings else {
                            try await reply(.refused("This pairing cannot start that workflow."))
                            return
                        }
                        try await settings.dispatch(operation, from: pairing.id, includingManagedMacs: dispatch,
                                                    allowRuntimeDownload: false, next: next, reply: reply)
                    case .operation(.dispatch(let operation, let allowDownload)), .operation(.startIfAvailable(let operation, let allowDownload)):
                        let dispatch: Bool
                        if case .operation(.dispatch) = request { dispatch = true } else { dispatch = false }
                        guard case .xcode = operation.command, role == (dispatch ? .client : .coordinator),
                              let settings = await self.settings else {
                            try await reply(.refused("\(self.name) cannot accept this operation from this pairing."))
                            return
                        }
                        try await settings.dispatch(
                            operation, from: pairing.id, includingManagedMacs: dispatch, allowRuntimeDownload: allowDownload,
                            next: next, reply: reply
                        )
                    case .operation:
                        // These follow a start that this Mac took, on its connection.
                        try await reply(.refused("\(self.name) has no operation that this message belongs to."))
                    case .unpair:
                        if role == .client, await !self.clients.contains(pairing) {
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

    /// Waits for a coordinator to ask to pair.
    func allowManagement() { allow(.coordinator) }

    /// Waits for a paired Mac to ask to pair.
    func allowClient() { allow(.client) }

    private func allow(_ role: PairingRole) {
        do { try waitToPair(as: role) }
        catch { pairingOutcome = (role, error.localizedDescription) }
    }

    func waitToPair(as role: PairingRole) throws(HostSettingsError) {
        do { try settings?.requireConfigurationAdmission() }
        catch { throw HostSettingsError(error.localizedDescription) }
        guard pairingWindow == nil else {
            throw HostSettingsError("\(HostPane.macName) already waits for a Mac to pair. Cancel that wait first.")
        }
        do { try restorePairingsIfNeeded() }
        catch { throw HostSettingsError("Could not read this Mac's pairing: \(error.localizedDescription)") }
        if role == .coordinator, let coordinator {
            throw HostSettingsError("\(HostPane.macName) is managed by \(coordinator.name). Stop that management first.")
        }
        // A window that closed when the Macs paired or the person refused may still be sending its last reply.
        pairingTask?.task.cancel()
        let window = PairingWindow(role: role, expiresAt: .now.addingTimeInterval(Self.pairingDuration))
        pairingWindow = window
        pairingOutcome = nil
        let txtRecord = NWTXTRecord([HostLink.roleKeyName: role.discoveryID, HostLink.versionKeyName: String(version)])
        let task = Task {
            do {
                try await withThrowingTaskGroup { group in
                    group.addTask {
                        try await HostLink.acceptPairing(
                            name: self.name, hostID: self.hostID, role: role, version: self.version,
                            advertising: self.advertises
                                ? .bonjour(name: self.name, type: HostLink.pairingService, txtRecord: txtRecord) : nil,
                            ready: { port in await self.pairingListenerIsReady(port, window: window.id) },
                            begin: { request, requesterName, access in
                                try await self.takeRequest(request, from: requesterName, access: access, window: window.id)
                            },
                            allow: { request, code in try await self.askToAllow(request, code: code) },
                            save: { pairing in try await self.pair(with: pairing, window: window.id) },
                            ended: { request in await self.pairingRequestEnded(request, window: window.id) }
                        )
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(Self.pairingDuration))
                        await self.closePairingWindow(
                            window.id, message: role == .coordinator ? "No coordinator paired in time." : "No Mac paired in time."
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
        let message = window.role == .coordinator
            ? "You did not allow \(request.requesterName) to manage this Mac."
            : "You did not allow \(request.requesterName) to show this Mac."
        pairingOutcome = (window.role, message)
        settings?.recordChange("pairing.decision", "refused", operation: request.id)
        decide(request.id, .failure(PairingRefusal("\(name) did not allow the pairing.")))
    }

    var outboundSubmissionsForUpdate: Int {
        (clientPairing?.clientJobs.activeJobs.count ?? 0) + (clientPairing?.outgoingActionsForUpdate ?? 0)
    }

    var stopManagementConsequence: String {
        let pairing = "This Mac will become a coordinator. Its current coordinator won’t be able to reconnect until you pair the Macs again."
        let submitted = clientPairing?.clientJobs.activeJobs.filter { $0.id.client == clientGrant?.id } ?? []
        var work = settings?.workFromCoordinator(excluding: submitted.map(\.id.submission)) ?? InterruptedWork()
        work.runs += submitted.count(where: \.canStop)
        work.transfers += submitted.count { $0.stage == .receiving && $0.task?.isCancelled == false }
        return [work.message(), pairing].compactMap { $0 }.joined(separator: " ")
    }

    private var hasRunnerClients: Bool {
        coordinator == nil && settings?.managedMacs.runnerClients.isEmpty == false
    }

    func removalConsequence(of client: HostPairing) -> String {
        var work = InterruptedWork()
        if let settings {
            for run in settings.operations.history.unfinishedRuns where run.id.client == client.id {
                work.include(run)
            }
            work.archives = settings.distribution.preparingArchiveCount(for: client.id)
            if settings.distribution.pendingUploadClient == client.id { work.uploads = 1 }
        }
        let pairing = if hasRunnerClients {
            "This Mac pairing will stop working. Pair the Macs again to show this Mac on \(client.name). If \(client.name) is also a runner managed by this Mac, it can still show this group until you remove the runner."
        } else {
            "\(client.name) can no longer connect to this Mac. To show this Mac there again, pair the Macs again."
        }
        return [work.message(), pairing].compactMap { $0 }.joined(separator: " ")
    }

    /// Forgets the coordinator. It can no longer connect until the Macs pair again.
    func stopManagement() async {
        guard let coordinator, !isStoppingManagement else { return }
        do { try settings?.requireConfigurationAdmission() }
        catch { pairingError = (.coordinator, error.localizedDescription); return }
        isStoppingManagement = true
        defer { isStoppingManagement = false }
        var notice: String?
        if let grant = grantedHost, let clientPairing {
            do { try await clientPairing.unpair(grant) }
            catch {
                notice = "Couldn’t confirm the end of client access on \(coordinator.name). Remove this runner there. \(error.localizedDescription)"
            }
        }
        guard self.coordinator == coordinator, case .success = forget(coordinator.id) else { return }
        stopListening(to: coordinator.id)
        pairingOutcome = notice.map { (.coordinator, $0) }
    }

    /// Forgets a paired Mac. It can no longer connect until the Macs pair again.
    func removeClient(_ id: HostPairing.ID) {
        guard clients.contains(where: { $0.id == id }), case .success = forget(id) else { return }
        stopListening(to: id)
    }

    /// Takes one request at a time, because each request lets the asking Mac try for a matching code.
    private func takeRequest(_ request: UUID, from requesterName: String, access: MacAccess, window: UUID) throws {
        do { try settings?.requireConfigurationAdmission() }
        catch { throw PairingRefusal(error.localizedDescription) }
        if access == .admin && (pairingWindow?.role != .client || coordinator != nil) {
            throw PairingRefusal("Only the coordinator can approve Admin access.")
        }
        guard pairingWindow?.id == window else { throw PairingRefusal("\(name) is no longer waiting to pair.") }
        guard pairingWindow?.request == nil else { throw PairingRefusal("\(name) is confirming another pairing.") }
        incomingPairingRequests.insert(request)
        pairingWindow?.request = PairingPrompt(id: request, requesterName: requesterName, access: access)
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
        guard pairing.id != hostID, pairing.id != coordinator?.id, client(pairing.id) == nil else {
            throw PairingRefusal("This pairing ID is already in use.")
        }
        var record = try recordForChange()
        // The pairings that this one replaces. A Mac has one coordinator. A client pairs only while it keeps no
        // pairing, so its earlier one here is one that it removed without reaching this Mac, and whose key it deleted.
        let replaced: [HostPairing]
        switch open.role {
        case .coordinator:
            replaced = [coordinator].compactMap { $0 }
            record.coordinator = pairing
            record.clientGrant = nil
            record.nativeGeneration = nil
        case .client:
            replaced = pairing.clientID.map { id in clients.filter { $0.clientID == id } } ?? []
            record.clients.removeAll { replaced.contains($0) }
            record.clients.append(pairing)
            for old in replaced { record.administrators?[old.id] = nil }
            if open.request?.access == .admin {
                guard coordinator == nil, let key = pairing.key else { throw HostLinkError.rejected }
                var approved = record.administrators ?? [:]
                approved[pairing.id] = Data(SHA256.hash(data: key))
                record.administrators = approved
            } else {
                record.administrators?[pairing.id] = nil
            }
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
        coordinator = record.coordinator
        clientGrant = record.clientGrant
        nativeGeneration = record.nativeGeneration
        clients = record.clients
        administrators = record.administrators ?? [:]
        if open.role == .coordinator { managementChanged() }
        listen(to: pairing, as: open.role)
    }

    private func pairingRequestEnded(_ request: UUID, window: UUID) {
        incomingPairingRequests.remove(request)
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
            if record.coordinator?.id == id {
                record.coordinator = nil
                record.clientGrant = nil
                record.nativeGeneration = nil
            }
            record.clients.removeAll { $0.id == id }
            record.administrators?[id] = nil
            guard record.coordinator != coordinator || record.clients != clients else { return .success(()) }
            try store.write(JSONEncoder().encode(record))
            hasStoredIdentity = true
        } catch {
            pairingError = (id == coordinator?.id ? .coordinator : .client, "Could not remove the pairing: \(error.localizedDescription)")
            return .failure(error)
        }
        settings?.recordChange("pairing.removed", details: ["pairingID": id.uuidString])
        let coordinatorChanged = coordinator?.id != record.coordinator?.id
        coordinator = record.coordinator
        clientGrant = record.clientGrant
        nativeGeneration = record.nativeGeneration
        clients = record.clients
        administrators = record.administrators ?? [:]
        if coordinatorChanged { managementChanged() }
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
