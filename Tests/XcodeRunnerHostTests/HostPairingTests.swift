@testable import CompilerCacheKit
import ComputeKit
import CryptoKit
import DistributionKit
import Darwin
import Foundation
import Network
import Observation
import ParameterStoreKit
import SecretsManagerKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

final class ManualClock: HostDeadlineClock {
    typealias Instant = ContinuousClock.Instant
    private struct State {
        var now = Instant.now
        var timers: [UUID: (deadline: Instant, completion: AsyncStream<Void>.Continuation)] = [:]
    }
    private let state = Mutex(State())
    let minimumResolution: Duration = .nanoseconds(1)
    private let readings = AsyncStream<Instant>.makeStream()
    var now: Instant {
        let value = state.withLock { $0.now }
        readings.continuation.yield(value)
        return value
    }
    private let cancelled: @Sendable (ManualClock, Instant) -> Void
    private let schedules = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    init(cancelled: @escaping @Sendable (ManualClock, Instant) -> Void = { _, _ in }) {
        self.cancelled = cancelled
    }

    func waitForCurrentTimeRead() async throws {
        let current = state.withLock { $0.now }
        for await value in readings.stream where value == current { return }
        throw CancellationError()
    }

    func waitForTimer(after duration: Duration, count: Int = 1) async throws {
        let deadline = now + duration
        func isScheduled() -> Bool {
            state.withLock { $0.timers.values.count { $0.deadline == deadline } >= count }
        }
        if isScheduled() { return }
        for await _ in schedules.stream where isScheduled() { return }
        throw CancellationError()
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        let (events, completion) = AsyncStream<Void>.makeStream()
        try await withTaskCancellationHandler {
            let waiting = state.withLock { state in
                guard !Task.isCancelled, deadline > state.now else { return false }
                state.timers[id] = (deadline, completion)
                return true
            }
            if waiting {
                schedules.continuation.yield()
                for await _ in events {}
            }
            try Task.checkCancellation()
        } onCancel: {
            let timer = self.state.withLock { $0.timers.removeValue(forKey: id) }
            timer?.completion.finish()
            self.cancelled(self, deadline)
        }
    }

    func advance(by duration: Duration) {
        let ready = state.withLock { state in
            state.now += duration
            let expired = state.timers.filter { $0.value.deadline <= state.now }
            for id in expired.keys { state.timers[id] = nil }
            return expired.values
        }
        for timer in ready { timer.completion.finish() }
    }
}

@MainActor @Suite(.timeLimit(.minutes(1)))
struct HostPairingTests {
    @Test func hostUpdateWaitsForPairingConfirmationAndPersistence() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root.appending(path: "Coordinator"))
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(coordinator, runner) }
        let endpoint = try await waitToPair(runner.management)
        try FileManager.default.createDirectory(at: runner.installation.hostRoot, withIntermediateDirectories: true)
        try Data(("A" + UUID().uuidString).utf8).write(to: runner.installation.updateHandoffLock)
        let handoff = open(runner.installation.updateHandoffLock.path, O_RDWR | O_CLOEXEC)
        try #require(handoff >= 0)
        defer { close(handoff) }
        try #require(flock(handoff, LOCK_EX | LOCK_NB) == 0)
        await #expect {
            _ = try await coordinator.managedMacs.pair(at: endpoint)
        } throws: { error in
            guard case .refused(let reason) = error as? HostLinkError else { return false }
            return reason.contains("updated")
        }
        #expect(runner.management.pairingWorkForUpdate == 0)
        try #require(flock(handoff, LOCK_UN) == 0)
        let pairing = Task { try await coordinator.managedMacs.pair(at: endpoint) }
        defer { pairing.cancel() }
        try await waitForObservation { coordinator.managedMacs.codeConfirmation != nil && runner.management.pairingWindow?.request?.code != nil }
        #expect(try await coordinator.updateStatus().pending["configuration", default: 0] > 0)
        #expect(try await runner.updateStatus().pending["configuration", default: 0] > 0)
        coordinator.managedMacs.confirmCode()
        runner.management.allowPairing()
        _ = try await pairing.value
        try await waitForObservation { coordinator.configurationWorkForUpdate == 0 && runner.configurationWorkForUpdate == 0 }
        #expect(coordinator.managedMacs.macs.count == 1)
        #expect(runner.management.coordinator != nil)
        await coordinator.managedMacs.shutDown()
        await runner.management.shutDown()
    }

    func waitToPair(_ management: HostManagement, as role: PairingRole = .coordinator) async throws -> NWEndpoint {
        switch role {
        case .coordinator: management.allowManagement()
        case .client: management.allowClient()
        }
        try await waitForObservation { management.pairingWindow?.port != nil }
        return try local(management.pairingWindow?.port)
    }

    /// A Mac that answers requests with `handle`, in place of a paired Mac's settings.
    func listener(
        key: SymmetricKey, identity: String = "listener", version: Int = HostLink.version,
        connected: @escaping @Sendable (Int) async -> Void = { _ in },
        handle: @escaping @Sendable (
            HostLinkRequest, _ reply: @escaping @Sendable (HostLinkReply) async throws -> Void,
            _ next: @escaping @Sendable () async throws -> HostLinkRequest
        ) async throws -> Void
    ) async throws -> (task: Task<Void, any Error>, endpoint: NWEndpoint) {
        let (ports, port) = AsyncStream<NWEndpoint.Port>.makeStream()
        let task = Task {
            try await HostLink.listen(
                key: key, identity: identity, version: version, advertising: nil, ready: { port.yield($0) }, connected: connected, handle: handle
            )
        }
        var found = ports.makeAsyncIterator()
        return (task, try local(await found.next()))
    }

    /// Pairs the Macs as a person does after seeing the same code on both.
    func pair(_ macs: PairedMacs, with management: HostManagement, access: MacAccess = .developer) async throws -> PairedMac {
        let endpoint = try await waitToPair(management, as: macs.role)
        @MainActor func confirm() async throws {
            try await waitForObservation { macs.codeConfirmation != nil && management.pairingWindow?.request?.code != nil }
            #expect(management.pairingWindow?.request?.access == access)
            #expect(macs.codeConfirmation?.code == management.pairingWindow?.request?.code)
            macs.confirmCode()
            management.allowPairing()
        }
        async let confirmation: Void = confirm()
        let paired = try await macs.pair(at: endpoint, access: access)
        try await confirmation
        return paired
    }

    /// A connection that sends pairing messages without the coordinator's checks.
    private func pairingConnection(to endpoint: NWEndpoint) -> HostLink.Messages<PairingRequest, PairingReply> {
        .init(connection: NetworkConnection(to: endpoint) { HostLink.clientTLS() }, limit: HostLink.pairingMessageLimit)
    }

    private func beginPairing(_ requester: String) throws -> PairingRequest {
        .begin(
            publicKey: try XWingMLKEM768X25519.PrivateKey().publicKey.rawRepresentation,
            commitment: Data(SHA256.hash(data: Data(repeating: 1, count: 32))), pairingID: UUID(),
            requesterName: requester, role: .coordinator, version: HostLink.version
        )
    }

    /// A Mac whose settings and runners answer the coordinator, as in the app.
    /// The Xcode that the Macs in these tests list, in place of the ones on the Mac that runs the tests. Its folder
    /// exists wherever Xcode is installed.
    let xcode = InstalledXcode(
        developerDirectory: URL(filePath: "/Library/Developer", directoryHint: .notDirectory), version: "27.2", build: "27B48"
    )

    func managedMac(
        named name: String = "Managed", store: MemorySecretStore = MemorySecretStore(), at root: URL,
        managedStore: MemorySecretStore = MemorySecretStore(),
        github: ((HostInstallation) -> GitHubHostSettings)? = nil, operationTool: URL = URL(filePath: "/usr/bin/false"),
        operationKeepaliveTimeout: Duration = RemoteOperation.keepaliveTimeout,
        activities: RunActivityCounter = RunActivityCounter(),
        repositoryStore: ((Int) -> any SecretStore)? = nil
    ) -> HostSettingsModel {
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        return HostSettingsModel(
            installation: installation, github: github?(installation),
            management: HostManagement(store: store, name: name, advertises: false),
            managedMacs: PairedMacs(store: managedStore, name: name, role: .coordinator, browses: false),
            installedXcodes: { [xcode] in [xcode] }, operationTool: operationTool, operationKeepaliveTimeout: operationKeepaliveTimeout,
            beginActivity: activities.begin, repositoryStore: repositoryStore
        )
    }

    @Test func anExistingNativeRunnerGetsOneClientGrantAcrossRetriesAndRestarts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinatorStore = MemorySecretStore()
        let peers = MemorySecretStore()
        let workerStore = MemorySecretStore()
        let runnerID = UUID()
        let id = UUID()
        let key = Data(repeating: 7, count: 32)
        try workerStore.write(JSONEncoder().encode(HostManagement.Record(
            hostID: runnerID, coordinator: HostPairing(id: id, name: "Studio", key: key)
        )))
        try peers.write(JSONEncoder().encode([PairedMac(pairing: HostPairing(id: id, name: "Mini", key: key), hostID: runnerID)]))
        func coordinator() -> HostSettingsModel {
            managedMac(named: "Studio", store: coordinatorStore, at: root, managedStore: peers)
        }
        let host = coordinator()
        let worker = managedMac(store: workerStore, at: root.appending(path: "Mini"))
        defer { await closeAuditLogs(host, worker) }
        host.management.start()
        worker.management.start()
        defer { await host.management.shutDown(); await worker.management.shutDown() }
        try await waitForObservation { worker.management.managementPort != nil }
        let endpoint = try local(worker.management.managementPort)
        #expect(host.managedMacs.runnerClients.isEmpty)
        let original = try #require(workerStore.read())
        workerStore.failWrites(with: CocoaError(.fileWriteNoPermission))
        await host.managedMacs.checkStatus(of: id, at: endpoint)
        let granted = try #require(host.managedMacs.mac(id)?.clientGrant)
        #expect(granted.id != id && granted.key != key)
        #expect(workerStore.read() == original && worker.management.grantedHost == nil)
        #expect(!host.managedMacs.settingsSyncErrors().isEmpty)
        await worker.management.shutDown()
        let writable = MemorySecretStore()
        try writable.write(original)
        let retry = managedMac(store: writable, at: root.appending(path: "Mini"))
        defer { await closeAuditLogs(retry) }
        retry.management.start()
        defer { await retry.management.shutDown() }
        try await waitForObservation { retry.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: id, at: try local(retry.management.managementPort))
        #expect(retry.management.clientGrant == granted)
        #expect(host.managedMacs.settingsSyncErrors().isEmpty)
        await host.managedMacs.refresh(id)
        #expect(writable.writeCount == 2 && peers.writeCount == 2)
        let laptop = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let separate = try await pair(laptop, with: retry.management)
        let updated = try JSONDecoder().decode(HostManagement.Record.self, from: #require(writable.read()))
        #expect(updated.clientGrant == granted && updated.clients.first?.id == separate.id)
        retry.management.removeClient(separate.id)
        let removed = try JSONDecoder().decode(HostManagement.Record.self, from: #require(writable.read()))
        #expect(removed.clientGrant == granted && removed.clients.isEmpty)
        await host.management.shutDown()
        await retry.management.shutDown()

        let restarted = coordinator()
        defer { await closeAuditLogs(restarted) }
        restarted.management.start()
        defer { await restarted.management.shutDown() }
        let runner = managedMac(store: writable, at: root.appending(path: "Mini"))
        defer { await closeAuditLogs(runner) }
        let client = try #require(runner.management.grantedHost)
        try await waitForObservation { restarted.management.ports[client.id] != nil }
        let address = try local(restarted.management.ports[client.id])
        let reply = try await HostLink.send(.runs, to: address, key: client.pairing.symmetricKey, identity: client.id.uuidString)
        guard case .runs = reply else { throw HostLinkError.unexpectedReply }
        #expect(restarted.management.clients.isEmpty)
        #expect(restarted.authorizesClient(granted.id))
        // The runner has not advertised its native service again. Its copy survives offline removal.
        await restarted.managedMacs.remove(id)
        #expect(peers.read() == nil && runner.management.clientGrant == granted)
        #expect(!restarted.authorizesClient(granted.id) && restarted.management.ports[granted.id] == nil)
        await #expect(throws: (any Error).self) {
            try await HostLink.send(.runs, to: address, key: client.pairing.symmetricKey, identity: client.id.uuidString)
        }
        await runner.management.stopManagement()
        let stopped = try JSONDecoder().decode(HostManagement.Record.self, from: #require(writable.read()))
        #expect(stopped.coordinator == nil && stopped.clientGrant == nil && stopped.hostID == runnerID)
    }

    @Test(arguments: [true, false])
    func stoppingManagementEndsOnlyThisRunnersClientAccess(reachable: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peers = MemorySecretStore()
        let host = managedMac(named: "Studio", at: root, managedStore: peers)
        let worker = managedMac(named: "Mini", at: root.appending(path: "Worker"))
        let other = managedMac(named: "Mini", at: root.appending(path: "Other"))
        defer { await closeAuditLogs(host, worker, other) }
        let client = PairedMacs(store: MemorySecretStore(), name: "Mini", role: .client, browses: false)
        worker.management.attachClient(client)
        let explicit = try await pair(client, with: host.management)
        let first = try await pair(host.managedMacs, with: worker.management)
        let second = try await pair(host.managedMacs, with: other.management)
        host.management.start()
        defer {
            await client.shutDown()
            await host.management.shutDown()
            await host.managedMacs.shutDown()
            await worker.management.shutDown()
            await other.management.shutDown()
        }
        for (mac, service) in [(first, worker), (second, other)] {
            try await waitForObservation { service.management.managementPort != nil }
            await host.managedMacs.checkStatus(of: mac.id, at: try local(service.management.managementPort))
        }
        let grant = try #require(worker.management.grantedHost)
        let sibling = try #require(other.management.grantedHost)
        try await waitForObservation { host.management.ports[grant.id] != nil && host.management.ports[sibling.id] != nil }
        let address = try local(host.management.ports[grant.id])
        let otherAddress = try local(host.management.ports[sibling.id])
        await client.checkStatus(of: grant.id, at: address)
        await #expect(throws: HostLinkError.rejected) {
            try await HostLink.send(.unpair, to: otherAddress, key: grant.pairing.symmetricKey, identity: sibling.id.uuidString)
        }
        if !reachable { client.browsingStateChanged(.waiting(.posix(.ENETDOWN))) }
        let report = try await worker.answer(pairing: .stopManagement)
        #expect(report.coordinator == nil && worker.management.clientGrant == nil && client.grantedHost == nil)
        #expect((report.message == nil) == reachable)
        #expect(worker.management.pairingMessage(for: .coordinator) == report.message)
        #expect(worker.management.pairingMessage(for: .client) == nil)
        #expect(client.clientHost == explicit && host.authorizesClient(explicit.id))
        let saved = try JSONDecoder().decode([PairedMac].self, from: #require(peers.read()))
        #expect(saved.map(\.pairing) == [first.pairing, second.pairing])
        #expect(saved.last?.clientGrant?.id == sibling.id && host.authorizesClient(sibling.id))
        if reachable {
            #expect(saved.first?.clientGrant == nil && !host.authorizesClient(grant.id))
            await #expect(throws: (any Error).self) {
                try await HostLink.send(.runs, to: address, key: grant.pairing.symmetricKey, identity: grant.id.uuidString)
            }
        } else {
            #expect(saved.first?.clientGrant?.id == grant.id && host.authorizesClient(grant.id))
            await host.managedMacs.remove(first.id)
            #expect(!host.authorizesClient(grant.id))
        }
    }

    @Test func onlyTheGrantAuthenticatesARunnerAsAClient() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root)
        let runner = managedMac(named: "Mini", at: root.appending(path: "Mini"))
        defer { await closeAuditLogs(host, runner) }
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let regular = try await pair(client, with: host.management)
        let mac = try await pair(host.managedMacs, with: runner.management)
        host.management.start()
        defer {
            await host.management.shutDown()
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
            await client.shutDown()
        }
        try await waitForObservation { runner.management.managementPort != nil }
        let management = try local(runner.management.managementPort)
        await host.managedMacs.checkStatus(of: mac.id, at: management)
        let grant = try #require(runner.management.clientGrant)
        let credential = try #require(runner.management.grantedHost)
        try await waitForObservation { host.management.ports[grant.id] != nil && host.management.ports[regular.id] != nil }
        let address = try local(host.management.ports[grant.id])
        let (server, reverse) = try await listener(key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) { request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }

        let repository = GitHubRepository(id: 17, fullName: "owner/app", isPrivate: true, visibility: "private")
        let build = RemoteOperation(repository: "Project", name: "App", directory: "", command: .xcode(.init(.build)))
        var workflow = build
        workflow.command = .workflow(.init(file: "ci.yml", event: "push", repository: "owner/app", sha: "abc",
                                            ref: "main", base: "", definition: "", localWorkflows: [:], routingLabels: []))
        let clientOnly: [HostLinkRequest] = [
            .github(.read), .github(.selectRepositoriesWithPrivateRunners([])), .actions(repository: 17, attempt: nil),
            .repositoryEntries(.init(repository: repository, kind: .secret, action: .set("TOKEN", "value", replacing: false))),
            .repositoryEntries(.init(repository: repository, kind: .variable, action: .list)),
            .settings(.saveJobDefaults(.init())), .macs(.read(refreshing: nil)), .activity(mac: mac.id, after: nil),
            .simulatorRuntimes(.list(available: false), mac: mac.id), .runs, .operation(.start(build)),
            .operation(.dispatch(build, allowRuntimeDownload: false)),
            .operation(.workflow(workflow, dispatch: true)), .distribution(.list)
        ]
        let managementOnly: [HostLinkRequest] = [
            .installClientGrant(grant), .syncJobOptions(.init()), .runners(.inventory),
            .operation(.startIfAvailable(build, allowRuntimeDownload: false)), .operation(.workflow(workflow, dispatch: false))
        ]
        func refused(_ requests: [HostLinkRequest], on endpoint: NWEndpoint, key: SymmetricKey, id: UUID) async throws {
            try await HostLink.exchange(with: endpoint, key: key, identity: id.uuidString) { link in
                for (index, request) in requests.enumerated() {
                    try await link.send(request)
                    guard case .refused = try await link.receive() else {
                        Issue.record("Unexpected authorization for request \(index).")
                        throw HostLinkError.unexpectedReply
                    }
                }
            }
        }
        try await refused(clientOnly, on: management, key: mac.pairing.symmetricKey, id: mac.id)
        // Package fetches, admission and dedicated VM reports share this one reverse listener.
        try await refused(clientOnly + managementOnly + [.unpair], on: reverse, key: mac.pairing.coordinatorKey, id: mac.id)
        try await refused(managementOnly, on: local(host.management.ports[regular.id]), key: regular.pairing.symmetricKey, id: regular.id)
        try await refused(managementOnly, on: address, key: credential.pairing.symmetricKey, id: grant.id)
        for key in try [mac.pairing.symmetricKey, mac.pairing.coordinatorKey] {
            await #expect(throws: HostLinkError.rejected) {
                try await HostLink.send(.runs, to: address, key: key, identity: grant.id.uuidString)
            }
        }
        await #expect(throws: HostLinkError.rejected) {
            try await HostLink.send(.runs, to: address, key: credential.pairing.symmetricKey, identity: regular.id.uuidString)
        }
        func request(_ request: HostLinkRequest) async throws -> HostLinkReply {
            try await HostLink.send(request, to: address, key: credential.pairing.symmetricKey, identity: grant.id.uuidString)
        }
        guard case .github = try await request(.github(.read)),
              case .distribution = try await request(.distribution(.list)),
              case .macs(let inventory) = try await request(.macs(.read(refreshing: nil))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(host.management.clients.map(\.id) == [regular.id])
        #expect(host.authorizesClient(grant.id) && !host.authorizesClient(mac.id))
        let laptop = try #require(host.management.clients.first)
        #expect(host.management.removalConsequence(of: laptop) ==
            "This Mac pairing will stop working. Pair the Macs again to show this Mac on Laptop. If Laptop is also a runner managed by this Mac, it can still show this group until you remove the runner.")

        let storage = try runner.installation.initializeStorage()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        for payload in try [
            encoder.encode(inventory), encoder.encode(HostPairingReport(runner.management)),
            encoder.encode(HostPairingReport(host.management)), encoder.encode(HostSettingsReport(runner)),
            encoder.encode(runner.installation.environment(for: storage)), encoder.encode(runner.optionsForJobs()),
            encoder.encode(host.managedMacs.nativeMacs), encoder.encode(await host.runReport())
        ] {
            #expect(!String(decoding: payload, as: UTF8.self).contains(grant.key.base64EncodedString()))
        }

        // A connection already holding a submission must end even if the runner cannot receive .unpair.
        try await HostLink.exchange(with: address, key: credential.pairing.symmetricKey, identity: grant.id.uuidString) { @MainActor link in
            try await link.send(.operation(.monitorSubmission(UUID(), hold: UUID())))
            guard case .completed = try await link.receive() else { throw HostLinkError.unexpectedReply }
            host.managedMacs.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
            await host.managedMacs.remove(mac.id)
            #expect(!host.authorizesClient(grant.id) && host.authorizesClient(regular.id))
            #expect(host.management.removalConsequence(of: laptop).hasPrefix("Laptop can no longer connect"))
            do {
                _ = try await HostLink.within(HostLink.requestTimeout, link.receive)
                Issue.record("The revoked submission hold still answered.")
            } catch HostLinkError.timedOut {
                Issue.record("The revoked connection stayed open.")
            } catch {}
        }
        guard case .refused = await host.managedMacsRelay.answer(.discover, from: grant.id, on: host).reply else {
            throw HostLinkError.unexpectedReply
        }
        await #expect(throws: HostSettingsError.self) {
            try await host.distribution.answer(.list, from: grant.id, settings: host)
        }
    }

    @Test(arguments: [true, false])
    func dedicatedServiceDropsNativeAccessAndTheNextNativeRunnerGetsANewKey(reportsToCoordinator: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peers = MemorySecretStore()
        let host = managedMac(named: "Studio", at: root, managedStore: peers)
        defer { await closeAuditLogs(host) }
        let store = MemorySecretStore()
        let workerRoot = root.appending(path: "Mini")
        let worker = managedMac(store: store, at: workerRoot)
        defer { await closeAuditLogs(worker) }
        let mac = try await pair(host.managedMacs, with: worker.management)
        host.management.start()
        defer {
            await host.management.shutDown()
            await host.managedMacs.shutDown()
            await worker.management.shutDown()
        }
        func reportDedicated() async throws {
            var sampler = RunnerMetricSampler()
            let details = PublicRunnerStatus.Details(cpuCount: 1, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil, hostSample: sampler.sample())
            try await host.managedMacs.answerPackageRequest(.publicRunnerReport(repositoryID: 7, state: .waitingForJob, details: details, activity: []),
                from: mac.pairing, reply: { guard case .publicRunnerPlan = $0 else { throw HostLinkError.unexpectedReply } },
                next: { throw CancellationError() })
        }
        let privateRead = CompilerRequest.read(.init(repository: 7, owner: 1, isPublic: false),
                                               CacheKey(.action, hashing: Data("task".utf8)))
        try await reportDedicated()
        #expect(host.managedMacs.mac(mac.id)?.clientGrant == nil)
        #expect(!host.managedMacs.allowsCompilerCache(privateRead, from: mac.pairing))
        #expect(!host.managedMacs.allowsCompilerCache(.open(repository: 7, isPublic: nil, job: nil), from: mac.pairing))
        #expect(host.managedMacs.allowsCompilerCache(.open(repository: 7, isPublic: true, job: nil), from: mac.pairing))
        worker.publicVM = .init(repositoryID: 7, repository: nil, state: .waitingForJob)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: mac.id, at: try local(worker.management.managementPort))
        let first = try #require(worker.management.clientGrant)
        #expect(host.authorizesClient(first.id))
        #expect(host.managedMacs.allowsCompilerCache(privateRead, from: mac.pairing))
        await worker.management.shutDown()
        let coordinator = try #require(worker.management.coordinator)
        #expect(try HostManagement.dedicatedCoordinator(in: store) == coordinator)
        let restored = managedMac(store: store, at: workerRoot)
        defer { await closeAuditLogs(restored) }
        #expect(restored.management.coordinator == coordinator && restored.management.clientGrant == nil)
        let original = try #require(peers.read())
        let unreadable = Data("bad record".utf8)
        try peers.write(unreadable)
        if reportsToCoordinator {
            try await reportDedicated()
            #expect(!host.authorizesClient(first.id) && peers.read() == unreadable)
            #expect(!host.managedMacs.allowsCompilerCache(privateRead, from: mac.pairing))
            try peers.write(original)
            try await reportDedicated()
            #expect(host.managedMacs.mac(mac.id)?.clientGrant == nil)
        }
        restored.management.start()
        defer { await restored.management.shutDown() }
        try await waitForObservation { restored.management.managementPort != nil }
        let endpoint = try local(restored.management.managementPort)
        if !reportsToCoordinator {
            // The coordinator missed the dedicated service entirely. Even if it cannot save the
            // replacement yet, the new native generation invalidates the original credential.
            await host.managedMacs.checkStatus(of: mac.id, at: endpoint)
            #expect(!host.authorizesClient(first.id) && peers.read() == unreadable)
            #expect(restored.management.clientGrant == nil)
            try peers.write(original)
        }
        await host.managedMacs.checkStatus(of: mac.id, at: endpoint)
        let replacement = try #require(restored.management.clientGrant)
        #expect(replacement.id != first.id && replacement.key != first.key)
        #expect(!host.authorizesClient(first.id) && host.authorizesClient(replacement.id))
    }

    @Test func dedicatedStartupPreservesUnreadableRecordsAndUnrelatedClientKeys() throws {
        let store = MemorySecretStore()
        let missing = try #require(throws: HostSettingsError.self) { try HostManagement.dedicatedCoordinator(in: store) }
        #expect(missing.message == "Pair this Mac with a coordinator first.")
        let invalid = Data("bad record".utf8)
        try store.write(invalid)
        #expect(throws: DecodingError.self) { try HostManagement.dedicatedCoordinator(in: store) }
        #expect(store.read() == invalid)
        let id = UUID()
        let coordinator = HostPairing(id: id, name: "Studio", key: Data(repeating: 4, count: 32))
        let grant = ClientGrant(managementID: id, coordinatorID: UUID(), generation: nil, id: UUID(), key: Data(count: 32))
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data(repeating: 6, count: 32))
        let bytes = try JSONEncoder().encode(HostManagement.Record(
            hostID: UUID(), coordinator: coordinator, clients: [client], clientGrant: grant
        ))
        try store.write(bytes)
        _ = try HostManagement.dedicatedCoordinator(in: store)
        let saved = try #require(store.read())
        let record = try JSONDecoder().decode(HostManagement.Record.self, from: saved)
        #expect(record.clientGrant == nil && record.coordinator?.id == id)
        #expect(record.clients == [client])
        try store.write(bytes)
        store.failWrites(with: CocoaError(.fileWriteNoPermission))
        let failure = try #require(throws: HostSettingsError.self) { try HostManagement.dedicatedCoordinator(in: store) }
        #expect(failure.message.hasPrefix("Cannot start public VMs until client access is cleared."))
        #expect(store.read() == bytes)
    }

    @Test func aMacWithoutACurrentKeyStaysManagedUntilDisconnected() async throws {
        let hostID = UUID()
        let id = UUID()
        let invalid = HostPairing(id: id, name: "Other Mac", key: Data(count: 1))
        let managedStore = MemorySecretStore()
        try managedStore.write(JSONEncoder().encode(HostManagement.Record(hostID: hostID, coordinator: invalid)))
        let management = HostManagement(store: managedStore, name: "Managed", advertises: false)
        management.start()
        let coordinator = try #require(management.coordinator)
        #expect(coordinator.id == id)
        #expect(management.hostID == hostID)
        #expect(management.errorMessage?.contains("pair again") == true)
        #expect(throws: HostLinkError.rejected) { try coordinator.coordinatorKey }

        let coordinatorStore = MemorySecretStore()
        try coordinatorStore.write(JSONEncoder().encode([PairedMac(pairing: invalid, hostID: hostID)]))
        let macs = PairedMacs(store: coordinatorStore, name: "Coordinator", role: .coordinator, browses: false)
        #expect(macs.macs.map(\.id) == [id])
        #expect(macs.status(of: id) == .rejected)
        await macs.remove(id)
        #expect(macs.message?.contains("Choose Stop Management on Other Mac") == true)
        #expect(macs.removalNotice?.contains("turn on Coordinator and choose Stop Management") == true)
        await management.stopManagement()
        let replacement = try await pair(macs, with: management)
        #expect(macs.removalNotice == nil)
        #expect(macs.macs == [replacement])
        #expect(replacement.id != id)
        #expect(!replacement.pairing.needsPairing)
        await macs.shutDown()
        await management.shutDown()
    }

    @Test func pairedMacsConnectUntilTheCoordinatorRemovesTheRunner() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let managedStore = MemorySecretStore()
        let coordinatorStore = MemorySecretStore()
        let managed = managedMac(store: managedStore, at: root)
        defer { await closeAuditLogs(managed) }
        let management = managed.management
        let macs = PairedMacs(store: coordinatorStore, name: "Coordinator", role: .coordinator, browses: false)

        let mac = try await pair(macs, with: management)
        #expect(mac.name == "Managed")
        #expect(macs.codeConfirmation == nil)
        #expect(management.pairingWindow == nil)
        #expect(management.coordinator == HostPairing(id: mac.id, name: "Coordinator", key: mac.pairing.key))
        #expect(PairedMacs(store: coordinatorStore, name: "Coordinator", role: .coordinator, browses: false).macs == [mac])
        #expect(HostManagement(store: managedStore, name: "Managed", advertises: false).coordinator == management.coordinator)

        try await waitForObservation { management.managementPort != nil }
        await macs.checkStatus(of: mac.id, at: try local(management.managementPort))
        #expect(macs.status(of: mac.id) == .online)
        // A coordinator registers the Mac's runners from its own sign-in, and leaves the Mac's GitHub settings alone.
        let reply = try await HostLink.send(
            .github(.signOut), to: try local(management.managementPort), key: mac.pairing.symmetricKey, identity: mac.id.uuidString
        )
        guard case .refused("Managed shares its GitHub settings only with a paired Mac.") = reply else {
            Issue.record("Expected the Mac to refuse the coordinator, not \(reply)")
            return
        }

        // A management listener cannot answer in place of the reverse service, even for the same pairing.
        await #expect(throws: HostLinkError.rejected) {
            try await HostLink.send(
                .settings(.read), to: try local(management.managementPort), key: mac.pairing.coordinatorKey, identity: mac.id.uuidString
            )
        }
        // A Mac that listens for the pairing under another key no longer has this one.
        await #expect(throws: HostLinkError.rejected) {
            try await HostLink.send(
                .settings(.read), to: try local(management.managementPort), key: SymmetricKey(size: .bits256),
                identity: mac.id.uuidString
            )
        }
        await #expect(throws: HostLinkError.rejected) {
            try await HostLink.exchange(with: try local(management.managementPort), key: SymmetricKey(size: .bits256),
                                        identity: mac.id.uuidString, forOperation: true) { link in
                try await HostLink.within(HostLink.requestTimeout) {
                    try await link.send(.operation(.monitorSubmission(UUID(), hold: UUID())))
                    return try await link.receive()
                }
            }
        }

        await macs.remove(mac.id)
        #expect(macs.macs.isEmpty)
        #expect(macs.message == nil)
        #expect(coordinatorStore.read() == nil)
        try await waitUntil { management.coordinator == nil }
        #expect(HostManagement(store: managedStore, name: "Managed", advertises: false).coordinator == nil)

        await management.shutDown()
        await macs.shutDown()
    }

    @Test func managementAcceptsItsPairedMacAfterItsPortBecomesAvailable() async throws {
        let occupied = try await listener(key: SymmetricKey(size: .bits256)) { _, _, _ in }
        defer { occupied.task.cancel() }
        let management = HostManagement(
            store: MemorySecretStore(), name: "Managed", advertises: false,
            listeningEndpoint: occupied.endpoint
        )
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let mac = try await pair(macs, with: management)
        try await waitUntil { management.errorMessage != nil }
        #expect(management.managementPort == nil)

        occupied.task.cancel()
        _ = await occupied.task.result
        try await waitForObservation { management.managementPort != nil }
        #expect(management.errorMessage == nil)
        let reply = try await HostLink.send(.unpair, to: occupied.endpoint, key: mac.pairing.symmetricKey, identity: mac.id.uuidString)
        guard case .unpaired = reply else {
            Issue.record("Expected the recovered listener to acknowledge the unpair request, got \(reply)")
            return
        }
        await management.shutDown()
        await macs.shutDown()
    }

    @Test func shortServiceRunsBackOffUntilAServiceStaysUp() {
        var previous: Duration?
        for seconds in [1, 2, 4, 8, 16, 32, 60, 60] {
            let delay = HostLink.serviceRetryDelay(afterRunningFor: .zero, previousDelay: previous)
            #expect(delay == .seconds(seconds))
            previous = delay
        }
        #expect(HostLink.serviceRetryDelay(afterRunningFor: .seconds(60), previousDelay: previous) == .seconds(1))
    }

    private let localNetworkDenial = "macOS denied local network access. Allow XcodeHomeRunner, or the app that ran xcode-runner, "
        + "in System Settings > Privacy & Security > Local Network."

    @Test func findingAPairedMacReportsLocalNetworkDenialAtTimeout() async {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        func find(_ states: NetworkBrowser<Bonjour>.State...) async throws -> NWEndpoint {
            try await RemoteOperationClient.find(host, timeout: .milliseconds(100)) { stateChanged in
                for state in states { stateChanged(state) }
                defer { stateChanged(.cancelled) }
                try await Task.sleep(for: .seconds(60))
                throw HostLinkError.unexpectedReply
            }
        }

        let denied = NetworkBrowser<Bonjour>.State.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))
        let error = await #expect(throws: HostLinkError.self) { try await find(denied) }
        #expect(error == .localNetworkDenied)
        #expect(error?.localizedDescription == localNetworkDenial)
        let notFound = HostLinkError.unreachable("Coordinator was not found on the local network.")
        let offline = NetworkBrowser<Bonjour>.State.waiting(.posix(.ENETDOWN))
        await #expect(throws: notFound) { try await find(offline) }
        await #expect(throws: notFound) { try await find(denied, offline) }
        await #expect(throws: notFound) { try await find(denied, .ready) }
    }

    @Test func connectionReportsLocalNetworkDenialOnlyWhileWaiting() {
        let waiting = NetworkConnection<TLS>.State.waiting(.posix(.ENETDOWN))
        #expect(HostLink.localNetworkDenial(in: waiting, unsatisfiedReason: .localNetworkDenied) == .localNetworkDenied)
        #expect(HostLink.localNetworkDenial(in: waiting, unsatisfiedReason: .notAvailable) == nil)
        #expect(HostLink.localNetworkDenial(in: .ready, unsatisfiedReason: .localNetworkDenied) == nil)
        let policy = NWError.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
        #expect(HostLink.localNetworkDenial(in: .waiting(policy), unsatisfiedReason: nil) == .localNetworkDenied)
    }

    @Test func pairedMacStatusWhileBrowsingWaitsForLocalNetworkAccess() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = managedMac(at: root)
        defer { await closeAuditLogs(managed) }
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let mac = try await pair(macs, with: managed.management)
        try await waitForObservation { managed.management.managementPort != nil }
        await macs.checkStatus(of: mac.id, at: try local(managed.management.managementPort))
        #expect(macs.status(of: mac.id) == .online)

        macs.browsingStateChanged(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        #expect(macs.status(of: mac.id) == .checking)
        #expect(macs.endpoint(for: mac) == nil)
        #expect(macs.message == localNetworkDenial)
        await #expect(throws: HostLinkError.unreachable(localNetworkDenial)) {
            _ = try await macs.requestRunners(.hostName, from: mac.id)
        }
        macs.browsingStateChanged(.ready, discoveryTimeout: .zero)
        #expect(macs.message == nil)
        #expect(macs.status(of: mac.id) == .checking)
        try await waitUntil { macs.status(of: mac.id) == .notFound }
        await #expect(throws: HostLinkError.unreachable("\(mac.name) was not found on the local network.")) {
            _ = try await macs.requestRunners(.hostName, from: mac.id)
        }

        await managed.management.shutDown()
        await macs.shutDown()
    }

    @Test func browserDeniedLocalNetworkAccessIsReplaced() async throws {
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let started = Mutex(0)
        let ended = Mutex(0)
        let browsing = Task {
            await macs.maintainBrowsing(checkingAccessEvery: .milliseconds(20)) {
                // macOS denies the first browser. The second one waits for a network, and resumes by itself.
                let isFirst = started.withLock { $0 += 1; return $0 == 1 }
                defer { ended.withLock { $0 += 1 } }
                let denial = NWError.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
                macs.browsingStateChanged(.waiting(isFirst ? denial : .posix(.ENETDOWN)))
                try await Task.sleep(for: .seconds(60))
            }
        }
        try await waitUntil { started.withLock { $0 } == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(ended.withLock { $0 } == 1)
        macs.browsingStateChanged(.ready)
        #expect(macs.message == nil)

        browsing.cancel()
        await browsing.value
        await macs.shutDown()
    }

    @Test func browsingStoppedBeforeItsBrowserStartsStartsNone() async {
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let started = Mutex(false)
        let browsing = Task { await macs.maintainBrowsing { started.withLock { $0 = true } } }
        // The main actor runs this after the browsing has created the task for its browser, and before that task.
        let stopping = Task { browsing.cancel() }
        await stopping.value
        await browsing.value
        #expect(!started.withLock { $0 })
        await macs.shutDown()
    }

    @Test func aPairedMacWaitsForBonjourBeforeShowingAWarning() async throws {
        let store = MemorySecretStore()
        let coordinator = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        try store.write(JSONEncoder().encode([coordinator]))
        let pairing = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        let window = ClientWindowModel(pairing: pairing, pane: .mac)
        let panes = try #require(window.panes)
        let pane = panes.mac
        let repositories = panes.repositories(.privateRunners)
        #expect(panes.environments.waitingForSettings && repositories.waitingForSettings)
        #expect(pane.connection?.status == .checking)
        #expect(window.waitingForCoordinator)
        #expect(window.sidebarGroups.last?.rows.last?.status == nil)
        pairing.browsingStateChanged(.ready, discoveryTimeout: .zero)
        #expect(pane.connection?.status == .checking)
        try await waitUntil { pane.connection?.status == .notFound }
        #expect(!panes.environments.waitingForSettings && !repositories.waitingForSettings)
        #expect(!window.waitingForCoordinator)
        #expect(window.sidebarGroups.last?.rows.last?.status?.warning == PairedMacs.Status.notFound.title)
        await pairing.shutDown()
    }

    @Test func clientWindowUpdatesUnselectedRunnersAndKeepsItsDataAndEdits() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root)
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(coordinator, runner) }
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let mac = try await pair(coordinator.managedMacs, with: runner.management)
        let shown = try await pair(client, with: coordinator.management, access: .admin)
        defer {
            await runner.management.shutDown()
            await coordinator.management.shutDown()
            await coordinator.managedMacs.shutDown()
            await client.shutDown()
        }
        try await waitForObservation { runner.management.managementPort != nil && coordinator.management.ports[shown.id] != nil }
        runner.sampleResources()
        runner.sampleResources()
        await coordinator.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        await client.checkStatus(of: shown.id, at: try local(coordinator.management.ports[shown.id]))
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.build)))
        let run = HostRun(operation: operation, client: shown.pairing)
        coordinator.operations.history.begin(run)

        // Close before the main actor delivers the selection change.
        let closed = ClientWindowModel(pairing: client, pane: .general)
        closed.start()
        #expect(closed.loadingInventory)
        closed.pane = .runs
        #expect(closed.loadingRuns(in: []))
        closed.stop()
        #expect(!closed.loadingInventory && !closed.loadingRuns(in: []))

        let window = ClientWindowModel(pairing: client, pane: .environments)
        let panes = try #require(window.panes)
        panes.environments.selectedEnvironment = .shared(.environment)
        let pane = panes.runner(mac.id)
        pane.draft?.runnerLabels = "edited"
        runner.runnerScanError = "Unreadable"
        window.start()
        defer { window.stop() }
        try await waitUntil {
            window.inventory(for: shown.id)?.last?.id == mac.id && window.browser.report?.runs.first?.id == run.id &&
                window.sidebarGroups.last?.rows.last?.status?.warning?.contains("Could not check GitHub runners.") == true
        }
        #expect(closed.browser.report == nil)
        #expect(closed.inventory(for: shown.id) == nil)
        #expect(pane.report?.runnerScanError == "Unreadable")
        #expect(pane.draft?.runnerLabels == "edited")
        window.pane = .settings(.managedMac(mac.id))
        try await waitUntil { pane.resourceHistory.samples == runner.resourceHistory.samples }
        window.pane = .runs
        #expect(window.inventory(for: shown.id)?.last?.id == mac.id)
        window.pane = .settings(.runners)
        #expect(window.browser.report?.runs.first?.id == run.id)
        window.pane = .settings(.environments)
        #expect(window.panes?.environments.selectedEnvironment == .shared(.environment))
        #expect(window.panes?.runner(mac.id).resourceHistory.samples == runner.resourceHistory.samples)
        runner.runnerScanError = nil
        window.refresh()
        try await waitUntil { pane.report?.runnerScanError == nil }

        window.stop()
        #expect(window.inventory(for: shown.id)?.last?.id == mac.id)
        #expect(window.browser.report?.runs.first?.id == run.id)
        let last = window.inventory(for: shown.id)
        await coordinator.management.shutDown()
        window.start()
        window.refresh()
        // A check of the coordinator that was under way when it stopped fails in another way than the reads that begin
        // afterwards. Its message stays beside theirs until the next check replaces it.
        try await waitUntil {
            window.inventoryFailure != nil && window.browser.failure != nil && !pane.isOnline && window.issues.count == 1
        }
        #expect(window.inventory(for: shown.id) == last)
        #expect(window.lastUpdate != nil)
        #expect(window.sidebarGroups.last?.rows.last?.status == nil)
        #expect(window.browser.report?.runs.first?.id == run.id)
        #expect(pane.report != nil && !pane.canSave)
    }

    @Test func aFailedCapacityReadLetsTheCoordinatorsReportReplaceTheLastSample() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root)
        defer { await closeAuditLogs(coordinator) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let runner = UUID()
        let fails = Mutex(false)
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            var slots = RunnerSlots(state: .paused)
            switch request {
            case .settings(.read):
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
            case .macs(.read): break
            case .macs(.remove): return try await reply(.refused("Could not remove Runner"))
            case .macs(.listRunners):
                if fails.withLock({ $0 }) { return try await reply(.refused("Capacity unavailable")) }
                slots = RunnerSlots(state: .unknown, reason: "Timed out")
            case .runs: return try await reply(.runs(RunReport(runs: [])))
            default: throw HostLinkError.unexpectedReply
            }
            var report = await coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)
            report.macs = [.init(id: runner, name: "Runner", status: .online, settings: nil, readAt: nil)]
            report.runnerMacs.append(.init(id: runner, name: "Runner", slots: slots))
            try await reply(.macs(report))
        }
        defer { server.task.cancel(); await pairing.shutDown() }
        let window = ClientWindowModel(pairing: pairing, pane: .runners)
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        window.start()
        defer { window.stop() }
        try await waitUntil { window.sidebarGroups.last?.rows.last?.status?.warning == "Could not check runner capacity." }
        let pane = try #require(window.panes?.runner(runner))
        pane.remove()
        try await waitUntil { !pane.isRemoving }
        #expect(pane.removalError == "Could not remove Runner")
        #expect(window.issues.isEmpty)
        fails.withLock { $0 = true }
        window.refresh()
        try await waitUntil { window.inventoryFailure != nil }
        await pairing.refresh(shown.id)
        #expect(window.inventory(for: shown.id)?.last?.slots.state == "paused")
        #expect(window.sidebarGroups.last?.rows.last?.status == nil)
        #expect(window.inventoryFailure?.contains("Capacity unavailable") == true)
        fails.withLock { $0 = false }
        window.refresh()
        try await waitUntil { window.inventoryFailure == nil }
        #expect(window.inventory(for: shown.id)?.last?.slots.state == "unknown")
        window.stop()
        await pairing.refresh(shown.id)
        #expect(window.inventory(for: shown.id)?.last?.slots.state == "paused")
    }

    func runnerPane(
        for runner: HostSettingsModel, paired: Bool, macs: PairedMacs
    ) async throws -> (MacPaneModel, @MainActor () async throws -> Void) {
        await runner.configureDefaultPool()
        await runner.refreshPoolStatus()
        let pane: MacPaneModel
        if paired {
            let mac = try await pair(macs, with: runner.management)
            try await waitForObservation { runner.management.managementPort != nil }
            await macs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
            pane = MacPaneModel(macs: macs, id: mac.id, removed: {})
        } else {
            pane = MacPaneModel(settings: runner)
        }
        func refresh() async throws {
            await runner.refreshPoolStatus()
            if let mac = pane.listedMac {
                await macs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
            }
        }
        return (pane, refresh)
    }

    func pairedClient(host: PairedMac, store: MemorySecretStore = .init()) throws -> PairedMacs {
        try store.write(JSONEncoder().encode([host]))
        return PairedMacs(store: store, name: "Client", role: .client, browses: false)
    }

    /// Stands in for `xcode-runner` on a runner: prints how the runner ran it and leaves a log and a result bundle. `test`
    /// runs until the runner stops it.
    func operationTool(at root: URL) throws -> URL {
        let tool = root.appending(path: "xcode-runner")
        try Data(#"""
        #!/bin/bash
        output=${2#--output-directory=}
        mkdir -p "$output/Job/Results.xcresult"
        echo "the log of $PWD" > "$output/Job/xcodebuild.log"
        echo "the results" > "$output/Job/Results.xcresult/Info.plist"
        if [ -f "bundle-with-alias" ]; then
            ln -s Info.plist "$output/Job/Results.xcresult/InfoAlias"
            exit 0
        fi
        if [ -f "$XCODE_RUNNER_HOST_ROOT/invalid-detached-result" ]; then
            ln -s Results.xcresult "$output/Job/Invalid.xcresult"
        fi
        if [ -f "block-cleanup" ]; then
            touch "$output/Job/CleanupBlocked"
            chflags uchg "$output/Job/CleanupBlocked" || exit 1
        fi
        if [ "$XCODE_RUNNER_REPOSITORY_INPUT" = 1 ]; then
            /usr/bin/python3 -c 'import sys, json; data = json.load(sys.stdin); print(data["variables"]["REGION"], data["secrets"]["API_KEY"])' || exit 1
        fi
        echo "arguments: $*"
        echo "xcconfig: $XCODE_XCCONFIG_FILE"
        if [[ $XCODE_XCCONFIG_FILE == */SwiftBatching.xcconfig ]]; then
            grep -Fx 'OTHER_SWIFT_FLAGS = -driver-batch-count 9 $(inherited)' "$XCODE_XCCONFIG_FILE"
        fi
        echo "cache namespace: $XCODE_RUNNER_CLIENT_CACHE_NAMESPACE"
        echo "Cache hit"
        echo "note: 243 hits / 268 cacheable tasks (91%)"
        echo "checkout root: $XCODE_RUNNER_CLIENT_CHECKOUT"
        echo "runner storage: $XCODE_RUNNER_HOST_STORAGE_DIRECTORY"
        echo "directory: $PWD"
        echo "folder: $(basename "$(dirname "$PWD")")"
        echo "files: $(find .. \( -type f -o -type l \) | sort | tr '\n' ' ')"
        if [ -L ../link ]; then echo "link: $(readlink ../link)"; fi
        if [ -f ../changed ]; then echo "contents: $(cat ../changed)"; fi
        if [ "$1" = test ]; then
            trap 'kill "$!" 2>/dev/null; wait "$!"; touch "$XCODE_RUNNER_HOST_ROOT/stopped"; exit 143' TERM
            if [ -f "$XCODE_RUNNER_HOST_ROOT/spawn-detached" ]; then
                /usr/bin/python3 -c '
        import os, pathlib, signal, time
        os.setsid()
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        pathlib.Path(os.environ["XCODE_RUNNER_HOST_ROOT"], "detached-pid").write_text(str(os.getpid()))
        time.sleep(25)
        ' </dev/null >/dev/null 2>&1 &
            fi
            echo started
            if [ -f "$XCODE_RUNNER_HOST_ROOT/exit-with-detached" ]; then
                sleep 3
                exit 3
            fi
            sleep 600 &
            wait $!
        fi
        echo "Log: $output/Job/xcodebuild.log"
        exit 3
        """#.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path(percentEncoded: false))
        return tool
    }

    func git(_ arguments: String..., in directory: URL) async throws {
        try await runFixtureTool("/usr/bin/git", ["-C", directory.path(percentEncoded: false),
            "-c", "user.name=Test", "-c", "user.email=test@example.com"] + arguments)
    }

    /// A coordinator that a paired Mac paired with, and a checkout on the paired Mac with a file for each state that Git
    /// knows.
    func hostAndCheckout(
        at root: URL, operationKeepaliveTimeout: Duration = RemoteOperation.keepaliveTimeout,
        githubRepository: GitHubRepository? = nil, github: ((HostInstallation) -> GitHubHostSettings)? = nil,
        activities: RunActivityCounter = RunActivityCounter(),
        repositoryStore: ((Int) -> any SecretStore)? = nil
    ) async throws -> (host: HostSettingsModel, storage: HostInstallation.Storage, shown: PairedMac, endpoint: NWEndpoint, checkout: URL) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        if let githubRepository {
            try GitHubHostConfiguration(repositories: [githubRepository])
                .save(to: installation.hostRoot.appending(path: "github-host.json"))
        }
        let host = managedMac(at: root, github: github, operationTool: try operationTool(at: root),
                              operationKeepaliveTimeout: operationKeepaliveTimeout, activities: activities, repositoryStore: repositoryStore)
        let storage = try installation.initializeStorage()
        host.storageDidBecomeAvailable(storage)
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await pair(client, with: host.management)
        try await waitForObservation { host.management.ports[shown.id] != nil }

        return (host, storage, shown, try local(host.management.ports[shown.id]), try await makeCheckout(at: root, githubRepository: githubRepository))
    }

    func makeCheckout(at root: URL, githubRepository: GitHubRepository? = nil) async throws -> URL {
        let checkout = root.appending(path: "Project")
        try FileManager.default.createDirectory(at: checkout.appending(path: "App"), withIntermediateDirectories: true)
        try await git("init", "--quiet", in: checkout)
        if let githubRepository {
            try await git("remote", "add", "origin", "git@github.com:\(githubRepository.fullName.lowercased()).git", in: checkout)
            try await git("config", "--local", "url.git@fixture-alias:.insteadOf", "git@github.com:", in: checkout)
        }
        for name in ["App/committed", "App/changed", "App/deleted", ".gitignore"] {
            try Data((name == ".gitignore" ? "ignored\n" : "committed\n").utf8).write(to: checkout.appending(path: name))
        }
        try FileManager.default.createSymbolicLink(atPath: checkout.appending(path: "App/link").path(percentEncoded: false), withDestinationPath: "committed")
        try await git("add", ".", in: checkout)
        try await git("commit", "--quiet", "--message", "Files", in: checkout)
        try Data("changed\n".utf8).write(to: checkout.appending(path: "App/changed"))
        try FileManager.default.removeItem(at: checkout.appending(path: "App/deleted"))
        try Data().write(to: checkout.appending(path: "App/untracked"))
        try Data().write(to: checkout.appending(path: "App/ignored"))
        // Git lists no folder without files, and a command can run in one.
        try FileManager.default.createDirectory(at: checkout.appending(path: "App/Empty"), withIntermediateDirectories: true)
        return checkout
    }

    /// The folders that operations leave on a runner.
    func remoteFolders(in storage: HostInstallation.Storage) -> [String] {
        [storage.workDirectory, storage.buildDirectory].flatMap {
            (try? FileManager.default.contentsOfDirectory(atPath: $0.appending(path: "Remote").path(percentEncoded: false))) ?? []
        }
    }

    @Test func mismatchedConnectionsNeverSendOrHandleRequests() async throws {
        let key = SymmetricKey(size: .bits256)
        let (server, endpoint) = try await listener(key: key) { _, _, _ in
            Issue.record("A mismatched connection reached the request handler.")
        }
        defer { server.cancel() }
        for offset in [-1, 1] {
            let expected: VersionMismatch = offset < 0 ? .newer : .older
            await #expect(throws: HostLinkError.incompatible(expected)) {
                try await HostLink.exchange(with: endpoint, key: key, identity: "listener", version: HostLink.version + offset) { _ in
                    Issue.record("The sender was allowed to start a mismatched request.")
                }
            }
        }
    }

    @Test func aMacWhoseVersionIsNotReadSaysWhichOneToUpdate() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinatorStore = MemorySecretStore()
        let managed = managedMac(at: root)
        defer { await closeAuditLogs(managed) }
        let management = managed.management
        let macs = PairedMacs(store: coordinatorStore, name: "Coordinator", role: .coordinator, browses: false)
        let mac = try await pair(macs, with: management)
        try await waitForObservation { management.managementPort != nil }
        let endpoint = try local(management.managementPort)

        let beforeUpdate = coordinatorStore.read()
        let updated = PairedMacs(
            store: coordinatorStore, name: "Coordinator", role: .coordinator, browses: false, version: HostLink.version + 1
        )
        await updated.checkStatus(of: mac.id, at: endpoint)
        #expect(updated.status(of: mac.id) == .incompatible(.older))
        #expect(management.versionMismatches == [mac.id: .newer])
        #expect(updated.settings[mac.id]?.report == nil)

        let outdated = PairedMacs(
            store: coordinatorStore, name: "Coordinator", role: .coordinator, browses: false, version: HostLink.version - 1
        )
        await outdated.checkStatus(of: mac.id, at: endpoint)
        #expect(outdated.status(of: mac.id) == .incompatible(.newer))
        #expect(management.versionMismatches == [mac.id: .older])
        #expect(outdated.settings[mac.id]?.report == nil)
        let window = serviceWindow(managed, pane: .mac)
        #expect(window.issues.first?.contains("Update") == true)
        #expect(window.panes?.mac.isOnline == true && window.panes?.mac.canChooseFiles == true)
        #expect(coordinatorStore.read() == beforeUpdate && management.clientGrant == nil)

        // The pairing is kept, so the Macs connect again once the coordinator is updated.
        await macs.checkStatus(of: mac.id, at: endpoint)
        #expect(macs.status(of: mac.id) == .online)
        #expect(management.versionMismatches.isEmpty)

        // A Mac that waits to pair with such a version is listed with the reason, and does not pair.
        macs.discoverPairableMacs()
        macs.pairableMacsChanged([
            .init(id: "waiting", name: "Waiting", endpoint: endpoint, version: HostLink.version - 1),
        ])
        #expect(macs.waitingMacs == [WaitingMac(id: "waiting", name: "Waiting", mismatch: .older)])
        await #expect(throws: HostLinkError.incompatible(.older)) { try await macs.pair(with: "waiting") }
        // A Mac that waits refuses a Mac of such a version that asks without having listed it.
        let other = HostManagement(store: MemorySecretStore(), name: "Other", advertises: false)
        let waiting = try await waitToPair(other)
        await #expect(throws: HostLinkError.refused("Other runs a newer version of XcodeHomeRunner. Update Coordinator to pair.")) {
            try await outdated.pair(at: waiting)
        }
        await #expect(throws: HostLinkError.refused("Coordinator runs a newer version of XcodeHomeRunner. Update Other to pair.")) {
            try await updated.pair(at: waiting)
        }
        #expect(other.coordinator == nil)
        await other.shutDown()

        await management.shutDown()
        await macs.shutDown()
        await updated.shutDown()
        await outdated.shutDown()
    }

    @Test func aMacRefusesAPairingRequestForAnotherRole() async throws {
        let management = HostManagement(store: MemorySecretStore(), name: "Managed", advertises: false)
        let coordinator = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let endpoint = try await waitToPair(management, as: .client)

        await #expect(throws: HostLinkError.refused("Managed is waiting for an Admin or Developer pairing.")) {
            try await coordinator.pair(at: endpoint)
        }
        #expect(management.coordinator == nil)
        #expect(management.clients.isEmpty)
        // The person opened the Mac to clients, so it keeps waiting for one.
        #expect(management.pairingWindow?.role == .client)
        #expect(management.pairingWindow?.request == nil)

        await management.shutDown()
    }

    @Test func removalReportsAMacThatCouldNotForgetThePairing() async throws {
        let managedStore = MemorySecretStore()
        let management = HostManagement(store: managedStore, name: "Managed", advertises: false)
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let mac = try await pair(macs, with: management)
        try await waitForObservation { management.managementPort != nil }
        await macs.checkStatus(of: mac.id, at: try local(management.managementPort))
        managedStore.failWrites(with: CocoaError(.fileWriteNoPermission))

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = HostSettingsModel(installation: HostInstallation(homeDirectory: root), managedMacs: macs, installedXcodes: { [] })
        defer { await closeAuditLogs(settings) }
        let window = serviceWindow(settings, pane: .managedMac(mac.id))
        let pane = try #require(window.panes?.runner(mac.id))
        pane.remove()
        try await waitUntil { !pane.isRemoving }
        #expect(window.pane == .settings(.mac))
        #expect(macs.macs.isEmpty)
        #expect(macs.message?.contains("Managed could not remove the pairing") == true)
        window.pane = .settings(.general)
        macs.reload()
        #expect(window.noticePairing.removalNotice?.contains("In General on Managed, turn on Coordinator and choose Stop Management.") == true)
        window.noticePairing.dismissRemovalNotice()
        #expect(window.noticePairing.removalNotice == nil)
        #expect(macs.message?.contains("Managed could not remove the pairing") == true)
        #expect(management.coordinator?.id == mac.id)

        await management.shutDown()
        await macs.shutDown()
    }

    @Test func refusingAPairingRequestStopsWaitingToPair() async throws {
        let management = HostManagement(store: MemorySecretStore(), name: "Managed", advertises: false)
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let endpoint = try await waitToPair(management)
        let pairing = Task { try await macs.pair(at: endpoint) }
        try await waitForObservation { management.pairingWindow?.request?.code != nil }

        management.refusePairing()
        await #expect(throws: HostLinkError.refused("Managed did not allow the pairing.")) { try await pairing.value }
        #expect(management.pairingWindow == nil)
        #expect(management.pairingMessage(for: .coordinator) == "You did not allow Coordinator to manage this Mac.")
        #expect(management.pairingMessage(for: .client) == nil)
        #expect(management.coordinator == nil)
        #expect(macs.macs.isEmpty)

        await management.shutDown()
    }

    @Test func aCoordinatorThatLeavesAfterConfirmingStopsPairing() async throws {
        let management = HostManagement(store: MemorySecretStore(), name: "Managed", advertises: false)
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let endpoint = try await waitToPair(management)
        let pairing = Task { try await macs.pair(at: endpoint) }
        try await waitForObservation { macs.codeConfirmation != nil && management.pairingWindow?.request?.code != nil }
        macs.confirmCode()
        // Lets the confirmation arrive before the coordinator leaves.
        try await Task.sleep(for: .milliseconds(200))

        pairing.cancel()
        try await waitForObservation { management.pairingWindow == nil }
        #expect(management.pairingMessage == "Pairing stopped because Coordinator did not finish pairing.")
        management.allowPairing()
        #expect(management.coordinator == nil)

        await management.shutDown()
    }

    @Test func aNonceThatDoesNotMatchItsCommitmentIsRefusedAndStopsPairing() async throws {
        let management = HostManagement(store: MemorySecretStore(), name: "Managed", advertises: false)
        let client = pairingConnection(to: try await waitToPair(management))

        try await client.send(beginPairing("Someone"))
        _ = try await client.receive()
        let metadata = try #require(client.connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)
        #expect(sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata.securityProtocolMetadata) == .TLSv13)
        try await client.send(PairingRequest.reveal(nonce: Data(repeating: 2, count: 32)))
        guard case .refused(let message) = try await client.receive() else {
            Issue.record("The Mac did not refuse the changed nonce.")
            return
        }
        #expect(message == "Managed could not verify the pairing request.")
        try await waitForObservation { management.pairingWindow == nil }
        #expect(management.pairingMessage == "Pairing stopped because Someone did not finish pairing.")

        await management.shutDown()
    }

    @Test func aMacTakesOnePairingRequestAtATime() async throws {
        let management = HostManagement(store: MemorySecretStore(), name: "Managed", advertises: false)
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let endpoint = try await waitToPair(management)
        let first = pairingConnection(to: endpoint)
        try await first.send(beginPairing("First"))
        _ = try await first.receive()

        await #expect(throws: HostLinkError.refused("Managed is confirming another pairing.")) { try await macs.pair(at: endpoint) }
        #expect(management.pairingWindow?.request?.requesterName == "First")

        await management.shutDown()
    }

    @Test func theCoordinatorPairsOnlyAfterThePersonConfirmsTheCode() async throws {
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        // Someone who answers in place of the Mac can prove the key it agreed, and says it paired right away.
        let tls = try HostLink.serverTLS()
        let impostor = try NetworkListener { tls }
        let ports = AsyncStream<NWEndpoint.Port>.makeStream()
        let answered = AsyncStream<Void>.makeStream()
        impostor.onStateUpdate { listener, state in
            if case .ready = state, let port = listener.port { ports.continuation.yield(port) }
        }
        let serving = Task {
            try await impostor.run { connection in
                let messages = HostLink.Messages<PairingReply, PairingRequest>(connection: connection, limit: HostLink.pairingMessageLimit)
                guard case .begin(let publicKey, _, let pairingID, let requesterName, let role, let version, _)
                        = try await messages.receive() else { return }
                let result = try XWingMLKEM768X25519.PublicKey(rawRepresentation: publicKey).encapsulate()
                let hostID = UUID()
                try await messages.send(.encapsulation(result.encapsulated, name: "Impostor", hostID: hostID, version: version))
                guard case .reveal(let nonce) = try await messages.receive() else { return }
                let agreement = try PairingAgreement(
                    secret: result.sharedSecret, binding: HostLink.channelBinding(connection),
                    publicKey: publicKey, nonce: nonce, encapsulation: result.encapsulated, pairingID: pairingID,
                    requesterName: requesterName, role: role, version: version, macName: "Impostor", hostID: hostID
                )
                try await messages.send(.paired(agreement.proof(from: .mac)))
                answered.continuation.yield()
                _ = try await messages.receive()
            }
        }
        var readyPorts = ports.stream.makeAsyncIterator()
        let endpoint = try local(await readyPorts.next())
        let pairing = Task { try await macs.pair(at: endpoint) }
        var answers = answered.stream.makeAsyncIterator()
        await answers.next()
        try await waitForObservation { macs.codeConfirmation != nil }

        try await Task.sleep(for: .milliseconds(200))
        #expect(macs.macs.isEmpty)
        #expect(macs.codeConfirmation?.isConfirmed == false)

        pairing.cancel()
        _ = await pairing.result
        serving.cancel()
    }

    @Test func pairingTheSameMacAgainReplacesItsEarlierPairing() async throws {
        let management = HostManagement(store: MemorySecretStore(), name: "Managed", advertises: false)
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)

        _ = try await pair(macs, with: management)
        await management.stopManagement()
        let second = try await pair(macs, with: management)
        #expect(macs.macs == [second])
        #expect(management.coordinator?.id == second.id)

        await management.shutDown()
        await macs.shutDown()
    }

    @Test func aClientThatPairsAgainReplacesItsEarlierEntry() async throws {
        let store = MemorySecretStore()
        let host = HostManagement(store: store, name: "Studio", advertises: false)
        func client(_ id: UUID?) -> PairedMacs {
            PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false, clientID: id)
        }
        // Another Mac of the same name, and two Macs that have not updated and send no ID.
        let laptop = client(UUID()), namesake = client(UUID()), older = client(nil), alsoOlder = client(nil)
        var kept: [HostPairing.ID] = []
        for other in [namesake, older, alsoOlder] { kept.append(try await pair(other, with: host).id) }
        let original = try await pair(laptop, with: host)
        try await waitForObservation { host.ports[original.id] != nil }

        // The paired Macs do not find the coordinator on the network, so only they forget their pairings.
        await laptop.remove(original.id)
        await older.remove(kept[1])
        #expect(laptop.macs.isEmpty && older.macs.isEmpty)
        #expect(host.clients.map(\.id) == kept + [original.id])

        let replacement = try await pair(laptop, with: host)
        #expect(host.clients.map(\.id) == kept + [replacement.id])
        #expect(host.ports[original.id] == nil)
        // A coordinator cannot tell a paired Mac that sends no ID from another, so that client's earlier entry stays.
        let added = try await pair(older, with: host)
        #expect(host.clients.map(\.id) == kept + [replacement.id, added.id])
        #expect(HostManagement(store: store, name: "Studio", advertises: false).clients == host.clients)

        // A pairing that the coordinator could not save replaces nothing, and the coordinator keeps accepting the earlier one.
        try await waitForObservation { host.ports[replacement.id] != nil }
        await laptop.remove(replacement.id)
        store.failWrites(with: CocoaError(.fileWriteNoPermission))
        let endpoint = try await waitToPair(host, as: .client)
        let unsaved = Task { try await laptop.pair(at: endpoint) }
        try await waitForObservation { laptop.codeConfirmation != nil && host.pairingWindow?.request?.code != nil }
        laptop.confirmCode()
        host.allowPairing()
        await #expect(throws: HostLinkError.refused("Studio could not save the pairing.")) { try await unsaved.value }
        #expect(host.clients.map(\.id) == kept + [replacement.id, added.id])
        #expect(host.ports[replacement.id] != nil)
        #expect(host.errorMessage(for: .client)?.contains("Could not save the pairing") == true)
        #expect(host.errorMessage(for: .coordinator) == nil)

        await host.shutDown()
        for paired in [laptop, namesake, older, alsoOlder] { await paired.shutDown() }
    }

    @Test func aClientStopsPairingOnceAnotherProcessPairedIt() async throws {
        let host = HostManagement(store: MemorySecretStore(), name: "Studio", advertises: false)
        // Two processes of one client, the app and a command, that both read an empty Keychain before they ask.
        let id = UUID(), keychain = MemorySecretStore(), saved = MemorySecretStore()
        let first = PairedMacs(store: saved, name: "Laptop", role: .client, browses: false, clientID: id)
        let second = PairedMacs(store: keychain, name: "Laptop", role: .client, browses: false, clientID: id)
        let paired = try await pair(first, with: host)
        try await waitForObservation { host.ports[paired.id] != nil }

        let endpoint = try await waitToPair(host, as: .client)
        let pairing = Task { try await second.pair(at: endpoint) }
        try await waitForObservation { second.codeConfirmation != nil && host.pairingWindow?.request?.code != nil }
        // The first process saves its pairing while the second shows its code.
        try keychain.write(try #require(saved.read()))
        second.confirmCode()
        host.allowPairing()
        // The coordinator would replace the pairing that the first process uses, so the second one sends no confirmation.
        await #expect(throws: HostSettingsError.self) { try await pairing.value }
        try await waitForObservation { host.pairingWindow == nil }
        #expect(host.clients.map(\.id) == [paired.id])
        #expect(host.ports[paired.id] != nil)

        await host.shutDown()
        await first.shutDown()
        await second.shutDown()
    }

    @Test func aClientsIDStaysTheSameForItsMacAndInstallation() throws {
        let installation = HostInstallation()
        let own = try #require(installation.clientID)
        #expect(own == installation.clientID)

        func id(machine: UInt8 = 1, volume: String? = "A", home: String = "/Users/tester") -> UUID {
            HostInstallation.clientID(
                machine: [UInt8](repeating: machine, count: 16), volume: volume,
                hostRoot: HostInstallation(homeDirectory: URL(filePath: home)).hostRoot
            )
        }
        #expect(id() == id())
        // A copy of the Keychain on another Mac, and another system or user on this Mac, are other clients.
        #expect(Set([id(), id(machine: 2), id(volume: "B"), id(volume: nil), id(home: "/Users/other")]).count == 5)
    }

    @Test(arguments: [false, true])
    func cancellingBeforeIOLeavesTheConnectionUnstarted(sending: Bool) async throws {
        let management = HostManagement(store: MemorySecretStore(), name: "Managed", advertises: false)
        defer { await management.shutDown() }
        let client = pairingConnection(to: try await waitToPair(management))
        let operation = Task {
            if sending {
                try await client.send(.reveal(nonce: Data()))
            } else {
                _ = try await client.receive()
            }
        }
        operation.cancel()
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(client.connection.state == .setup)
    }

    @Test func pairingRejectsAnOversizedMessageBeforeReadingItsBody() async throws {
        let management = HostManagement(store: MemorySecretStore(), name: "Managed", advertises: false)
        let client = pairingConnection(to: try await waitToPair(management))
        await #expect(throws: HostLinkError.messageTooLarge(limit: HostLink.pairingMessageLimit)) {
            try await client.send(.reveal(nonce: Data(count: HostLink.pairingMessageLimit)))
        }
        try await client.connection.send(Data(repeating: 0xff, count: 4))
        await #expect(throws: NWError.self) {
            try await HostLink.within(.seconds(2)) { try await client.receive() }
        }
        #expect(management.pairingWindow?.request == nil)
        await management.shutDown()
    }

    @Test func pairingAndManagementRefuseTLS12() async throws {
        let management = HostManagement(store: MemorySecretStore(), name: "Managed", advertises: false)
        let pairing = try await waitToPair(management)
        let (server, endpoint) = try await listener(key: SymmetricKey(size: .bits256)) { _, _, _ in
            Issue.record("A TLS 1.2 client reached the request handler.")
        }
        defer { server.cancel() }
        for address in [pairing, endpoint] {
            let connection = NetworkConnection(to: address) {
                TLS().version(max: .TLSv12).peerAuthentication(.none)
            }
            await #expect(throws: NWError.self) {
                try await HostLink.within(HostLink.requestTimeout) {
                    try await connection.send(Data([1]))
                }
            }
        }
        await management.shutDown()
    }

    @Test func packageAndCompilerPayloadsUseBinaryEncoding() async throws {
        let key = SymmetricKey(size: .bits256)
        let data = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0) })
        let object = CacheKey(.object, hashing: data)
        let (server, endpoint) = try await listener(key: key) { request, reply, _ in
            switch request {
            case .packageData(let received):
                try await reply(.packageData(received))
            case .compilerCache(.upload(let id, let received)) where id == object:
                try await reply(.compilerCache(.data(received)))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.cancel() }
        let connection = NetworkConnection(to: endpoint) { HostLink.clientTLS() }
        try await HostLink.authenticate(connection, key: key, identity: "listener", as: .client)
        let messages = HostLink.Messages<HostLinkRequest, HostLinkReply>(authenticated: connection)
        for request in [HostLinkRequest.packageData(data), .compilerCache(.upload(object, CompilerPayload(data)))] {
            #expect(request.isChunk)
            try await messages.send(request, isChunk: request.isChunk)
            let header = try await connection.receive(exactly: 4).content
            let count = header.reduce(0) { $0 << 8 | Int($1) }
            let bytes = try await connection.receive(exactly: count).content
            #expect(bytes.count < data.base64EncodedData().count)
            if case .compilerCache = request {
                let sent = try HostLink.payload(request, binary: true, limit: HostLink.messageLimit)
                #expect(sent.count < data.count)
                #expect(bytes.count < data.count)
            }
            let answer = try PropertyListDecoder().decode(HostLinkReply.self, from: bytes)
            switch (request, answer) {
            case (.packageData, .packageData(let returned)):
                #expect(returned == data)
            case (.compilerCache(.upload), .compilerCache(.data(let returned?))):
                #expect(returned.bytes == data)
            default: Issue.record("Expected the uploaded payload.")
            }
        }
    }

    @Test func compilerCompressionAccountsForTheLengthHeader() throws {
        var object = CompilerObject()
        object.blob.data = Data(repeating: 7, count: 42)
        let bytes = try object.serializedData()
        let encoder = PropertyListEncoder()
        let raw = try encoder.encode(["bytes": bytes])
        let sent = try encoder.encode(CompilerPayload(bytes))
        #expect(sent.count <= raw.count)
        #expect(try PropertyListDecoder().decode(CompilerPayload.self, from: sent).bytes == bytes)
    }

    @Test func compressedCompilerOutputsMustFitTheDeclaredSize() throws {
        let data = Data(repeating: 7, count: 65536)
        let encoded = try PropertyListEncoder().encode(CompilerPayload(data))
        let fields = try PropertyListDecoder().decode([String: Data].self, from: encoded)
        let payload = try #require(fields["lzfse"]).dropFirst(MemoryLayout<UInt32>.size)
        for size in [data.count - 1, data.count + 1, CacheKey.maxBytes + 1] {
            let header = withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) }
            let frame = try PropertyListEncoder().encode(["lzfse": header + payload])
            #expect(throws: HostLinkError.unexpectedReply) {
                try PropertyListDecoder().decode(CompilerPayload.self, from: frame)
            }
        }
    }

    @Test func managementAuthenticatesEachTLS13ConnectionBeforeReadingRequests() async throws {
        let key = SymmetricKey(size: .bits256)
        let handled = Mutex(0)
        let (server, endpoint) = try await listener(key: key) { _, reply, _ in
            handled.withLock { $0 += 1 }
            try await reply(.completed)
        }
        defer { server.cancel() }

        let first = NetworkConnection(to: endpoint) { HostLink.clientTLS() }
        try await HostLink.authenticate(first, key: key, identity: "listener", as: .client)
        let metadata = try #require(first.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)
        #expect(sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata.securityProtocolMetadata) == .TLSv13)
        let request = HostLinkRequest.settings(.read)
        typealias Client = HostLink.Messages<HostLinkRequest, HostLinkReply>
        let messages = Client(connection: first, limit: HostLink.messageLimit)
        try await messages.send(request)
        guard case .completed = try await messages.receive() else {
            Issue.record("Expected an authenticated reply.")
            return
        }

        let second = NetworkConnection(to: endpoint) { HostLink.clientTLS() }
        try await second.send(UInt8(1))
        _ = try await second.receive(exactly: 32)
        let oldBinding = try HostLink.channelBinding(first)
        #expect(try HostLink.channelBinding(second) != oldBinding)
        let oldProof = HMAC<SHA256>.authenticationCode(
            for: HostLink.Peer.client.proofInput(binding: oldBinding, identity: "listener"), using: key
        )
        try await second.send(Data(oldProof))
        await #expect(throws: NWError.self) {
            let replay = Client(connection: second, limit: HostLink.messageLimit)
            try await replay.send(request)
            return try await replay.receive()
        }
        #expect(handled.withLock { $0 } == 1)
    }

    /// Installs that a managed runner ran, each leaving a runner managed by the service as the installer does.
    actor Installs {
        private(set) var requests: [RunnerProvisioner.InstallationRequest] = []

        func install(_ request: RunnerProvisioner.InstallationRequest, in installation: HostInstallation, agentID: Int) throws {
            requests.append(request)
            let directory = try installation.runnersRoot().appending(path: request.runnerName)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let registration = #"{"agentId":\#(agentID),"agentName":"\#(request.runnerName)","gitHubUrl":"https://github.com/\#(request.repository.fullName)"}"#
            try Data(registration.utf8).write(to: directory.appending(path: ".runner"))
            try Data().write(to: directory.appending(path: ".xcode-runner-host"))
        }
    }

    /// An operation's output as the paired Mac received it.
    final class Output: Sendable {
        private let data = Mutex(Data())

        func append(_ output: Data) { data.withLock { $0.append(output) } }

        var text: String { data.withLock { String(decoding: $0, as: UTF8.self) } }
    }
}

@Observable final class RunActivityCounter: Sendable {
    private let counts = Mutex((started: 0, ended: 0))

    var started: Int { counts.withLock { $0.started } }
    var active: Int {
        access(keyPath: \.active)
        return counts.withLock { $0.started - $0.ended }
    }

    func begin() -> () -> Void {
        withMutation(keyPath: \.active) { counts.withLock { $0.started += 1 } }
        return {
            self.withMutation(keyPath: \.active) { self.counts.withLock { $0.ended += 1 } }
        }
    }
}
