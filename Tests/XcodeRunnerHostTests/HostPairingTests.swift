import AppKit
@testable import CompilerCacheKit
import ComputeKit
import CryptoKit
import Dispatch
import DistributionKit
import Foundation
import Network
import Observation
import ParameterStoreKit
import RunnerBuildKit
import SecretsManagerKit
import Security
import class SwiftUI.NSHostingController
import Synchronization
import Testing
import UserNotifications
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
    let minimumResolution = Duration.nanoseconds(1)
    private let readings = AsyncStream<Instant>.makeStream()
    var now: Instant {
        let value = state.withLock { $0.now }
        readings.continuation.yield(value)
        return value
    }
    let cancellations = AsyncStream<Instant>.makeStream()
    private let schedules = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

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
            self.cancellations.continuation.yield(deadline)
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
    private func waitToPair(_ management: HostManagement, as role: PairingRole = .coordinator) async throws -> NWEndpoint {
        switch role {
        case .coordinator: management.allowManagement()
        case .client: management.allowClient()
        }
        try await waitForObservation { management.pairingWindow?.port != nil }
        return try local(management.pairingWindow?.port)
    }

    /// A Mac that answers requests with `handle`, in place of a paired Mac's settings.
    private func listener(
        key: SymmetricKey, identity: String = "listener", version: Int = HostLink.version,
        handle: @escaping @Sendable (
            HostLinkRequest, _ reply: @escaping @Sendable (HostLinkReply) async throws -> Void,
            _ next: @escaping @Sendable () async throws -> HostLinkRequest
        ) async throws -> Void
    ) async throws -> (task: Task<Void, any Error>, endpoint: NWEndpoint) {
        let (ports, port) = AsyncStream<NWEndpoint.Port>.makeStream()
        let task = Task {
            try await HostLink.listen(
                key: key, identity: identity, version: version, advertising: nil, ready: { port.yield($0) }, connected: { _ in }, handle: handle
            )
        }
        var found = ports.makeAsyncIterator()
        return (task, try local(await found.next()))
    }

    /// Pairs the Macs as a person does after seeing the same code on both.
    private func pair(_ macs: PairedMacs, with management: HostManagement, access: MacAccess = .developer) async throws -> PairedMac {
        let endpoint = try await waitToPair(management, as: macs.role)
        let pairing = Task { try await macs.pair(at: endpoint, access: access) }
        try await waitForObservation { macs.codeConfirmation != nil && management.pairingWindow?.request?.code != nil }
        #expect(management.pairingWindow?.request?.access == access)
        #expect(macs.codeConfirmation?.code == management.pairingWindow?.request?.code)
        macs.confirmCode()
        management.allowPairing()
        return try await pairing.value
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
    private let xcode = InstalledXcode(
        developerDirectory: URL(filePath: "/Library/Developer", directoryHint: .notDirectory), version: "27.2", build: "27B48"
    )

    private func managedMac(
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
            var slots = RunnerSlots(state: "paused")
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
                slots = RunnerSlots(state: "unknown", reason: "Timed out")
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

    private func actionsCoordinator(
        at root: URL, repositories: [GitHubRepository] = [.init(id: 1, fullName: "owner/Project")]
    ) async throws -> HostSettingsModel {
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        try GitHubHostConfiguration(repositories: repositories).save(to: installation.hostRoot.appending(path: "github-host.json"))
        let credentials = MemorySecretStore()
        try credentials.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let listing = String(decoding: try JSONEncoder().encode(["repositories": repositories]), as: UTF8.self)
        let client = await GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: listing),
        ]).client
        let coordinator = managedMac(at: root) { installation in
            GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: credentials))
        }
        await coordinator.github.restore()
        return coordinator
    }

    nonisolated private static func workflow(attempt: Int, title: String? = nil) -> ActionRun {
        ActionRun(id: 42, name: "CI", displayTitle: title, runNumber: 7, runAttempt: attempt,
                  event: "push", headBranch: "main", headSha: "abc", status: "completed", conclusion: "success",
                  createdAt: .now, htmlUrl: URL(string: "https://github.com/owner/Project/actions/runs/42")!)
    }

    @Test func actionsKeepUpdatingWhenOnlyTheManagedRunnersReadFails() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await actionsCoordinator(at: root)
        defer { await closeAuditLogs(coordinator) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let reads = Mutex((lists: 0, jobs: 0))
        let firstList = AsyncStream<Void>.makeStream()
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read):
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                guard case .macs(.read(refreshing: nil)) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.refused("Inventory unavailable"))
            case .actions(_, nil):
                let count = reads.withLock { $0.lists += 1; return $0.lists }
                if count == 1 { for await _ in firstList.stream {} }
                let run = Self.workflow(attempt: 1, title: "Build \(count)")
                try await reply(.actionRuns([run], refreshAfter: count == 1 ? 0 : nil))
            case .actions(_, .some):
                let count = reads.withLock { $0.jobs += 1; return $0.jobs }
                if count == 3 { return try await reply(.refused("Jobs unavailable")) }
                let job = ActionJob(id: Int64(count), name: "Test", status: "completed",
                                    conclusion: "success", htmlUrl: nil, steps: nil)
                try await reply(.actionJobs([job], refreshAfter: count == 1 ? 0 : nil))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { firstList.continuation.finish(); server.task.cancel(); await pairing.shutDown() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        #expect(pairing.status(of: shown.id) == .unreachable("Inventory unavailable"))
        #expect(pairing.endpoint(for: shown) == server.endpoint)
        let window = ClientWindowModel(pairing: pairing)
        let browser = window.browser
        browser.source = .github
        browser.start(coordinator: .remote(pairing, shown), jobs: pairing.clientJobs)
        defer { browser.stop() }
        let sources = ActionsView.Source.selected(in: pairing.settings(of: shown.id)?.github)
        let source = try #require(sources.first)
        try await waitUntil { reads.withLock { $0.lists == 1 } }
        #expect(window.loadingRuns(in: sources))
        #expect(!window.waitingForCoordinator)
        firstList.continuation.finish()
        let id = RunBrowser.ID.github(source.id, 42)
        try await waitUntil { browser.actionPages[id]?.details.jobs?.first?.id == 2 }
        #expect(!window.loadingRuns(in: sources))
        let page = try #require(browser.actionPages[id])
        try await waitUntil { page.selection.run.displayTitle == "Build 2" }
        #expect(window.connectionFailure == "Inventory unavailable")
        #expect(window.jobReadFailure(for: page) == nil)

        browser.openedAction = page
        browser.refresh()
        try await waitUntil { page.details.failure != nil && page.selection.run.displayTitle == "Build 3" }
        #expect(page.details.jobs?.first?.id == 2)
        #expect(window.jobReadFailure(for: page) == "Jobs unavailable")

        // Try Again on the job page refreshes this same attempt without a new status read.
        browser.refresh()
        try await waitUntil { page.details.jobs?.first?.id == 4 && page.selection.run.displayTitle == "Build 4" }
        #expect(window.connectionFailure == "Inventory unavailable")
        #expect(window.jobReadFailure(for: page) == nil)
    }

    @Test func openedWorkflowFollowsRerunsAndKeepsItsJobsWhenTheCoordinatorDisappears() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await actionsCoordinator(at: root)
        defer { await closeAuditLogs(coordinator) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let attempt = Mutex(1)
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read):
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.macs(await coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)))
            case .actions(_, let requested?):
                let job = ActionJob(id: Int64(requested.number ?? 0), name: "Test", status: "completed",
                                    conclusion: "success", htmlUrl: nil, steps: nil)
                try await reply(.actionJobs([job], refreshAfter: requested.number == 2 ? 60 : nil))
            case .actions(_, nil):
                let run = Self.workflow(attempt: attempt.withLock { $0 })
                try await reply(.actionRuns([run]))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.task.cancel(); await pairing.shutDown() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let window = ClientWindowModel(pairing: pairing)
        let browser = window.browser
        let sources = ActionsView.Source.selected(in: pairing.settings(of: shown.id)?.github)
        let source = try #require(sources.first)
        // The settings arrived, but the coordinator disappeared before the first workflow list.
        pairing.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        window.start()
        #expect(browser.failure != nil)
        #expect(!browser.loadingActions(in: [source]))
        #expect(!window.loadingRuns(in: [source]))
        #expect(!window.waitingForCoordinator)
        #expect(window.workflowSettings == nil)
        #expect(!window.loadingInventory)
        window.stop()
        pairing.browsingStateChanged(.ready)
        let panes = try #require(window.panes)
        #expect(panes.mac.connection?.status == .checking)
        #expect(!panes.environments.waitingForSettings)
        #expect(!panes.repositories(.publicRunners).waitingForSettings)
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        browser.start(coordinator: .remote(pairing, shown), jobs: pairing.clientJobs)
        defer { browser.stop() }
        let id = RunBrowser.ID.github(source.id, 42)
        try await waitUntil { browser.actionPages[id]?.details.jobs?.first?.id == 1 }
        let page = try #require(browser.actionPages[id])
        browser.openedAction = page
        browser.selection = .none
        attempt.withLock { $0 = 2 }
        browser.refresh()
        try await waitUntil { page.details.jobs?.first?.id == 2 }
        #expect(page.selection.run.runAttempt == 2)

        pairing.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        #expect(pairing.endpoint(for: shown) == nil)
        #expect(window.connectionFailure != nil)
        try await waitUntil { browser.watching == nil }
        #expect(page.details.jobs?.first?.id == 2)
        #expect(window.jobReadFailure(for: page) == nil)
        pairing.browsingStateChanged(.ready)
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        #expect(window.connectionFailure == nil)
        try await waitUntil { browser.watching === page }
        #expect(window.jobReadFailure(for: page) == nil)

        // The list learns of another attempt while this page is off the stack.
        browser.openedAction = nil
        attempt.withLock { $0 = 3 }
        browser.refresh()
        try await waitUntil {
            guard case .github(let item) = browser.history(in: sources).rows.first else { return false }
            return item.run.runAttempt == 3 && browser.watching == nil
        }
        pairing.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        browser.openedAction = page
        try await waitUntil { page.selection.run.runAttempt == 3 }
        #expect(pairing.endpoint(for: shown) == nil)
        #expect(window.connectionFailure != nil)
        #expect(page.details.jobs == nil && page.details.selectedJobID == nil)
        #expect(window.jobReadFailure(for: page) == nil)

        pairing.browsingStateChanged(.ready)
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        try await waitUntil { page.details.jobs?.first?.id == 3 }
        #expect(page.selection.run.runAttempt == 3)
        #expect(window.jobReadFailure(for: page) == nil)
    }

    @Test func cachedActionListsFollowRepositorySelectionWhilePollingIsPaused() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try await actionsCoordinator(at: root, repositories: [
            .init(id: 1, fullName: "owner/Project"), .init(id: 2, fullName: "owner/Library")
        ])
        defer { await closeAuditLogs(coordinator) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            guard case .settings(.read) = request else { throw HostLinkError.unexpectedReply }
            try await reply(await coordinator.answer(.read))
            guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(await coordinator.github.answer(.read))
            guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(.macs(await coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)))
        }
        defer { server.task.cancel(); await pairing.shutDown() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let sources = ActionsView.Source.selected(in: pairing.settings(of: shown.id)?.github)
        let browser = RunBrowser()
        browser.selection = .none
        await browser.watchActions(sources) { _ in .actionRuns([Self.workflow(attempt: 1)]) }
        await browser.watchActions(sources) { _ in throw HostSettingsError("Unavailable") }

        pairing.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        browser.start(coordinator: .remote(pairing, shown), jobs: pairing.clientJobs)
        defer { browser.stop() }
        #expect(browser.history(in: sources).rows.count == 2)
        #expect(browser.actionErrors(in: sources).count == 2)
        #expect(browser.nextActionCheck == nil)

        // The Mac filter still requests no lists, even as the saved selection changes.
        browser.source = .mac
        pairing.browsingStateChanged(.ready)
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        #expect(browser.actionErrors(in: sources).count == 2)
        try coordinator.github.saveSelection([2])
        await pairing.refresh(shown.id)
        try await waitUntil { browser.actionErrors(in: sources).count == 1 }
        #expect(browser.actionErrors(in: sources) == ["owner/Library: Unavailable"])

        try coordinator.github.saveSelection([])
        await pairing.refresh(shown.id)
        try await waitUntil { browser.actionErrors(in: sources).isEmpty }
        try coordinator.github.saveSelection([1, 2])
        await pairing.refresh(shown.id)
        browser.source = .all
        #expect(browser.history(in: sources).rows.isEmpty)
    }

    @Test func refreshesDuringAPollReadOnceMoreWithoutWaitingForTheInterval() async throws {
        let poll = RefreshTask()
        defer { poll.stop() }
        let release = AsyncStream<Void>.makeStream()
        var reads = 0
        var replies = 0
        poll.poll(every: .seconds(3600)) {
            #expect(reads == replies)
            reads += 1
            if reads == 1 { for await _ in release.stream {} }
            #expect(!Task.isCancelled)
            replies += 1
        }
        try await waitUntil { reads == 1 }
        poll.refresh()
        poll.refresh()
        release.continuation.finish()
        try await waitUntil { replies >= 2 }
        #expect(reads == 2)
    }

    @Test func clientWindowSharesBackgroundReadsButChecksRunsAgainBeforeRemoval() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root)
        defer { await closeAuditLogs(coordinator) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        var active = HostRun(operation: operation, client: shown.pairing)
        active.state = .running
        let reads = Mutex((runs: 0, capacity: 0))
        let held = Mutex(true)
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { [active] request, reply, next in
            switch request {
            case .settings(.read):
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.macs(await coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)))
            case .runs:
                let first = reads.withLock { $0.runs += 1; return $0.runs == 1 }
                if first { try await waitUntil { held.withLock { !$0 } } }
                try await reply(.runs(RunReport(runs: first ? [] : [active])))
            case .macs(.listRunners):
                reads.withLock { $0.capacity += 1 }
                try await waitUntil { held.withLock { !$0 } }
                try await reply(.macs(await coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.task.cancel() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let window = ClientWindowModel(pairing: pairing)
        window.start()
        defer { window.stop() }
        try await waitUntil { reads.withLock { $0.runs > 0 && $0.capacity > 0 } }
        window.pane = .settings(.runners)
        window.refresh()
        window.refresh()
        #expect(await pairing.removalImpact(of: shown.listed) == "1 run on Coordinator may stop.")
        #expect(reads.withLock { $0.runs == 2 && $0.capacity == 1 })
        let release = Task { held.withLock { $0 = false } }
        let background = try await pairing.clientReply(.runs, from: shown)
        await release.value
        guard case .runs(let report) = background else { throw HostLinkError.unexpectedReply }
        #expect(report.runs.isEmpty)
        try await waitUntil {
            window.browser.report?.runs.first?.id == active.id && window.inventory(for: shown.id) != nil &&
            reads.withLock { $0.capacity >= 2 }
        }
        #expect(reads.withLock { $0.runs == 3 && $0.capacity == 2 })
        window.refresh()
        try await waitUntil { reads.withLock { $0.runs == 4 && $0.capacity == 3 } }
        window.stop()
        await pairing.shutDown()
    }

    @Test func aSleepingRunnerDoesNotDelayTheSelectedRunner() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root)
        let runner = managedMac(at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(coordinator, runner) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let slow = UUID(), selected = UUID()
        let pending = AsyncStream<Void>.makeStream()
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read):
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
            case .macs(.read(let id)):
                if id == slow {
                    // Leave this request unanswered. The listener reads again until
                    // the client closes the connection when it leaves this pane.
                    pending.continuation.finish()
                    return
                } else if id == selected {
                    await MainActor.run { runner.runnerScanError = runner.runnerScanError == nil ? "Unreadable" : nil }
                }
            case .macs(.listRunners): break
            case .runs: return try await reply(.runs(RunReport(runs: [])))
            default: throw HostLinkError.unexpectedReply
            }
            let report = await MainActor.run {
                var report = coordinator.managedMacsRelay.report(for: shown.id, on: coordinator)
                report.macs = [
                    .init(id: slow, name: "Laptop", status: .online, settings: nil, readAt: nil),
                    .init(id: selected, name: "Runner", status: .online, settings: HostSettingsReport(runner), readAt: .now),
                ]
                return report
            }
            try await reply(.macs(report))
        }
        defer {
            await pairing.shutDown()
            server.task.cancel()
            _ = await server.task.result
        }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let window = ClientWindowModel(pairing: pairing, pane: .general)
        let panes = try #require(window.panes)
        let pane = panes.runner(selected)
        window.start()
        defer { window.stop() }
        for await _ in pending.stream {}
        try Task.checkCancellation()
        window.pane = .settings(.managedMac(selected))
        try await waitForObservation { pane.report?.runnerScanError == "Unreadable" }
        panes.refreshRunners()
        try await waitForObservation { pane.report?.runnerScanError == nil && pane.report != nil }
        #expect(pairing.macsManaged(by: shown.id).paneMessage == nil)
    }

    @Test func aGrantOpensTheGroupOfflineWithoutChangingTheCommandLineDestination() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root)
        let runner = managedMac(named: "Mini", at: root.appending(path: "Mini"))
        defer { await closeAuditLogs(host, runner) }
        let mac = try await pair(host.managedMacs, with: runner.management)
        let store = MemorySecretStore()
        let client = PairedMacs(store: store, name: "Mini", role: .client, browses: false)
        let window = ClientWindowModel(pairing: client, service: runner, pane: .mac)
        let localPane = try #require(window.panes?.mac)
        host.management.start()
        defer {
            window.stop()
            await runner.management.shutDown()
            await client.shutDown()
            await host.managedMacs.shutDown()
            await host.management.shutDown()
        }
        #expect(window.issues == ["The group will appear after Studio connects to this Mac."])
        try await waitForObservation { runner.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        let granted = try #require(runner.management.grantedHost)
        try await waitUntil { window.coordinator?.remoteHost == granted }
        #expect(store.read() == nil && client.macs.isEmpty)
        #expect(try RemoteOperationClient.pairedHost(in: client) == nil)
        #expect(try HostControl.destination(in: client, runsHost: true) == nil)
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        window.start()
        #expect(window.connectionFailure != nil && window.panes?.mac.isOnline == false)
        let failure = try #require(window.connectionFailure)
        #expect(window.issues == [failure])
        #expect(window.waitingForCoordinator)
        #expect(window.panes?.environments.waitingForSettings == true)
        #expect(window.panes?.repositories(.privateRunners).waitingForSettings == true)
        #expect(window.sidebarGroups.last?.rows.map(\.title) == ["All Runners", "Studio", "Mini"])
        #expect(window.sidebarGroups.last?.rows.first { $0.title == "Studio" }?.status?.warning != nil)
        #expect(window.inventory(for: granted.id)?.map(\.name) == ["Studio", "Mini"])
        #expect(window.shownPane == .settings(.managedMac(mac.id)))
        #expect(window.panes?.runner(mac.id) === localPane)
        #expect(window.panes?.mac.removalCandidate == nil)
        localPane.setPaused(true)
        #expect(runner.isPaused)
        client.browsingStateChanged(.ready)
        try await waitForObservation { host.management.ports[granted.id] != nil }
        await client.checkStatus(of: granted.id, at: try local(host.management.ports[granted.id]))
        try await waitUntil { window.browser.report != nil }
        #expect(window.panes?.mac.isOnline == true && window.panes?.runner(mac.id) === localPane)
        try await waitUntil { window.issues.isEmpty }
        #expect(!window.waitingForCoordinator)
        #expect(window.panes?.environments.waitingForSettings == false)
        #expect(window.sidebarGroups.last?.rows.filter { $0.title == "Mini" }.count == 1)
        await runner.management.stopManagement()
        try await waitUntil { window.panes?.mac === localPane }
        #expect(client.grantedHost == nil && client.endpoint(for: granted) == nil)
        await #expect(throws: HostLinkError.self) { try await client.clientReply(.runs, from: granted) }
    }

    @Test(arguments: [true, false])
    func clientPairingsSurviveAGrant(sameCoordinator: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root)
        let other = managedMac(named: "Studio", at: root.appending(path: "Other"))
        let runner = managedMac(named: "Mini", at: root.appending(path: "Mini"))
        defer { await closeAuditLogs(host, other, runner) }
        let mac = try await pair(host.managedMacs, with: runner.management)
        let store = MemorySecretStore()
        let client = PairedMacs(store: store, name: "Mini", role: .client, browses: false)
        let pairedHost = sameCoordinator ? host : other
        let old = try await pair(client, with: pairedHost.management)
        let original = store.read()
        host.management.start()
        defer {
            await client.shutDown()
            await runner.management.shutDown()
            await host.managedMacs.shutDown()
            await host.management.shutDown()
            await other.management.shutDown()
        }
        try await waitForObservation { runner.management.managementPort != nil && pairedHost.management.ports[old.id] != nil }
        await host.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        let grant = try #require(runner.management.grantedHost)
        let window = ClientWindowModel(pairing: client, service: runner)
        #expect(window.coordinator?.remoteHost == (sameCoordinator ? old : grant))
        let message = "This Mac will still show the group through management. Results from this pairing will no longer appear here."
        #expect(client.continuingAccess(afterRemoving: old.id) == (sameCoordinator ? message : nil))
        #expect(window.panes?.localRunner == mac.id)
        #expect(try HostControl.destination(in: client, runsHost: true) == old)
        #expect(store.read() == original)
        await client.checkStatus(of: old.id, at: try local(pairedHost.management.ports[old.id]))
        window.showPairedHost()
        #expect(window.coordinator?.remoteHost == old)
        #expect((window.panes?.localRunner != nil) == sameCoordinator)
        #expect(pairedHost.management.clients.map(\.id) == [old.id])
        await client.remove(old.id)
        try await waitUntil { window.coordinator?.remoteHost == grant }
        #expect(pairedHost.management.clients.isEmpty)
        #expect(runner.management.grantedHost == grant && client.clientHost == nil)
        #expect(host.authorizesClient(grant.id))
        #expect(try RemoteOperationClient.pairedHost(in: client) == nil)
    }

    @Test func aRunnerKeepsItsOwnPaneBeforeAndAfterTheCoordinatorsReply() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root)
        let other = managedMac(named: "Mini", at: root.appending(path: "Other"))
        let runner = managedMac(named: "Mini", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, other, runner) }
        await runner.configureDefaultPool()
        await runner.refreshPoolStatus()
        let sibling = try await pair(host.managedMacs, with: other.management)
        let original = try await pair(host.managedMacs, with: runner.management)
        let client = PairedMacs(store: MemorySecretStore(), name: "Mini", role: .client, browses: false)
        let shown = try await pair(client, with: host.management)
        defer {
            await client.shutDown()
            await host.management.shutDown()
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
            await other.management.shutDown()
        }
        let model = ClientWindowModel(pairing: client, service: runner, pane: .mac)
        model.start()
        defer { model.stop() }
        let pane = try #require(model.panes?.mac)
        #expect(pane.isOnline && pane.canChooseFiles)
        pane.setPaused(true)
        #expect(runner.isPaused && !other.isPaused)
        let draft = try #require(pane.draft)
        draft.pool.capacityInput = "2"
        #expect(pane.canSave)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        let endpoint = try local(host.management.ports[shown.id])
        let opened = ClientWindowModel(pairing: client, service: runner)
        let notification = HostRun.ID(client: shown.id, submission: UUID())
        _ = NSApplication.shared
        ClientSplitViewController(model: opened).openRun(notification)
        await client.checkStatus(of: shown.id, at: endpoint)
        try await waitUntil { opened.panes?.localRunner == original.id }
        #expect(opened.browser.selection == .submitted(.mac(notification)))
        try await waitUntil { model.panes?.localRunner == original.id && model.browser.report != nil }
        let panes = try #require(model.panes)
        #expect(panes.runner(original.id) === pane)
        #expect(panes.runner(sibling.id) !== pane && !panes.runner(sibling.id).canChooseFiles)
        #expect(XcodeStorageAccess.instructions(on: pane.mac).hasPrefix("This Mac will retry"))
        #expect(XcodeStorageAccess.instructions(on: panes.runner(sibling.id).mac).hasPrefix("Mini will retry"))
        #expect(model.sidebarGroups.last?.rows.map(\.title) == ["All Runners", "Studio", "Mini", "Mini"])
        #expect(model.shownPane == .settings(.managedMac(original.id)))
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        try await waitUntil { model.browser.failure != nil }
        #expect(model.browser.report != nil && !panes.mac.isOnline)
        #expect(pane.canSave && pane.connection == nil)
        runner.sampleResources()
        let clock = try #require(runner.resourceHistory.samples.last?.clock)
        #expect(pane.resourceHistory.samples.last?.clock == clock)
        pane.setPaused(false)
        #expect(!runner.isPaused)
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try runner.pool.configuration()?.maximumConcurrentJobs == 2)
        client.browsingStateChanged(.ready)
        await client.checkStatus(of: shown.id, at: endpoint)
        try await waitUntil { model.browser.failure == nil && panes.mac.isOnline }
        #expect(model.panes?.runner(original.id) === pane)
        #expect(!pane.hasEdits)

        await runner.management.stopManagement()
        try await waitUntil { model.panes?.mac === pane }
        await host.managedMacs.remove(original.id)
        let replacement = try await pair(host.managedMacs, with: runner.management)
        #expect(replacement.id != original.id)
        #expect(!model.showingPairedHost)
        await client.refresh(shown.id)
        try await waitUntil { model.panes?.localRunner == replacement.id }
        #expect(model.panes?.runner(replacement.id) === pane)
        #expect(model.panes?.runner(sibling.id) !== pane)
        #expect(model.shownPane == .settings(.managedMac(replacement.id)))
        #expect(model.sidebarGroups.last?.rows.count == 4)
    }

    @Test func reopeningTheSameGroupAfterManagementEndsShowsTheNotifiedRun() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecretStore()
        let coordinator = HostPairing(id: UUID(), name: "Studio", key: Data(count: 32))
        try store.write(JSONEncoder().encode(HostManagement.Record(hostID: UUID(), coordinator: coordinator)))
        let runner = managedMac(named: "Mini", store: store, at: root)
        defer { await closeAuditLogs(runner) }
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Studio", key: Data(count: 32)), hostID: UUID())
        let client = try pairedClient(host: shown)
        defer { await client.shutDown() }
        let model = ClientWindowModel(pairing: client, service: runner)
        model.showPairedHost()
        try #require(model.showingPairedHost)
        _ = NSApplication.shared
        let content = ClientSplitViewController(model: model)
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
        }
        content.viewDidDisappear()
        await runner.management.stopManagement()
        try await waitUntil { model.coordinator?.localSettings === runner }

        let job = client.clientJobs.submit(RunPlan(scheme: "Reader"), to: shown)
        await job.task?.value
        content.openRun(job.id)
        content.viewWillAppear()
        content.viewDidAppear()
        #expect(job.isDetailVisible)
    }

    @Test func coordinatorWindowRefreshesRunnersWhileEditingEnvironments() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root)
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(coordinator, runner) }
        let mac = try await pair(coordinator.managedMacs, with: runner.management)
        defer {
            await runner.management.shutDown()
            await coordinator.managedMacs.shutDown()
        }
        try await waitForObservation { runner.management.managementPort != nil }
        await coordinator.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        runner.runnerScanError = "Unreadable"
        let window = serviceWindow(coordinator, pane: .environments)
        let panes = try #require(window.panes)
        #expect(panes.general.localCoordinator === coordinator)
        #expect(!panes.general.showsSave)
        #expect(window.sidebarGroups.first?.rows.map(\.title) == ["Runs"])
        _ = NSApplication.shared
        let content = ClientSplitViewController(model: window)
        #expect(content.windowCommands.map(\.title).contains("New Run…"))
        let settings = try #require(content.windowCommands.first { $0.keyEquivalent == "," })
        let select = try #require(settings.action)
        #expect(content.tryToPerform(select, with: settings))
        #expect(window.shownPane == .settings(.general))
        #expect(window.title == "General")
        window.pane = .settings(.environments)
        #expect(content.listItems.isEmpty)
        panes.environments.selectedEnvironment = .shared(.environment)
        window.start()
        defer { window.stop() }
        try await waitUntil { window.runnerSamples?.first?.id == mac.id && panes.runner(mac.id).report?.runnerScanError == "Unreadable" }
        window.pane = .settings(.runners)
        #expect(window.inventory(for: nil)?.map(\.name) == ["Coordinator", "Runner"])
        #expect(window.title == "All Runners")
        window.pane = .settings(.environments)
        #expect(window.panes?.environments.selectedEnvironment == .shared(.environment))
        #expect(window.runnerSamples?.first?.id == mac.id)
        let value = HostJobOptions.Entry(name: "REGION", value: "local")
        let draft = HostJobOptions.Entry(name: "SWIFT_VERSION", value: "6.0")
        panes.environments[jobOptions: .buildSettings] = [draft]
        _ = try coordinator.installation.parameters.update(.init([.environment: [value]]))
        window.refresh()
        #expect(panes.environments[jobOptions: .environment] == [value])
        #expect(panes.environments[jobOptions: .buildSettings] == [draft])

        let environments = panes.environments
        environments.revert()
        environments.editingOption = value
        var remote = value
        remote.value = "west"
        remote.isEnabled = false
        _ = try coordinator.installation.parameters.update(.init([.environment: [remote], .buildSettings: [draft]]))
        window.refresh()
        #expect(environments[jobOptions: .environment] == [value])
        #expect(environments[jobOptions: .buildSettings].isEmpty)
        environments.editingOption = nil
        #expect(environments[jobOptions: .environment] == [remote])
        #expect(environments[jobOptions: .buildSettings] == [draft])
        #expect(!environments.hasEdits)

        environments.editingOption = remote
        var edit = remote
        edit.name = "ZONE"
        _ = try coordinator.installation.parameters.update(.init([.environment: [value]]))
        window.refresh()
        #expect(environments[jobOptions: .environment] == [remote])
        environments.updateJobOption(edit, in: .environment)
        environments.editingOption = nil
        window.refresh()
        #expect(environments[jobOptions: .environment] == [edit])
        #expect(coordinator.jobOptions?.environment == [value] && environments.hasEdits)
        window.stop()
        #expect(window.runnerSamples?.isEmpty == true)
    }

    @Test func auditTracesSavedLabelsEvenWhenTheReplyIsLost() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let context = AuditOperation(source: "service")
        await AuditOperation.$current.withValue(context) {
            let request = HostSettingsRequest.saveRunnerLabels(["stable"])
            let answer = await host.answer(request)
            host.recordDelivery(.failure(HostLinkError.timedOut))
            await host.finish(request, answeredWith: answer, registersRunners: true)
        }
        host.setPaused(true)
        guard case .audit(let page) = await host.answerAudit(.list(.init(operationID: context.id.uuidString))) else {
            Issue.record("Missing operation")
            return
        }
        let trace = AuditTrace(events: page.events.reversed(), gaps: page.coverage.gaps)
        #expect(trace.events.map(\.event) == ["configuration.labels", "operation.reply", "github.synchronize"])
        #expect(trace.events.first?.details["after.labels"] == "stable")
        #expect(trace.events.first?.outcome == "succeeded")
        #expect(trace.events.first { $0.event == "operation.reply" }?.outcome == "unknown")
        #expect(trace.events.last?.outcome == "pending")
        #expect(trace.summary.outcome == "unknown")
    }

    @Test func auditShowsRejectedSelectionAndSuccessfulReplySeparately() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let context = AuditOperation(source: "service")
        await AuditOperation.$current.withValue(context) {
            let answer = await host.github.answer(.selectRepositoriesWithPrivateRunners([123]))
            guard case .refused = answer else {
                Issue.record("Unexpected repository selection")
                return
            }
            host.recordDelivery(.success(()))
        }
        guard case .audit(let page) = await host.answerAudit(.list(.init(operationID: context.id.uuidString))) else {
            Issue.record("Missing selection history")
            return
        }
        let trace = AuditTrace(events: page.events.reversed(), gaps: [])
        #expect(trace.events.map(\.outcome) == ["refused", "succeeded"])
        #expect(trace.summary.outcome == "refused")
    }

    @Test func sharedDefaultsRefusalBelongsToTheAttemptedSave() {
        let first = HostJobOptions()
        var second = first
        second.buildSettings = [.init(name: "FEATURE", value: "YES")]
        #expect(PairedMacs.deliveryFailure(expected: first, attempted: first, current: second, refused: true) == "refused")
        #expect(PairedMacs.deliveryFailure(expected: second, attempted: first, current: second, refused: true) == "pending")
        #expect(PairedMacs.deliveryFailure(expected: first, attempted: second, current: second, refused: true) == "superseded")
    }

    @Test func auditOmitsSharedValuesAndLocalPaths() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        _ = await host.answer(.saveJobDefaults(.init([.environment: [.init(name: "TOKEN", value: "private-default")]])))
        _ = await host.answer(.saveBuildService(path: "/private/path/to/service"))
        guard case .audit(let page) = await host.answerAudit(.list(.init(category: "configuration"))) else {
            Issue.record("No settings changes")
            return
        }
        #expect(page.events.count == 2)
        let output = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
        #expect(!output.contains("private-default"))
        #expect(!output.contains("private"))
    }

    @Test func localAuditRetriesStayWithTheirPairingAndCommitOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workerStore = MemorySecretStore()
        let peers = MemorySecretStore()
        let mac = UUID()
        let id = UUID()
        let key = Data(repeating: 7, count: 32)
        let coordinator = HostPairing(id: id, name: "Coordinator", key: key)
        let runner = HostPairing(id: id, name: "Mini", key: key)
        try workerStore.write(JSONEncoder().encode(HostManagement.Record(hostID: mac, coordinator: coordinator)))
        try peers.write(JSONEncoder().encode([PairedMac(pairing: runner, hostID: mac)]))
        let worker = managedMac(named: "Mini", store: workerStore, at: root.appending(path: "runner"))
        defer { await closeAuditLogs(worker) }
        let service = HostSettingsService(installation: worker.installation)
        _ = try await service.update(.xcode(developerDirectory: "/private/Xcode.app/Contents/Developer"), source: .mcp)
        try worker.installation.auditQueue.bindAudit(to: id)
        let client = UUID()
        AuditOperation.$current.withValue(.init(requester: client, requesterName: "Lab")) { worker.setPaused(true) }
        let operation = UUID()
        await AuditOperation.$current.withValue(.init(id: operation, requester: id)) {
            _ = await worker.answer(.setPaused(false), requester: id)
            worker.queueAcknowledgment(operation, outcome: "acknowledged", to: coordinator)
        }
        let restored = HostInstallation(homeDirectory: worker.installation.homeDirectory)
        let batch = try restored.auditQueue.delivery(for: id)
        #expect(batch.reports.count == 3)
        #expect(try restored.auditQueue.delivery(for: UUID()).reports.isEmpty)
        #expect(!String(decoding: try JSONEncoder().encode(batch), as: UTF8.self).contains("private"))
        let host = managedMac(at: root, managedStore: peers)
        defer { await closeAuditLogs(host) }
        guard case .audit(let before) = await host.answerAudit(.list(.init())) else {
            Issue.record("Missing audit report")
            return
        }
        #expect(!before.coverage.complete)
        try await host.receiveAudit(batch, from: runner)
        await host.audit.flush()
        let reopened = managedMac(at: root, managedStore: peers)
        defer { await closeAuditLogs(reopened) }
        try await reopened.receiveAudit(batch, from: runner)
        try restored.auditQueue.acknowledge(batch, for: id)
        #expect(try restored.auditQueue.delivery(for: id).reports.isEmpty)
        guard case .audit(let result) = await reopened.answerAudit(.list(.init(mac: id.uuidString))) else {
            Issue.record("Missing runner observations")
            return
        }
        #expect(result.events.count == 3)
        #expect(result.events.allSatisfy { $0.actor == id.uuidString && $0.macName == "Mini" })
        #expect(result.events.contains { $0.source == "mcp" })
        let pause = try #require(result.events.first { $0.event == "runner.pause" })
        #expect(pause.category == "configuration" && pause.source == "client")
        #expect(pause.details["initiator"] == client.uuidString)
        let operationOnRunner = RemoteOperation(repository: "App", name: "App", directory: "",
            command: .xcode(.init(.test, arguments: ["--destination=generic/platform=iOS", "--", "-destination", "platform=macOS"])))
        let run = HostRun(operation: operationOnRunner, client: HostPairing(id: client, name: "Lab", key: nil))
        worker.operations.history.begin(run)
        worker.operations.history.interrupt(run.id)
        await worker.operations.history.flush()
        let runs = try restored.auditQueue.delivery(for: id)
        try await reopened.receiveAudit(runs, from: runner)
        try restored.auditQueue.acknowledge(runs, for: id)
        let filter = AuditQuery(submissionID: run.id.submission.uuidString, clientID: client.uuidString)
        guard case .audit(let history) = await reopened.answerAudit(.list(filter)) else { throw HostLinkError.unexpectedReply }
        #expect(history.events.count == 2)
        #expect(history.events.last?.details["destination"] == "generic/platform=iOS | platform=macOS")
        #expect(Set(history.events.map(\.operationID)).count == 1)
        #expect(AuditTrace(events: history.events, gaps: []).summary.outcome == "interrupted")
        #expect(history.events.allSatisfy { $0.details["target"] == "coordinator" })
        var aggregate = filter
        aggregate.groupBy = .mac
        guard case .audit(let totals) = await reopened.answerAudit(.list(aggregate)) else { throw HostLinkError.unexpectedReply }
        let clientJobs = try #require(totals.summary?.groups.first)
        #expect(clientJobs.jobs == 1 && clientJobs.submissionAttempts == 1)
        #expect(clientJobs.cancelled == 1 && clientJobs.denominator == 0)
        let first = GitHubRunnerJob(id: UUID(), repositoryID: 1, repository: "org/project", runnerID: 2, jit: "one-job", policy: nil)
        let audit = RunnerAudit(job: first, slot: 1, workload: "macOS", coordinator: id,
                                installation: restored, settings: worker)
        var channel: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_DGRAM, 0, &channel) == 0)
        defer { for fd in channel { close(fd) } }
        ListenerReport.launched.send(to: channel[1])
        let stopped = ProcessInfo.processInfo.systemUptime
        ListenerReport.signaled(9).send(to: channel[1], at: stopped)
        try await Task.sleep(for: .milliseconds(20))
        ListenerReport.cleanupFailed.send(to: channel[1])
        ListenerReport.read(from: channel[0], into: audit)
        audit.ended(failed: true, withdrawn: false, cancelled: false)
        audit.cleanedUp()
        let reports = try restored.auditQueue.delivery(for: id)
        #expect(!String(decoding: try JSONEncoder().encode(reports), as: UTF8.self).contains("one-job"))
        for _ in 0..<2 { try await reopened.receiveAudit(reports, from: runner) }
        try restored.auditQueue.acknowledge(reports, for: id)
        guard case .audit(let launch) = await reopened.answerAudit(.list(.init(dispatchID: first.id.uuidString))) else {
            throw HostLinkError.unexpectedReply
        }
        let trace = AuditTrace(events: launch.events, gaps: [], dispatchID: first.id.uuidString)
        #expect(trace.events.map(\.event) == ["runner.received", "runner.launched", "runner.listenerExit", "runner.cleanup"])
        #expect(trace.events.first { $0.event == "runner.listenerExit" }?.details["serviceSignal"] == "9")
        #expect(trace.events.allSatisfy { $0.mac == id.uuidString })
        #expect(trace.events.suffix(2).map(\.reason) == ["startupFailed", "cleanupFailed"])
        let exit = try #require(trace.events.first { $0.event == "runner.listenerExit" })
        #expect(exit.occurredAt <= (trace.events.last?.occurredAt ?? .distantPast))
        let cleanup = try #require(trace.events.last?.details["cleanupMS"].flatMap(Int.init))
        #expect(cleanup >= 19)
        let blocked = restored.hostRoot.appending(path: "PendingAudit/" + id.uuidString)
        try FileManager.default.removeItem(at: blocked)
        try Data().write(to: blocked)
        worker.queueAcknowledgment(UUID(), outcome: "acknowledged", to: coordinator)
        try FileManager.default.removeItem(at: blocked)
        let loss = try restored.auditQueue.delivery(for: id)
        try await reopened.receiveAudit(loss, from: runner)
        try restored.auditQueue.acknowledge(loss, for: id)
        guard case .audit(let incomplete) = await reopened.answerAudit(.list(.init())) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(incomplete.coverage.gaps.contains("writeFailed/" + id.uuidString))
        guard case .audit(let local) = await reopened.answerAudit(.list(.init(mac: "coordinator"))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(local.coverage.complete)
        try peers.write(JSONEncoder().encode([PairedMac]()))
        reopened.managedMacs.reload()
        await reopened.audit.flush()
        let removed = managedMac(at: root, managedStore: peers)
        defer { await closeAuditLogs(removed) }
        guard case .audit(let gaps) = await removed.answerAudit(.list(.init())) else { throw HostLinkError.unexpectedReply }
        #expect(gaps.coverage.gaps.contains("runnerRemoved/" + id.uuidString))
        await removed.audit.flush()
        #expect(result.events.filter { $0.operationID == operation.uuidString }.map(\.event) == ["runner.settingsAcknowledged"])
    }

    @Test func auditListsPauseDecisionsAcrossRestarts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        host.hostState = .stopping
        host.setPaused(false)
        await host.audit.flush()
        let restarted = managedMac(at: root)
        defer { await closeAuditLogs(restarted) }
        guard case .audit(let first) = await restarted.answerAudit(.list(.init(category: "configuration", limit: 1))) else {
            Issue.record("Could not read the audit log")
            return
        }
        #expect(first.events.map(\.event) == ["runner.resume"])
        #expect(first.events.first?.outcome == "refused")
        let next = try #require(first.nextCursor)
        guard case .audit(let last) = await restarted.answerAudit(.list(.init(category: "configuration", cursor: next))) else {
            Issue.record("Could not continue from a cursor")
            return
        }
        #expect(last.events.map(\.event) == ["runner.pause"])
        #expect(last.nextCursor == nil)
        #expect(last.events.first?.outcome == "succeeded")
    }

    @Test func auditChecksAccessBeforePagingAndKeepsTiedEvents() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecretStore()
        let pairing = HostPairing(id: UUID(), name: "Laptop", key: Data(repeating: 3, count: 32))
        try store.write(JSONEncoder().encode(HostManagement.Record(hostID: UUID(), clients: [pairing])))
        let host = managedMac(store: store, at: root)
        defer { await closeAuditLogs(host) }
        let time = Date()
        for i in 0..<3 {
            var event = host.pauseEvent(i == 0, requester: pairing.id)
            event.occurredAt = time
            event.restricted = i == 2
            host.audit.record(event)
        }
        var query = AuditQuery(mac: "Managed", actor: "Laptop", category: "configuration", limit: 1)
        guard case .audit(let first) = await host.answerAudit(.list(query), from: pairing.id) else {
            Issue.record("Client could not read events")
            return
        }
        #expect(first.events.first?.restricted == false)
        #expect(first.events.first?.actor == pairing.id.uuidString)
        var summary = query
        summary.groupBy = .mac
        guard case .audit(let visible) = await host.answerAudit(.list(summary), from: pairing.id) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(visible.summary?.groups.first?.events == 2)
        query.cursor = try #require(first.nextCursor)
        query.since = .distantFuture
        guard case .audit(let second) = await host.answerAudit(.list(query), from: pairing.id) else {
            Issue.record("Client could not continue")
            return
        }
        #expect(second.events.map(\.event) == ["runner.pause"])
        #expect(second.nextCursor == nil)
        guard case .refused = await host.answerAudit(.retention(days: 1), from: pairing.id) else {
            Issue.record("Client without key access changed retention")
            return
        }
        guard case .audit(let all) = await host.answerAudit(.list(.init(category: "configuration"))) else {
            Issue.record("Coordinator could not read events")
            return
        }
        #expect(all.events.count == 3)
    }

    @Test func auditTailContinuesFromAListSnapshotAndResumesAfterEachLine() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let time = Date()
        func emit(_ offset: TimeInterval) -> String {
            var event = host.pauseEvent(true)
            event.occurredAt = time.addingTimeInterval(offset)
            host.audit.record(event)
            return event.eventID
        }
        func page(_ query: AuditQuery) async throws -> AuditPage {
            guard case .audit(let result) = await host.answerAudit(.list(query)) else { throw HostLinkError.unexpectedReply }
            return result
        }
        let old = emit(0)
        let current = emit(0)
        let deadline = AuditQuery(until: time.addingTimeInterval(3600), streamID: UUID())
        #expect(try await page(deadline).events.isEmpty)
        var list = AuditQuery(category: "configuration", limit: 1)
        let first = try await page(list)
        #expect(first.events.map(\.eventID) == [current])
        list.cursor = try #require(first.nextCursor)
        let next = emit(0)
        let second = try await page(list)
        #expect(second.events.map(\.eventID) == [old])
        #expect(first.resumeCursor == second.resumeCursor)
        let late = emit(-300)
        var follow = AuditQuery(category: "configuration", streamID: UUID(), limit: 2, cursor: second.resumeCursor)
        let batch = try await page(follow)
        #expect(batch.events.map(\.eventID) == [next, late])
        let record = try #require(batch.events.first)
        let line = try HostControl.Audit.Tail.line(record, page: batch, fields: "event", jsonl: true)
        #expect(line.filter { $0 == 10 }.count == 1)
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(Set(object.keys) == ["eventID", "schemaVersion", "resumeCursor", "event"])
        #expect(object["eventID"] as? String == next)
        follow.cursor = try #require(object["resumeCursor"] as? String)
        follow.streamID = UUID()
        let resumed = try await page(follow)
        #expect(resumed.events.map(\.eventID) == [late])
        follow.cursor = resumed.resumeCursor
        #expect(try await page(follow).events.isEmpty)
        let newest = emit(-60)
        follow.cursor = first.nextCursor
        #expect(try await page(follow).events.map(\.eventID) == [next, late])
        var replay = AuditQuery(since: time.addingTimeInterval(-600), until: time.addingTimeInterval(1),
                                category: "configuration", streamID: UUID(), limit: 2)
        var ids = [String]()
        repeat {
            let chunk = try await page(replay)
            ids += chunk.events.map(\.eventID)
            replay.cursor = chunk.nextCursor
        } while replay.cursor != nil
        #expect(ids == [old, current, next, late, newest])

        for (index, mac) in [UUID().uuidString, "coordinator"].enumerated() {
            let request = String(index + 1)
            let completion = AuditEvent(actor: "coordinator", source: "github", mac: "coordinator", repository: "42",
                                        category: "dispatch", event: "dispatch.jobCompleted", outcome: "completed",
                                        details: ["scaleSetID": "7", "runnerRequestID": request])
            host.audit.record(completion)
            var filtered = AuditQuery(mac: mac, event: "dispatch.jobCompleted", streamID: UUID())
            let initial = try await page(filtered)
            filtered.cursor = initial.resumeCursor
            let dispatch = UUID().uuidString
            host.audit.record(AuditEvent(operationID: dispatch, actor: "coordinator", source: "github", mac: mac,
                                        repository: "42", category: "dispatch", event: "dispatch.jobStarted", outcome: "running",
                                        details: ["dispatchID": dispatch, "scaleSetID": "7", "runnerRequestID": request, "runnerID": "8"]))
            let correction = try await page(filtered)
            #expect(correction.events.map(\.event) == ["dispatch.attributed"])
            #expect(correction.events.first?.details["originalEventID"] == completion.eventID)
            filtered.cursor = correction.resumeCursor
            #expect(try await page(filtered).events.isEmpty)
        }
    }

    @Test func auditTailStartsLiveWithoutAnAccessLoopAndRechecksPermissions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        var query = AuditQuery(streamID: UUID())
        func read(_ administrator: Bool = true) async throws -> AuditPage {
            let access = host.auditEvent("audit.read", category: "audit", source: "cli")
            return try await host.audit.answer(.list(query), administrator: administrator, access: access) { true }
        }
        host.audit.record(host.pauseEvent(false))
        for _ in 0..<4 {
            let result = try await read()
            #expect(result.events.isEmpty)
            query.cursor = result.resumeCursor
        }
        let access = host.auditEvent("audit.read", category: "audit", source: "cli")
        let reads = try await host.audit.answer(.list(.init(event: "audit.read")), administrator: true, access: access) { true }
        #expect(reads.events.count == 1)
        var restricted = host.pauseEvent(true)
        restricted.restricted = true
        host.audit.record(restricted)
        let visible = host.pauseEvent(false)
        host.audit.record(visible)
        let response = try await read(false)
        #expect(response.events.map(\.eventID) == [access.eventID, visible.eventID])
        query.cursor = response.resumeCursor
        await #expect(throws: HostSettingsError.self) {
            let denied = host.auditEvent("audit.read", category: "audit", source: "cli")
            _ = try await host.audit.answer(.list(query), administrator: false, access: denied) { false }
        }
        query.cursor = "invalid"
        await #expect(throws: HostSettingsError.self) { _ = try await read() }
    }

    @Test func auditSummaryCountsAttemptsAcrossPagesAndKeepsUnknownResultsSeparate() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let first = UUID().uuidString
        let retry = UUID().uuidString
        let missing = UUID().uuidString
        func record(_ id: String, _ name: String, _ outcome: String, _ fields: [String: String], reason: String? = nil) {
            var details = fields
            details["attemptID"] = id
            details["dispatchID"] = id
            if id == retry { details["previousDispatchID"] = first }
            host.audit.record(AuditEvent(operationID: id, actor: "coordinator", source: "github", mac: "coordinator",
                                         repository: "42", category: String(name.prefix { $0 != "." }),
                                         event: name, outcome: outcome, reason: reason, details: details))
        }
        record(first, "dispatch.reserved", "pending", ["queueMS": "20"])
        record(first, "runner.listenerExit", "failed", [:], reason: "startupFailed")
        for _ in 0..<501 { record(retry, "dispatch.candidate", "excluded", [:]) }
        record(retry, "dispatch.reserved", "pending", ["queueMS": "40"])
        record(retry, "runner.workerObserved", "running", ["startupMS": "60"])
        record(retry, "runner.listenerExit", "finished", ["executionMS": "90"])
        record(retry, "dispatch.actionsJob", "success", ["executionMS": "35", "conclusion": "success"])
        record(missing, "dispatch.dispatched", "delivered", [:])
        record(missing, "dispatch.listenerExit", "failed", [:])
        record(missing, "runner.listenerExit", "unknown", [:], reason: "guestStatusMissing")
        let query = AuditQuery(repository: "42", groupBy: .repository, limit: 1)
        guard case .audit(let report) = await host.answerAudit(.list(query)) else { throw HostLinkError.unexpectedReply }
        let group = try #require(report.summary?.groups.first)
        #expect(report.nextCursor == nil && report.events.isEmpty)
        #expect(group.events == 510 && group.jobs == 1 && group.dispatchAttempts == 3 && group.retries == 1)
        #expect(group.failures == 1 && group.denominator == 2 && group.failureRate == 0.5 && group.unknown == 1)
        #expect(group.examples.contains { $0.dispatchID == first && $0.reason == "startupFailed" })
        #expect(group.durations["queue"]?.medianMS == 30 && group.durations["queue"]?.p95MS == 40)
        #expect(group.durations["queue"]?.missing == 1)
        #expect(group.durations["execution"]?.samples == 1 && group.durations["execution"]?.medianMS == 90)
        #expect(group.durations["transfer"]?.missing == 3)
        let filtered = AuditQuery(repository: "42", event: "runner.listenerExit", groupBy: .reason)
        guard case .audit(let reasons) = await host.answerAudit(.list(filtered)) else { throw HostLinkError.unexpectedReply }
        let unknown = try #require(reasons.summary?.groups.first { $0.key == "guestStatusMissing" })
        #expect(unknown.unknown == 1 && unknown.failureRate == nil)

        let selected = UUID().uuidString
        let submission = UUID().uuidString
        let fields = ["attemptID": UUID().uuidString, "submissionID": submission]
        var event = AuditEvent(operationID: submission, actor: "local", source: "app", mac: selected,
                               category: "submission", event: "submission.candidate", outcome: "selected", details: fields)
        host.audit.record(event)
        event.eventID = UUID().uuidString
        event.mac = "coordinator"
        event.event = "submission.exit"
        event.outcome = "failed"
        host.audit.record(event)
        event.eventID = UUID().uuidString
        event.event = "submission.finished"
        event.outcome = "interrupted"
        host.audit.record(event)
        let command = AuditQuery(category: "submission", groupBy: .mac)
        guard case .audit(let submissions) = await host.answerAudit(.list(command)) else { throw HostLinkError.unexpectedReply }
        let worker = try #require(submissions.summary?.groups.first { $0.key == selected })
        #expect(worker.submissionAttempts == 1 && worker.cancelled == 1 && worker.denominator == 0)
        let signing = UUID().uuidString
        var verified = AuditEvent(actor: "local", source: "app", mac: selected, category: "signing",
                                  event: "signing.authorization", outcome: "succeeded", details: ["dispatchID": signing])
        verified.restricted = true
        host.audit.record(verified)
        guard case .audit(let authorized) = await host.answerAudit(.list(.init(category: "signing", groupBy: .mac))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(authorized.summary?.groups.first?.jobs == 1 && authorized.summary?.groups.first?.unknown == 1)
    }

    @Test func auditReportsExpiredHistoryAndRecoversAfterAWriteFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let file = host.installation.hostRoot.appending(path: "Audit.sqlite")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        host.setPaused(true)
        await host.audit.flush()
        #expect(host.isPaused)
        try FileManager.default.removeItem(at: file)
        let restoredHost = managedMac(at: root)
        defer { await closeAuditLogs(restoredHost) }
        guard case .audit(let recovered) = await restoredHost.answerAudit(.list(.init())) else {
            Issue.record("Could not recover after a failed write")
            return
        }
        #expect(recovered.coverage.gaps == ["writeFailed"])
        await restoredHost.audit.flush()
        guard case .audit(let recent) = await host.answerAudit(.list(.init(since: .now.addingTimeInterval(1)))) else {
            Issue.record("Missing recent search")
            return
        }
        #expect(recent.coverage.complete)
        await host.audit.flush()
        let reopened = managedMac(at: root)
        defer { await closeAuditLogs(reopened) }
        guard case .audit(let restored) = await reopened.answerAudit(.list(.init())) else {
            Issue.record("Could not reopen audit history")
            return
        }
        #expect(restored.coverage.gaps == ["writeFailed"])
        await reopened.audit.flush()
        var old = host.pauseEvent(false)
        old.occurredAt = Date.now.addingTimeInterval(-2 * 86400)
        host.audit.record(old)
        guard case .audit = await host.answerAudit(.retention(days: 1)),
              case .audit(let page) = await host.answerAudit(.list(.init(since: old.occurredAt))) else {
            Issue.record("Could not restore audit writes")
            return
        }
        #expect(page.coverage.gaps.contains("writeFailed"))
        #expect(page.coverage.gaps.contains("beforeAvailableHistory"))
        #expect(!page.coverage.complete)
        #expect(page.events.map(\.event) == ["audit.retentionChanged", "audit.read", "audit.read", "audit.read"])
        _ = await host.answerAudit(.retention(days: nil))
        try await host.audit.receive([old])
        guard case .audit(let replay) = await host.answerAudit(.list(.init(operationID: old.operationID))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(replay.events.isEmpty)
    }

    @Test func auditFlushWaitsForRetentionAndItsReceipt() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        var entry = host.auditEvent("audit.retentionChanged", category: "audit")
        entry.retentionDays = 7
        var shutdown: Task<AuditPage?, Never>?
        let saved = try await host.audit.answer(.retention(days: 7), administrator: true, access: entry) {
            // Enter flush synchronously before authorization returns and the write can start.
            shutdown = Task.immediate { @MainActor in
                await host.audit.flush()
                let reopened = managedMac(at: root)
                defer { await closeAuditLogs(reopened) }
                let reply = await reopened.answerAudit(.list(.init(category: "audit")))
                await reopened.audit.flush()
                guard case .audit(let page) = reply else { return nil }
                return page
            }
            #expect(host.audit.isWaitingForRequests)
            return true
        }
        let page = await shutdown?.value
        #expect(page?.retentionDays == 7)
        #expect(page?.events.first?.eventID == saved.events.first?.eventID)
    }

    @Test func idleAuditExpirationSurvivesRemovingRetention() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let start = Date()
        let clock = Mutex(start)
        host.audit = AuditLog(root: host.installation.hostRoot, now: { clock.withLock { $0 } })
        host.setPaused(true)
        guard case .audit = await host.answerAudit(.retention(days: 1)) else {
            Issue.record("Could not set retention")
            return
        }
        guard case .audit(let initial) = await host.answerAudit(.list(.init())) else { throw HostLinkError.unexpectedReply }
        let stream = AuditQuery(streamID: UUID(), cursor: try #require(initial.resumeCursor))
        clock.withLock { $0 = start.addingTimeInterval(2 * 86400) }
        guard case .refused(let error) = await host.answerAudit(.list(stream)) else {
            Issue.record("Expired cursor silently resumed")
            return
        }
        #expect(error.contains("cursor"))
        guard case .audit = await host.answerAudit(.retention(days: nil)),
              case .audit(let page) = await host.answerAudit(.list(.init(since: start))) else {
            Issue.record("Could not read history")
            return
        }
        #expect(page.coverage.gaps == ["beforeAvailableHistory"])
        #expect(page.events.allSatisfy { $0.event != "runner.pause" })
        guard case .audit(let past) = await host.answerAudit(.list(.init(until: start))) else {
            Issue.record("Could not check expired history")
            return
        }
        #expect(past.coverage.complete == false)
        guard case .audit(let unbounded) = await host.answerAudit(.list(.init())) else {
            Issue.record("Could not check unbounded history")
            return
        }
        #expect(!unbounded.coverage.complete)
    }

    @Test func auditUsesInclusiveStartAndExclusiveEndAtStoredPrecision() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let now = Date()
        let start = try HostControl.Audit.List.bound("2026-12-23T16:33:18.123Z", now: now)
        let end = try HostControl.Audit.List.bound("2026-12-23T16:33:18.123500Z", now: now)
        let relative = try HostControl.Audit.List.bound("24h", now: start.addingTimeInterval(86400.0005))
        #expect(relative == end)
        var event = host.pauseEvent(true)
        event.occurredAt = start
        host.audit.record(event)
        guard case .audit(let page) = await host.answerAudit(.list(.init(since: start, until: end))),
              case .audit(let earlier) = await host.answerAudit(.list(.init(until: start, category: "configuration"))) else {
            Issue.record("Could not search by time")
            return
        }
        #expect(page.events.map(\.eventID) == [event.eventID])
        #expect(earlier.events.isEmpty)
        #expect(throws: (any Error).self) { try HostControl.Audit.List.bound("2026-02-31T00:00:00Z", now: now) }
    }

    @Test func auditDistinguishesRemoteRefusalFromLostReply() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let id = UUID()
        host.recordRemotePause(host.pauseEvent(true, mac: id), error: HostLinkError.refused("private detail"))
        host.recordRemotePause(host.pauseEvent(false, mac: id), error: HostLinkError.timedOut)
        guard case .audit(let page) = await host.answerAudit(.list(.init(mac: id.uuidString.lowercased()))) else {
            Issue.record("Could not read history")
            return
        }
        #expect(page.events.map(\.outcome) == ["unknown", "refused"])
        #expect(!String(decoding: try JSONEncoder().encode(page), as: UTF8.self).contains("private detail"))
    }

    @Test func failedPauseStaysWithTheRunnerControl() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root)
        defer { await closeAuditLogs(coordinator) }
        let window = serviceWindow(coordinator, pane: .general)
        coordinator.hostState = .stopping
        coordinator.setPaused(true)
        await coordinator.audit.flush()
        let error = try #require(coordinator.pauseError)
        #expect(window.issues.isEmpty)
        window.pane = .settings(.mac)
        #expect(window.panes?.mac.pauseError == error)
        #expect(window.issues.isEmpty)
    }

    @Test func clientRefreshKeepsEarlierRepliesWhenTheLastReadFails() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await pair(client, with: host.management)
        let (server, endpoint) = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            switch request {
            case .runs: return try await reply(.refused("No history on this coordinator"))
            case .macs(.listRunners): return try await reply(.refused("Capacity unavailable"))
            case .macs(.read): return try await reply(.refused("Runner settings unavailable"))
            case .settings(.read): break
            default: throw HostLinkError.unexpectedReply
            }
            try await reply(await host.answer(.read))
            guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(await host.github.answer(.read))
            guard case .macs(.read(refreshing: nil)) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(.refused("Inventory unavailable"))
        }
        defer { server.cancel() }
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(client.status(of: shown.id) == .unreachable("Inventory unavailable"))
        #expect(client.settings[shown.id]?.report != nil)
        #expect(client.settings[shown.id]?.github != nil)
        let window = ClientWindowModel(pairing: client)
        #expect(window.workflowSettings == client.settings[shown.id]?.github)
        window.start()
        #expect(window.loadingRuns(in: []))
        #expect(!window.waitingForCoordinator)
        await client.macsManaged(by: shown.id).refresh(UUID())
        try await waitUntil { window.inventoryFailure != nil && window.browser.failure != nil }
        #expect(window.issues == ["Inventory unavailable", "Capacity unavailable", "No history on this coordinator", "Runner settings unavailable"])
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        #expect(window.coordinator?.location == nil)
        #expect(window.issues.contains("No history on this coordinator"))
        window.stop()
        await host.management.shutDown()
        await client.shutDown()
    }

    @Test func statusReadsSettingsOnceAndReportsFailedJobDefaults() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        try await coordinator.saveJobOptions(.init([.environment: [.init(name: "LANG", value: "fr")]]))
        let reads = Mutex(0)
        let (server, endpoint) = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            switch request {
            case .settings(.read):
                reads.withLock { $0 += 1 }
                try await reply(await worker.answer(.read))
            case .syncJobOptions: try await reply(.refused("Could not save job defaults"))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.cancel() }
        await macs.checkStatus(of: mac.id, at: endpoint)
        #expect(reads.withLock { $0 } == 1)
        #expect(macs.status(of: mac.id) == .online)
        #expect(macs.settings[mac.id]?.report != nil)
        #expect(macs.settings[mac.id]?.jobOptionsSyncError == "Could not save job defaults")
        await #expect(throws: HostLinkError.refused("Could not save job defaults")) {
            try await macs.synchronizedSettings(of: mac, at: endpoint)
        }
        await worker.management.shutDown()
        await macs.shutDown()
    }

    @Test func swiftBuildFollowsTheCoordinatorIntoDisposableGuests() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let source = root.appending(component: "Package")
        let bundle = source.appending(path: "libexec/swift-build/SWBBuildService.bundle")
        try files.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data(#"{"version":"v1.2.3","architecture":"arm64"}"#.utf8).write(to: source.appending(component: "manifest.json"))
        let executable = bundle.appending(component: "SWBBuildServiceBundle")
        try Data("original".utf8).write(to: executable)
        let plugin = bundle.appending(path: "PlugIns/Platform.bundle")
        try files.createDirectory(at: plugin, withIntermediateDirectories: true)
        try Data("platform".utf8).write(to: plugin.appending(component: "Info.plist"))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let file = root.appending(component: "service.tar.gz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-czf", file.path, "-C", source.path, "libexec", "manifest.json"]
        try await withCheckedThrowingContinuation { (exit: CheckedContinuation<Void, any Error>) in
            tar.terminationHandler = { _ in exit.resume() }
            do { try tar.run() } catch { exit.resume(throwing: error) }
        }
        try #require(tar.terminationStatus == 0)
        let archive = try Data(contentsOf: file)
        let checksum = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let release = """
        {"tag_name":"v1.2.3","assets":[{"name":"\(SwiftBuildRelease.assetName)",
          "browser_download_url":"https://github.com/lynns-lab/swift-build/asset","digest":"sha256:\(checksum)"}]}
        """
        let overlaps: [HostJobOptions.Edits] = [
            .init([.environment: [.init(name: "LANG", value: "en")]]),
            .init(swiftBatching: .fixed(7)),
            .init(swiftBuild: .runnerDefault)
        ]
        let saves = overlaps.map { ($0, AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream()) }
        var replies: [GitHubTestTransport.Reply] = [
            .init(path: "/repos/lynns-lab/swift-build/releases/latest", body: release),
            .init(path: "/lynns-lab/swift-build/asset", body: ""),
            .init(path: "/repos/lynns-lab/swift-build/releases/tags/v1.2.4", body: release.replacingOccurrences(of: "v1.2.3", with: "v1.2.4")),
            .init(path: "/lynns-lab/swift-build/asset", body: "incomplete"),
        ]
        for (_, downloading, resume) in saves {
            replies.append(.init(path: "/repos/lynns-lab/swift-build/releases/latest", body: release))
            replies.append(.init(path: "/lynns-lab/swift-build/asset", body: "", beforeReply: {
                downloading.continuation.finish()
                for await _ in resume.stream {}
            }))
        }
        let requests = GitHubTestTransport(replies)
        let client = GitHubClient { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let (data, response) = try await requests.send(request)
            return (data.isEmpty ? archive : data, response)
        }
        let coordinator = managedMac(at: root.appending(component: "Coordinator"), github: { installation in
            GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory), client: client)
        })
        let runner = managedMac(at: root.appending(component: "Runner"))
        defer { await closeAuditLogs(coordinator, runner) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: runner.management)
        try await waitForObservation { runner.management.managementPort != nil }
        let endpoint = try local(runner.management.managementPort)
        await macs.checkStatus(of: mac.id, at: endpoint)
        try await coordinator.saveJobOptions(.init(swiftBatching: .fixed(10), swiftBuild: .release("latest")))
        let selected = try #require(coordinator.jobOptions?.swiftBuild)
        #expect(selected.version == "v1.2.3")
        let message = HostLinkRequest.syncJobOptions(try coordinator.optionsForJobs(), archive: archive)
        #expect(throws: HostLinkError.messageTooLarge(limit: archive.count)) {
            _ = try HostLink.payload(message, binary: message.isChunk, limit: archive.count)
        }
        let report = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(report.swiftBuildInstalled == true)
        #expect(report.jobOptions?.swiftBuild == selected)
        try await checkStalledPackageDelivery(coordinator, in: root)
        let mislabeled = try SwiftBuildRelease(version: "v1.2.4", archive: archive, expectedDigest: "sha256:" + checksum)
        await #expect(throws: HostSettingsError.self) {
            try await mislabeled.install(archive, in: coordinator.installation.hostRoot)
        }
        let path = runner.installation.hostRoot
        let installed = try selected.executable(in: path)
        let dedicatedRoot = root.appending(component: "Dedicated")
        async let one: Void = selected.install(archive, in: dedicatedRoot)
        async let two: Void = selected.install(archive, in: dedicatedRoot)
        _ = try await (one, two)
        try archive.dropLast().write(to: selected.archiveURL(in: dedicatedRoot))
        let job = GitHubRunnerJob(id: UUID(), repositoryID: 9, repository: "owner/Project", runnerID: 3,
                                  jit: "one-job", policy: nil, swiftBuild: selected)
        let key = SymmetricKey(size: .bits256)
        let server = try await listener(key: key) { first, reply, next in
            guard case .requestSwiftBuild(job.id) = first else { throw HostLinkError.unexpectedReply }
            try await reply(.swiftBuild(archive))
            for _ in 0..<2 {
                guard case .runnerReceived(job.id) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.completed)
            }
        }
        defer { server.task.cancel() }
        try await HostLink.exchange(with: server.endpoint, key: key, identity: "listener") { link in
            try await job.acknowledge(over: link, root: dedicatedRoot)
            try await job.acknowledge(over: link, root: dedicatedRoot)
        }
        #expect(try Data(contentsOf: selected.executable(in: dedicatedRoot)) == Data("original".utf8))
        let failed = try await listener(key: key) { first, reply, _ in
            guard case .requestSwiftBuild(job.id) = first else { throw HostLinkError.unexpectedReply }
            try await reply(.swiftBuild(archive))
        }
        defer { failed.task.cancel() }
        let blocked = root.appending(component: "NotAFolder")
        try Data().write(to: blocked)
        let failure = await #expect(throws: HostSettingsError.self) {
            try await HostLink.exchange(with: failed.endpoint, key: key, identity: "listener") { link in
                try await job.acknowledge(over: link, root: blocked)
            }
        }
        #expect(failure?.localizedDescription.contains(selected.version) == true)
        var environment: [String: String] = [:]
        try selected.configure(&environment, in: path)
        #expect(environment["SWBBUILDSERVICE_PATH"] == installed.path)
        let folder = try nativeFolder(at: root, repository: 1)
        let original = "DEVELOPER_DIR=/other\r\nSWBBUILDSERVICE_PATH=/old\nXCBBUILDSERVICE_PATH=/old\nXCODE_RUNNER_SWIFT_BUILD=old"
        let envFile = folder.directory.url.appending(component: ".env")
        try original.write(to: envFile, atomically: true, encoding: .utf16)
        let runtime = folder.directory.url.appending(component: ".xcode-home-runner-job")
        try files.createDirectory(at: runtime, withIntermediateDirectories: false)
        for version in [selected, nil] {
            let job = try await folder.jobRuntime(installation: runner.installation, jobBin: nil, swiftBuild: version)
            let rendered = try String(contentsOf: job.appending(component: ".env"), encoding: .utf16)
            #expect(rendered == (version == nil ? original : "DEVELOPER_DIR=/other\r\n\n\n"))
        }
        let localService = URL(filePath: "/usr/bin/true")
        _ = try runner.installation.saveBuildServiceExecutableURL(localService)
        environment["XCODE_RUNNER_HOST_ROOT"] = path.path
        environment["XCODE_RUNNER_HOST_STORAGE_DIRECTORY"] = root.path
        environment["GITHUB_REPOSITORY_ID"] = "1"
        let configured = try #require(try HostInstallation.hostedConfiguration(environment: environment))
        #expect(configured.buildServiceExecutableURL == nil)
        #expect(try runner.installation.parameters.read().options(managedBy: UUID()).swiftBuild == nil)
        try Data("different".utf8).write(to: installed)
        try #require(files.isExecutableFile(atPath: installed.path))
        let repaired = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(repaired.swiftBuildInstalled == true)
        #expect(try Data(contentsOf: installed) == Data("original".utf8))
        let resource = installed.deletingLastPathComponent().appending(path: "PlugIns/Platform.bundle/Info.plist")
        try files.removeItem(at: resource)
        #expect(!selected.isInstalled(in: path))
        runner.storageDidBecomeAvailable(try runner.installation.initializeStorage())
        runner.hostState = .running
        try await runner.pool.configure(maximumConcurrentJobs: 1)
        await #expect(throws: HostSettingsError.self) { _ = try await runner.archiveSlot() }
        let explicit = RemoteOperation.Command.xcode(.init(.build, arguments: ["--environment=SWBBUILDSERVICE_PATH=/custom"]))
        var defaults: [String: String] = [:]
        try await coordinator.saveJobOptions(.init(swiftBatching: .fixed(11)))
        let overridden = try await macs.synchronizedSettings(of: mac, at: endpoint, for: explicit)
        #expect(overridden.jobOptions?.swiftBatchCount == 11)
        #expect(overridden.jobOptions?.swiftBuild == selected)
        #expect(overridden.swiftBuildInstalled == false)
        try explicit.configureSwiftBuild(selected, environment: &defaults, root: path)
        #expect(defaults.isEmpty)
        let automatic = RemoteOperation.Command.xcode(.init(.build))
        #expect(throws: HostSettingsError.self) {
            try automatic.configureSwiftBuild(selected, environment: &defaults, root: path)
        }
        _ = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(try String(contentsOf: resource, encoding: .utf8) == "platform")
        let admitted = try await runner.archiveSlot()
        #expect(admitted.buildService == installed)
        try await admitted.reservation.withDescriptor { _ in }
        try archive.dropLast().write(to: selected.archiveURL(in: path))
        try await coordinator.saveJobOptions(.init(swiftBatching: .fixed(8)))
        let refreshed = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(refreshed.jobOptions?.swiftBatchCount == 8)
        #expect(try selected.archive(in: path) == archive)
        await #expect(throws: HostSettingsError.self) {
            try await coordinator.saveJobOptions(.init(swiftBuild: .release("v1.2.4")))
        }
        #expect(try coordinator.optionsForJobs().swiftBuild == selected)
        await #expect(throws: HostSettingsError.self) {
            try await selected.install(archive.dropLast(), in: path)
        }
        #if arch(arm64)
        let package = try VMSwiftBuild(selected, in: path)
        let task = VMTask.run(jit: "one-job", swiftBuild: package)
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { for fd in fds { close(fd) } }
        let hostWire = try VMWire(fds[0])
        let guestWire = try VMWire(fds[1])
        async let sent: Void = hostWire.send(task, limit: VMWire.jobLimit)
        let received = try await guestWire.receive(VMTask.self, timeout: .seconds(5), limit: VMWire.jobLimit)
        try await sent
        guard case .run(_, _, _, let incoming?) = received else {
            Issue.record("The guest did not receive Swift Build.")
            return
        }
        for index in 1...2 {
            let home = root.appending(component: "Guest-\(index)")
            try await incoming.prepare(in: home)
            let copy = try selected.executable(in: home)
            #expect(try Data(contentsOf: copy) == Data("original".utf8))
            try Data("guest".utf8).write(to: copy)
        }
        #expect(try Data(contentsOf: installed) == Data("original".utf8))
        #endif
        for (edits, downloading, resume) in saves {
            let previous = Task {
                try await coordinator.saveJobOptions(.init(swiftBatching: .fixed(9), swiftBuild: .release("latest")))
            }
            for await _ in downloading.stream {}
            try await coordinator.saveJobOptions(edits)
            resume.continuation.finish()
            if edits.entries[.environment] != nil {
                let before = try await previous.value
                #expect(before["environment"] == "1")
                #expect(try coordinator.optionsForJobs().swiftBatchCount == 9)
            } else {
                await #expect(throws: HostSettingsError.self) { _ = try await previous.value }
                #expect(try coordinator.optionsForJobs().swiftBatchCount == 7)
            }
        }
        let cleared = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(cleared.jobOptions?.swiftBuild == nil)
        #expect(cleared.jobOptions?.swiftBatchCount == 7)

        // The installer outlives its connection. A new connection sees the previous
        // settings again after the coordinator switches back to the runner default.
        let installing = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        defer { finish.continuation.finish() }
        var superseded = try #require(cleared.jobOptions)
        superseded.swiftBuild = selected
        let pending = Task {
            defer { installing.continuation.finish() }
            try await runner.applyJobOptions(superseded, from: mac.id, archive: archive) { release, bytes, root in
                installing.continuation.finish()
                for await _ in finish.stream {}
                try await release.install(bytes, in: root)
            }
        }
        for await _ in installing.stream {}
        let confirmed = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(confirmed.jobOptions == cleared.jobOptions)
        finish.continuation.finish()
        await #expect(throws: HostSettingsError.self) { try await pending.value }
        #expect(try runner.optionsForJobs() == cleared.jobOptions)
        environment["XCODE_RUNNER_SWIFT_BUILD"] = nil
        #expect(try HostInstallation.hostedConfiguration(environment: environment, overridesBuildService: true)?.buildServiceExecutableURL == nil)
        #expect(try HostInstallation.hostedConfiguration(environment: environment)?.buildServiceExecutableURL?.path == localService.path)
        #expect(files.isExecutableFile(atPath: installed.path))
        await runner.management.shutDown()
        await macs.shutDown()
    }

    private func checkStalledPackageDelivery(_ coordinator: HostSettingsModel, in root: URL) async throws {
        let dispatch = coordinator.github.dispatch
        let (intake, transport) = try await publicIntake(1, at: root, runners: [22, 23, 24])
        try dispatch.restore(in: root)
        dispatch.open(intake)
        defer { dispatch.close(intake) }

        let selected = try #require(coordinator.jobOptions?.swiftBuild)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
        let legacy = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let unsupported = Task.immediate {
            try await dispatch.offer(legacy, pinned: nil, supportsSwiftBuild: false) { job in
                #expect(job.swiftBuild == nil)
            }
        }
        let plan = dispatch.plan([.init(id: 1, fullName: "owner/Project1", isPrivate: false, visibility: "public")], for: legacy.mac)
        #expect(plan.readySlots.isEmpty && plan.errors[1] != nil)
        #expect(dispatch.capacity(for: 1) == 0)
        let defaults = coordinator.installation.hostRoot.appending(path: "JobDefaults/options.json")
        let contents = try Data(contentsOf: defaults)
        try Data("invalid".utf8).write(to: defaults)
        coordinator.refreshJobOptions()
        #expect(coordinator.jobOptionsReadError != nil)
        #expect(dispatch.capacity(for: 1) == 0)
        try contents.write(to: defaults)
        try await coordinator.saveJobOptions(.init(swiftBuild: .runnerDefault))
        let resumed = try await unsupported.value
        #expect(resumed.runnerID == 22)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: nil, in: intake)
        try await dispatch.finish(legacy, id: resumed.id, error: nil)
        _ = try coordinator.installation.parameters.update(.init(swiftBuild: .release(selected.version)), release: selected)
        coordinator.refreshJobOptions()

        for withdrawn in [true, false] {
            try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
            let clock = ManualClock()
            let sending = AsyncStream<Void>.makeStream()
            let offered = AsyncStream<UUID>.makeStream()
            let notified = Mutex(false)
            let requests = AsyncStream<HostLinkRequest>.makeStream()
            let stalled = AsyncStream<Void>.makeStream()
            let pickup = Task {
                defer { sending.continuation.finish(); offered.continuation.finish() }
                try await HostLink.$clock.withValue(clock) {
                    try await dispatch.transfer(.init(mac: UUID(), number: 1), pinned: nil, reply: { message in
                        switch message {
                        case .runnerJob(let job):
                            offered.continuation.yield(job.id)
                            requests.continuation.yield(.requestSwiftBuild(job.id))
                        case .runnerWithdrawn:
                            #expect(await transport.requests.last?.httpMethod == "POST")
                            notified.withLock { $0 = true }
                        case .swiftBuild:
                            sending.continuation.finish()
                            for await _ in stalled.stream {}
                            try Task.checkCancellation()
                        default: throw HostLinkError.unexpectedReply
                        }
                    }, next: {
                        var iterator = requests.stream.makeAsyncIterator()
                        guard let request = await iterator.next() else { throw CancellationError() }
                        return request
                    }, paired: { true })
                }
            }
            defer { pickup.cancel() }
            for await _ in sending.stream {}
            if withdrawn {
                var iterator = offered.stream.makeAsyncIterator()
                let id = try #require(await iterator.next())
                try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: nil, in: intake)
                stalled.continuation.finish()
                requests.continuation.yield(.runnerReceived(id))
                await #expect(throws: CancellationError.self) { try await pickup.value }
            } else {
                try await clock.waitForTimer(after: PairedMacs.changeTimeout)
                clock.advance(by: PairedMacs.changeTimeout)
                await #expect(throws: HostLinkError.timedOut) { try await pickup.value }
            }
            #expect(notified.withLock { $0 } == withdrawn)
            #expect(await transport.requests.last?.httpMethod == "DELETE")
        }
    }

    @Test func aMacChangesEndpointsWhileReceivingJobDefaults() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        try await coordinator.saveJobOptions(.init([.environment: [.init(name: "LANG", value: "en")]]))

        @Sendable @MainActor func answer(_ request: HostLinkRequest) async throws -> HostLinkReply {
            if case .syncJobOptions(let options, let archive) = request { try await worker.applyJobOptions(options, from: mac.id, archive: archive) }
            return await worker.answer(.read)
        }

        let requested = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let old = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            if case .syncJobOptions = request {
                requested.continuation.yield(())
                for await _ in release.stream {}
            }
            try await reply(try await answer(request))
        }
        let replacement = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            try await reply(try await answer(request))
        }
        let first = Task { await macs.checkStatus(of: mac.id, at: old.endpoint) }
        var arrivals = requested.stream.makeAsyncIterator()
        _ = await arrivals.next()
        let snapshot = await coordinator.managedMacsRelay.answer(.read(refreshing: mac.id), from: nil, on: coordinator)
        guard case .macs(let report) = snapshot.reply else {
            release.continuation.finish()
            throw HostLinkError.unexpectedReply
        }
        #expect(report.macs.first?.status == .online)
        try await coordinator.saveJobOptions(.init([.environment: []]))
        let moved = Task { await macs.checkStatus(of: mac.id, at: replacement.endpoint) }
        try await waitUntil { macs.endpoint(for: mac) == replacement.endpoint }
        // The old write completes after the endpoint changes. The new read must observe that write.
        release.continuation.finish()
        await first.value
        await moved.value

        #expect(macs.status(of: mac.id) == .online)
        #expect(worker.jobOptions?.environment == [])
        #expect(macs.settingsSyncErrors().isEmpty)
        old.task.cancel()
        replacement.task.cancel()
        await worker.management.shutDown()
        await macs.shutDown()
    }

    @Test func dispatchSharesTheRunnerReadAndAppliesCurrentJobDefaults() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        let concurrentReads = Mutex<Int?>(nil)
        let firstRead = AsyncStream<Void>.makeStream()
        let resumeRead = AsyncStream<Void>.makeStream()
        let runner = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            if case .syncJobOptions(let options, let archive) = request { try await worker.applyJobOptions(options, from: mac.id, archive: archive) }
            let snapshot = await worker.answer(.read)
            if case .settings(.read) = request, concurrentReads.withLock({ value in
                guard let count = value else { return false }
                value = count + 1
                return count == 0
            }) {
                firstRead.continuation.yield(())
                for await _ in resumeRead.stream {}
            }
            try await reply(snapshot)
        }
        defer { runner.task.cancel() }
        await macs.checkStatus(of: mac.id, at: runner.endpoint)
        concurrentReads.withLock { $0 = 0 }
        let one = Task { try await macs.synchronizedSettings(of: mac, at: runner.endpoint) }
        var reads = firstRead.stream.makeAsyncIterator()
        _ = await reads.next()
        let started = AsyncStream<Void>.makeStream()
        let two = Task {
            started.continuation.yield(())
            return try await macs.synchronizedSettings(beforeRegistering: mac.id)
        }
        var callers = started.stream.makeAsyncIterator()
        _ = await callers.next()
        defer { resumeRead.continuation.finish() }
        let explicit = RemoteOperation.Command.xcode(.init(.build, arguments: ["--environment=SWBBUILDSERVICE_PATH=/custom"]))
        let independent = try await macs.synchronizedSettings(of: mac, at: runner.endpoint, for: explicit)
        #expect(independent.jobOptions == worker.jobOptions)
        let options = [HostJobOptions.Entry(name: "DEVELOPER_DIR", value: "")]
        try await coordinator.saveJobOptions(.init([.environment: options]))
        resumeRead.continuation.finish()
        let reports = try await [one.value, two.value]
        #expect(concurrentReads.withLock { $0 } == 2)
        #expect(reports.allSatisfy { $0.jobOptions?.environment == options })
        #expect(try coordinator.distributionDeveloperDirectory() == "")
        #expect(try worker.distributionDeveloperDirectory() == "")
        await worker.management.shutDown()
        await macs.shutDown()
    }

    @Test func aReadAfterSavingLabelsDoesNotShareAnEarlierSnapshot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        let hold = Mutex(false)
        let captured = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let runner = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            let action: HostSettingsRequest
            switch request {
            case .settings(let edit), .applySettings(let edit, _): action = edit
            default: throw HostLinkError.unexpectedReply
            }
            let snapshot = await worker.answer(action)
            if case .read = action, case .settings(let report) = snapshot, hold.withLock({ $0 }) {
                captured.continuation.yield(())
                for await _ in resume.stream {}
                return try await reply(.nativeSettings(report, hostID: mac.hostID, generation: nil, installed: nil))
            }
            try await reply(snapshot)
        }
        defer { runner.task.cancel() }
        await macs.checkStatus(of: mac.id, at: runner.endpoint)
        let settings = try #require(macs.settings[mac.id])
        hold.withLock { $0 = true }
        let refresh = Task { await macs.refresh(mac.id) }
        var reads = captured.stream.makeAsyncIterator()
        _ = await reads.next()
        hold.withLock { $0 = false }
        // Dispatch shares the status read in flight when the edit starts.
        let started = AsyncStream<Void>.makeStream()
        let earlier = Task {
            started.continuation.yield(())
            return try await macs.synchronizedSettings(of: mac, at: runner.endpoint)
        }
        var callers = started.stream.makeAsyncIterator()
        _ = await callers.next()
        settings.runnerDraft.runnerLabels = "fast"
        #expect(await macs.saveRunnerLabels(of: mac.id))
        // Let the in-flight read finish once the second caller suspends on the main actor.
        Task { @MainActor in resume.continuation.finish() }
        let fresh = try await macs.synchronizedSettings(of: mac, at: runner.endpoint)
        await refresh.value
        #expect(macs.status(of: mac.id) == .online)
        #expect(settings.report?.runnerLabels == ["fast"])
        #expect(try await earlier.value.runnerLabels != fresh.runnerLabels)
        #expect(fresh.runnerLabels == ["fast"])
        await worker.management.shutDown()
        await macs.shutDown()
    }

    @Test func dispatchSkipsARunnerAfterOneUnansweredSettingsRead() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        let clock = ManualClock()
        let unanswered = Mutex<Int?>(nil)
        let runner = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { _, reply, _ in
            if unanswered.withLock({ count in
                guard let current = count else { return false }
                count = current + 1
                return true
            }) {
                clock.advance(by: HostLink.requestTimeout)
                return
            }
            try await reply(await worker.answer(.read))
        }
        defer { runner.task.cancel() }
        await macs.checkStatus(of: mac.id, at: runner.endpoint)
        unanswered.withLock { $0 = 0 }
        await #expect(throws: HostLinkError.timedOut) {
            try await HostLink.$clock.withValue(clock) {
                try await macs.synchronizedSettings(of: mac, at: runner.endpoint)
            }
        }
        #expect(unanswered.withLock { $0 } == 1)
        await worker.management.shutDown()
        await macs.shutDown()
    }

    private func runnerPane(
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

    @Test(arguments: [false, true])
    func savingALimitPreservesUnreadRunnerSettings(paired: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let labels = installation.hostRoot.appending(path: "runner-labels")
        let developer = installation.hostRoot.appending(path: "developer-directory")
        let unreadable = Data([0xff])
        try unreadable.write(to: labels)
        try unreadable.write(to: developer)
        let runner = managedMac(at: root)
        defer { await closeAuditLogs(runner) }
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let (pane, refresh) = try await runnerPane(for: runner, paired: paired, macs: macs)
        let draft = try #require(pane.draft)
        let labelsError = try #require(pane.report?.runnerLabelsReadError)
        let xcodeError = try #require(pane.report?.xcodeError)
        #expect(labelsError.hasSuffix("Save new labels to replace them."))
        #expect(xcodeError.contains("System selection"))
        #expect(!pane.canSave)
        draft.pool.capacityInput = "2"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try runner.pool.configuration()?.maximumConcurrentJobs == 2)
        #expect((try? Data(contentsOf: labels)) == unreadable)
        #expect((try? Data(contentsOf: developer)) == unreadable)
        #expect(!pane.canSave)

        draft.runnerLabels = "self-hosted"
        draft.selectedXcode = "relative"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(draft.errors[.runnerLabels] != nil)
        #expect(draft.errors[.xcode] != nil)
        pane.revert()
        #expect(draft.errors.isEmpty)
        #expect(pane.report?.runnerLabelsReadError == labelsError)
        #expect(pane.report?.xcodeError == xcodeError)
        #expect(!pane.canSave)

        draft.selectedXcode = nil
        #expect(pane.canSave)
        pane.revert()
        #expect(!pane.canSave)

        draft.runnerLabels = "fast"
        draft.selectedXcode = xcode.developerDirectory.path(percentEncoded: false)
        #expect(pane.canSave)
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try installation.runnerLabels() == ["fast"])
        #expect(try installation.developerDirectory() == xcode.developerDirectory)
        #expect(pane.report?.runnerLabelsReadError == nil)
        #expect(pane.report?.xcodeError == nil)
        #expect(draft.errors.isEmpty)
        #expect(!pane.canSave)

        // A later read failure must not retry the selection that was already saved.
        try unreadable.write(to: developer)
        try await refresh()
        #expect(pane.report?.xcodeError != nil)
        #expect(!pane.canSave)
        let path = xcode.developerDirectory.path(percentEncoded: false)
        #expect(draft.selectedXcode == path)
        draft.selectedXcode = path
        try await refresh()
        #expect(pane.hasEdits && pane.canSave)
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try installation.developerDirectory() == xcode.developerDirectory)
        #expect(pane.report?.xcodeError == nil)
        #expect(!pane.canSave)

        // Returning to a readable selection leaves the picker free to follow the next external change.
        draft.selectedXcode = nil
        draft.selectedXcode = path
        #expect(!pane.hasEdits)
        try installation.saveDeveloperDirectory(nil)
        try await refresh()
        #expect(draft.selectedXcode == nil)
        #expect(!pane.canSave)

        draft.selectedXcode = path
        draft.selectedXcode = nil
        try unreadable.write(to: developer)
        try await refresh()
        let keep = try #require(pane.xcodeChoices.first { $0.title == "Keep saved Xcode" })
        #expect(draft.selectedXcode == keep.id)
        #expect(!pane.canSave)
        draft.selectedXcode = "relative"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(draft.errors[.xcode] != nil)
        draft.selectedXcode = keep.id
        #expect(draft.errors[.xcode] == nil)
        try installation.saveDeveloperDirectory(nil)
        try await refresh()
        #expect(draft.selectedXcode == nil)
        #expect(!pane.canSave)
        await runner.management.shutDown()
        await macs.shutDown()
    }

    @Test(arguments: [false, true])
    func reselectingUnreadStorageAndBuildServicePathsSurvivesRefresh(paired: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = managedMac(at: root)
        defer { await closeAuditLogs(runner) }
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        defer {
            await runner.management.shutDown()
            await macs.shutDown()
        }
        let installation = runner.installation
        let folder = root.appending(path: "Storage")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let storage = try await installation.requestStorageDirectory(folder)
        let service = try #require(try installation.saveBuildServiceExecutableURL(root.appending(path: "BuildService")))
        let (pane, refresh) = try await runnerPane(for: runner, paired: paired, macs: macs)
        let draft = try #require(pane.draft)
        let pending = installation.hostRoot.appending(path: "requested-storage-directory")
        let executable = installation.hostRoot.appending(path: "build-service-path")
        let unreadable = Data([0xff])
        func corruptRecords() async throws {
            try unreadable.write(to: pending)
            try unreadable.write(to: executable)
            try await refresh()
            #expect(pane.report?.storageReadError != nil && pane.report?.buildServiceError != nil)
        }
        func reselectPaths() {
            draft.storageDirectory = storage.path(percentEncoded: false)
            draft.buildService = service.path(percentEncoded: false)
        }

        // Input that matched a readable record was not an edit.
        reselectPaths()
        try await corruptRecords()
        #expect(!pane.hasEdits && !pane.canSave)
        draft.runnerLabels = "fast"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try installation.runnerLabels() == ["fast"])
        #expect(try Data(contentsOf: pending) == unreadable)
        #expect(try Data(contentsOf: executable) == unreadable)
        #expect(!pane.canSave)

        reselectPaths()
        #expect(pane.canSave)
        try await refresh()
        let report = try #require(pane.report)
        #expect(draft.editedFields(in: report) == [.storage, .buildService])
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(pane.report?.storageReadError == nil && pane.report?.buildServiceError == nil)
        #expect(try installation.requestedStorageDirectory() == storage)
        #expect(try installation.buildServiceExecutableURL() == service)
        #expect(!pane.canSave)

        // Returning to readable paths after a failed save must not queue them for a later unreadable report.
        draft.storageDirectory = "relative"
        draft.buildService = "relative"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(draft.errors[.storage] != nil && draft.errors[.buildService] != nil)
        reselectPaths()
        try await corruptRecords()
        #expect(!pane.canSave)
        reselectPaths()
        let replacement = try await installation.requestStorageDirectory(root)
        try installation.saveBuildServiceExecutableURL(nil)
        try await refresh()
        #expect(draft.storageDirectory == storage.path(percentEncoded: false))
        #expect(draft.buildService == service.path(percentEncoded: false))
        #expect(pane.hasEdits && pane.canSave)
        pane.revert()
        #expect(draft.storageDirectory == replacement.path(percentEncoded: false))
        #expect(draft.buildService.isEmpty)
        #expect(!pane.canSave)
    }

    @Test(arguments: [false, true])
    func savingALimitSkipsAStorageRetryIfTheFolderBecomesUnreadable(paired: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = managedMac(at: root)
        defer { await closeAuditLogs(runner) }
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        defer {
            await runner.management.shutDown()
            await macs.shutDown()
        }
        let installation = runner.installation
        _ = try installation.initializeStorage(at: root.appending(path: "Active"))
        runner.storagePreparationFailed(CocoaError(.fileWriteNoPermission))
        let (pane, _) = try await runnerPane(for: runner, paired: paired, macs: macs)
        #expect(pane.canSave && !pane.hasEdits)

        // The limit is saved first. Its reply is the first report of the unreadable folder.
        let pending = installation.hostRoot.appending(path: "requested-storage-directory")
        let unreadable = Data([0xff])
        try unreadable.write(to: pending)
        pane.draft?.pool.capacityInput = "2"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try runner.pool.configuration()?.maximumConcurrentJobs == 2)
        #expect(try Data(contentsOf: pending) == unreadable)
        #expect(pane.report?.storageReadError != nil)
        #expect(!pane.canSave)
    }

    @Test func aPairedRefreshPreservesTheSeparatorForTheNextRunnerLabel() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = managedMac(at: root)
        defer { await closeAuditLogs(runner) }
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        defer {
            await runner.management.shutDown()
            await macs.shutDown()
        }
        let (pane, refresh) = try await runnerPane(for: runner, paired: true, macs: macs)
        let draft = try #require(pane.draft)
        draft.runnerLabels = "fast"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try runner.installation.runnerLabels() == ["fast"])

        draft.runnerLabels += ", "
        try await refresh()
        #expect(draft.runnerLabels == "fast, ")
        #expect(!pane.hasEdits && !pane.canSave)

        draft.runnerLabels += "slow"
        #expect(pane.hasEdits && pane.canSave)
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try runner.installation.runnerLabels() == ["fast", "slow"])
    }

    @Test func labelSeparatorsDoNotReplaceUnreadLabelsAfterRestart() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecretStore()
        let runner = managedMac(store: store, at: root)
        defer { await closeAuditLogs(runner) }
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let (pane, _) = try await runnerPane(for: runner, paired: true, macs: macs)
        let mac = try #require(pane.listedMac)
        let draft = try #require(pane.draft)
        draft.runnerLabels = " , , "
        #expect(!pane.hasEdits && !pane.canSave)

        await runner.management.shutDown()
        let labels = runner.installation.hostRoot.appending(path: "runner-labels")
        let unreadable = Data([0xff])
        try unreadable.write(to: labels)
        let restarted = managedMac(store: store, at: root)
        defer { await closeAuditLogs(restarted) }
        defer {
            await restarted.management.shutDown()
            await macs.shutDown()
        }
        await restarted.refreshPoolStatus()
        restarted.management.start()
        try await waitForObservation { restarted.management.managementPort != nil }
        await macs.checkStatus(of: mac.id, at: try local(restarted.management.managementPort))
        #expect(pane.report?.runnerLabelsReadError != nil)
        #expect(!pane.hasEdits && !pane.canSave)

        draft.pool.capacityInput = "2"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try restarted.pool.configuration()?.maximumConcurrentJobs == 2)
        #expect(try Data(contentsOf: labels) == unreadable)
    }

    @Test(arguments: [RunnerSetting.xcode, .runnerLabels])
    func clearingASettingSurvivesAnUnreadableReportAfterRestart(_ field: RunnerSetting) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        try installation.saveRunnerLabels(["fast"])
        try installation.saveDeveloperDirectory(xcode.developerDirectory)
        let store = MemorySecretStore()
        let runner = managedMac(store: store, at: root)
        defer { await closeAuditLogs(runner) }
        await runner.configureDefaultPool()
        await runner.refreshPoolStatus()
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let mac = try await pair(macs, with: runner.management)
        try await waitForObservation { runner.management.managementPort != nil }
        await macs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        let pane = MacPaneModel(macs: macs, id: mac.id, removed: {})
        let draft = try #require(pane.draft)
        #expect(draft.selectedXcode == xcode.developerDirectory.path(percentEncoded: false))
        #expect(draft.runnerLabels == "fast")
        draft.selectedXcode = "relative"
        draft.runnerLabels = "self-hosted"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(draft.errors[.xcode] != nil && draft.errors[.runnerLabels] != nil)
        // Only the field being cleared is still edited when the runner restarts.
        draft.selectedXcode = field == .xcode ? nil : xcode.developerDirectory.path(percentEncoded: false)
        draft.runnerLabels = field == .runnerLabels ? "" : "fast"
        #expect(pane.canSave)

        await runner.management.shutDown()
        let labels = installation.hostRoot.appending(path: "runner-labels")
        let developer = installation.hostRoot.appending(path: "developer-directory")
        let unreadable = Data([0xff])
        try unreadable.write(to: labels)
        try unreadable.write(to: developer)
        let restarted = managedMac(store: store, at: root)
        defer { await closeAuditLogs(restarted) }
        defer {
            await restarted.management.shutDown()
            await macs.shutDown()
        }
        await restarted.refreshPoolStatus()
        restarted.management.start()
        try await waitForObservation { restarted.management.managementPort != nil }
        await macs.checkStatus(of: mac.id, at: try local(restarted.management.managementPort))
        let report = try #require(pane.report)
        #expect(report.xcodeError != nil && report.runnerLabelsReadError != nil)
        #expect(draft.selectedXcode == (field == .xcode ? nil : MacPaneModel.XcodeChoice.keepSaved.id))
        #expect(draft.runnerLabels.isEmpty)
        #expect(draft.editedFields(in: report) == [field])
        #expect(pane.hasEdits && pane.canSave)
        pane.save()
        try await waitUntil { !pane.isSaving }
        if field == .xcode {
            #expect(try installation.developerDirectory() == nil)
            #expect(try Data(contentsOf: labels) == unreadable)
            #expect(pane.report?.xcodeError == nil)
        } else {
            #expect(try installation.runnerLabels().isEmpty)
            #expect(try Data(contentsOf: developer) == unreadable)
            #expect(pane.report?.runnerLabelsReadError == nil)
        }
        #expect(!pane.canSave)
    }

    @Test func aPairedSaveEndsEditsEvenIfTheRunnerCannotReadThePathsItSaved() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = managedMac(at: root)
        defer { await closeAuditLogs(runner) }
        await runner.configureDefaultPool()
        await runner.refreshPoolStatus()
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let mac = try await pair(macs, with: runner.management)
        let hostRoot = runner.installation.hostRoot
        let server = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            guard case .settings(let action) = request else { throw HostLinkError.unexpectedReply }
            let record: String? = switch action {
            case .saveXcode: "developer-directory"
            case .saveBuildService: "build-service-path"
            case .saveStorage: "requested-storage-directory"
            default: nil
            }
            if let record {
                guard case .settings = await runner.answer(action) else { throw HostLinkError.unexpectedReply }
                try Data([0xff]).write(to: hostRoot.appending(path: record))
                await runner.refreshPoolStatus()
            }
            try await reply(await runner.answer(.read))
        }
        defer {
            server.task.cancel()
            await runner.management.shutDown()
            await macs.shutDown()
        }
        await macs.checkStatus(of: mac.id, at: server.endpoint)
        let pane = MacPaneModel(macs: macs, id: mac.id, removed: {})
        let draft = try #require(pane.draft)
        draft.selectedXcode = xcode.developerDirectory.path(percentEncoded: false)
        draft.buildService = root.appending(path: "BuildService").path(percentEncoded: false)
        draft.storageDirectory = root.path(percentEncoded: false)
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(pane.report?.savedDeveloperDirectory == xcode.developerDirectory)
        #expect(pane.report?.xcodeError != nil)
        #expect(pane.report?.buildServiceError != nil)
        #expect(pane.report?.storageReadError != nil)
        #expect(draft.errors.isEmpty)
        #expect(!pane.hasEdits && !pane.canSave)
    }

    @Test func theCoordinatorReadsAndChangesARunnersSettings() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = managedMac(at: root)
        defer { await closeAuditLogs(managed) }
        let active = try managed.installation.initializeStorage(at: root.appending(path: "Active"))
        managed.storageDidBecomeAvailable(active)
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let mac = try await pair(macs, with: managed.management)
        await managed.configureDefaultPool()
        await managed.refreshPoolStatus()
        try await waitForObservation { managed.management.managementPort != nil }
        let endpoint = try local(managed.management.managementPort)

        // Leaving the pane as its shared read starts must still deliver the answer to the other observers.
        let read = Task { await macs.checkStatus(of: mac.id, at: endpoint) }
        withObservationTracking { _ = macs.status(of: mac.id) } onChange: { read.cancel() }
        await read.value
        let settings = try #require(macs.settings[mac.id])
        #expect(macs.status(of: mac.id) == .online)
        #expect(settings.report?.poolStatus?.configuration.maximumConcurrentJobs == HostInstallation.defaultMaximumConcurrentJobs)
        #expect(settings.runnerDraft.pool.capacityInput == String(HostInstallation.defaultMaximumConcurrentJobs))

        settings.runnerDraft.pool.capacityInput = "-1"
        await macs.applyPoolConfiguration(of: mac.id)
        #expect(settings.runnerDraft.errors[.pool] == "Enter a whole number of zero or more for each job limit.")
        settings.runnerDraft.pool.capacityInput = "3"
        settings.runnerDraft.pool.keepsSimulatorsForever = true
        await macs.applyPoolConfiguration(of: mac.id)
        #expect(settings.runnerDraft.errors[.pool] == nil)
        let savedPool = try #require(try managed.pool.configuration())
        #expect(savedPool.maximumConcurrentJobs == 3 && savedPool.simulatorRetention == .forever)
        #expect(settings.report?.poolStatus?.configuration.maximumConcurrentJobs == 3)
        // The Mac's own window shows the change, as it does for any change it did not make.
        #expect(managed.runnerDraft.pool.capacityInput == "3")

        settings.runnerDraft.storageDirectory = "Storage"
        await macs.saveStorageDirectory(of: mac.id)
        #expect(settings.runnerDraft.errors[.storage] == "Enter an absolute folder path.")
        let storage = root.appending(path: "Storage")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        settings.runnerDraft.storageDirectory = storage.path(percentEncoded: false)
        await macs.saveStorageDirectory(of: mac.id)
        #expect(settings.runnerDraft.errors[.storage] == nil)
        #expect(managed.savedStorageDirectory == (try managed.installation.requestedStorageDirectory()))
        #expect(settings.report?.savedStorageDirectory == managed.savedStorageDirectory)

        let saved = managed.savedStorageDirectory
        let occupied = root.appending(path: "Occupied")
        try FileManager.default.createDirectory(at: occupied.appending(path: "Work"), withIntermediateDirectories: true)
        managed.runnerDraft.storageDirectory = occupied.path(percentEncoded: false)
        await managed.saveStorageSelection()
        settings.runnerDraft.storageDirectory = occupied.path(percentEncoded: false)
        await macs.saveStorageDirectory(of: mac.id)
        #expect(managed.runnerDraft.errors[.storage] == "Could not save the storage folder: The chosen folder already contains Work. Choose a different folder so existing files are preserved.")
        #expect(settings.runnerDraft.errors[.storage] == managed.runnerDraft.errors[.storage])
        #expect(settings.report?.savedStorageDirectory == saved)
        #expect(try managed.installation.requestedStorageDirectory() == saved)

        // The Mac lists its own Xcodes, and saves the one that its jobs use when they name none.
        #expect(settings.report?.installedXcodes == [xcode])
        #expect(settings.runnerDraft.selectedXcode == nil)
        settings.runnerDraft.selectedXcode = xcode.developerDirectory.path(percentEncoded: false)
        await macs.saveXcodeSelection(of: mac.id)
        #expect(settings.runnerDraft.errors[.xcode] == nil)
        #expect(try managed.installation.developerDirectory() == xcode.developerDirectory)
        #expect(settings.report?.savedXcodeIsMissing == false)
        // The Mac's own window shows the selection, and an Xcode that is no longer installed is reported.
        #expect(managed.runnerDraft.selectedXcode == settings.runnerDraft.selectedXcode)
        let editor = MacPaneModel(macs: macs, id: mac.id, removed: {})
        editor.draft?.selectedXcode = nil
        try managed.installation.saveDeveloperDirectory(URL(filePath: "/Applications/Removed.app/Contents/Developer"))
        await managed.refreshPoolStatus()
        await macs.checkStatus(of: mac.id, at: endpoint)
        #expect(settings.report?.savedXcodeIsMissing == true)
        let reopened = MacPaneModel(macs: macs, id: mac.id, removed: {})
        #expect(reopened.hasEdits && settings.runnerDraft.selectedXcode == nil)
        reopened.revert()
        #expect(editor.draft?.selectedXcode == "/Applications/Removed.app/Contents/Developer")

        // The Mac saves the build service that its jobs use when they name none, and reports one that is not there.
        settings.runnerDraft.buildService = "BuildService"
        await macs.saveBuildService(of: mac.id)
        #expect(settings.runnerDraft.errors[.buildService] == "Enter an absolute path to a build service's executable.")
        let buildService = root.appending(path: "BuildService")
        settings.runnerDraft.buildService = buildService.path(percentEncoded: false)
        await macs.saveBuildService(of: mac.id)
        #expect(settings.runnerDraft.errors[.buildService] == nil)
        #expect(try managed.installation.buildServiceExecutableURL() == buildService)
        #expect(settings.report?.savedBuildServiceIsMissing == true)
        #expect(managed.runnerDraft.buildService == settings.runnerDraft.buildService)
        settings.runnerDraft.buildService = ""
        await macs.saveBuildService(of: mac.id)
        #expect(try managed.installation.buildServiceExecutableURL() == nil)
        #expect(settings.report?.savedBuildServiceIsMissing == false)

        // The Mac keeps the labels of its runners, and its coordinator reads them with its runner folders and
        // records those that it put on the runners.
        settings.runnerDraft.runnerLabels = "Fast, metal"
        #expect(await macs.saveRunnerLabels(of: mac.id))
        #expect(try managed.installation.runnerLabels() == ["fast", "metal"])
        #expect(settings.runnerDraft.runnerLabels == "fast, metal")
        #expect(managed.runnerDraft.runnerLabels == "fast, metal")
        settings.runnerDraft.runnerLabels = "fast, self-hosted"
        #expect(await !macs.saveRunnerLabels(of: mac.id))
        #expect(settings.runnerDraft.errors[.runnerLabels] == "Every runner already has the label self-hosted.")
        let runnerMac = PairedRunnerMac(id: mac.id, macs: macs)
        #expect(try await runnerMac.runners().labels == ["fast", "metal"])
        try await runnerMac.markLabelsApplied(["fast"])
        #expect(try managed.installation.appliedRunnerLabels() == ["fast"])

        // A paused Mac keeps that state across launches, and its own window shows it.
        #expect(settings.report?.isPaused == false)
        await macs.setPaused(true, of: mac.id)
        #expect(settings.pauseError == nil)
        #expect(settings.report?.isPaused == true)
        #expect(managed.isPaused)
        #expect(managedMac(at: root).isPaused)
        await macs.setPaused(false, of: mac.id)
        #expect(settings.report?.isPaused == false)
        #expect(!managedMac(at: root).isPaused)

        // The saved folder waits for the Mac's next launch. A service that launchd started restarts itself when asked.
        #expect(settings.report?.storageChangeIsPending == true)
        // A service that someone started another way is restarted by them.
        #expect(settings.report?.canRestart == false)
        guard case .refused(let refusal) = await managed.answer(.restart) else {
            Issue.record("A service that launchd did not start accepted a restart.")
            return
        }
        #expect(refusal == "\(HostPane.macName) cannot restart XcodeHomeRunner by itself. Restart it on that Mac.")
        var restarts = 0
        managed.restartHost = { restarts += 1 }
        await macs.checkStatus(of: mac.id, at: endpoint)
        #expect(settings.report?.canRestart == true)
        await macs.restart(mac.id)
        #expect(settings.restartError == nil)
        try await waitUntil { restarts == 1 }
        // From the accepted request on, the Mac takes no change that the restart would lose.
        #expect(!managed.canEditStorage)

        // A failed refresh keeps the time of the last successful read.
        let readAt = settings.readAt
        await managed.management.shutDown()
        await macs.checkStatus(of: mac.id, at: endpoint)
        guard case .unreachable = macs.status(of: mac.id) else {
            Issue.record("Expected the Mac to be unreachable, not \(macs.status(of: mac.id))")
            return
        }
        #expect(settings.readAt == readAt)

        await macs.shutDown()
    }

    @Test func managedRunnerFetchesPackagesThroughItsCoordinator() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Coordinator", at: root)
        defer { await closeAuditLogs(host) }
        let runnerRoot = root.appending(path: "Runner")
        let store = MemorySecretStore()
        let original = managedMac(store: store, at: runnerRoot)
        defer { await closeAuditLogs(original) }
        original.github.enablePackageAccess(on: original.installation)
        let mac = try await pair(host.managedMacs, with: original.management)
        try await waitUntil { FileManager.default.fileExists(atPath: original.installation.packageGitConfiguration.path) }
        await original.github.shutDown()
        let saved = try #require(store.read())
        await original.management.shutDown()
        try store.write(Data())
        let runner = managedMac(store: store, at: runnerRoot)
        defer { await closeAuditLogs(runner) }
        runner.github.enablePackageAccess(on: runner.installation)
        await runner.github.preparePackageAccess()
        #expect(!FileManager.default.fileExists(atPath: runner.installation.packageGitConfiguration.path))
        await #expect(throws: HostSettingsError.self) { try await runner.answer(pairing: HostPairingRequest.allow(.client)) }
        try store.write(saved)
        await #expect(throws: HostSettingsError.self) { try await runner.answer(pairing: HostPairingRequest.allow(.coordinator)) }
        #expect(runner.management.coordinator?.id == mac.id)
        #expect(runner.management.pairingWindow == nil)
        try await waitUntil { FileManager.default.fileExists(atPath: runner.installation.packageGitConfiguration.path) }
        let name = "OwNeR/LiBraRy"
        // Hold the last bytes until the runner has received the start of the Git response.
        let result = root.appending(path: "response")
        let relay = Process()
        relay.executableURL = URL(filePath: "/usr/bin/python3")
        relay.arguments = ["-I", "-c", """
            from http.server import BaseHTTPRequestHandler, HTTPServer
            import os, sys, time
            class Git(BaseHTTPRequestHandler):
                def log_message(self, *args): pass
                def do_POST(self):
                    body = self.rfile.read(int(self.headers['Content-Length']))
                    valid = (self.path == '/OwNeR/LiBraRy.git/git-upload-pack' and
                             self.headers['Authorization'] == 'Bearer test' and self.headers['Git-Protocol'] == 'version=2')
                    self.send_response(200 if valid else 403)
                    self.send_header('Content-Type', 'application/x-git-upload-pack-result')
                    self.end_headers()
                    self.wfile.write(body[:256])
                    self.wfile.flush()
                    deadline = time.monotonic() + 10
                    while os.stat(sys.argv[1]).st_size < 256:
                        if time.monotonic() > deadline: return
                        time.sleep(.02)
                    self.wfile.write(body[256:])
            server = HTTPServer(('127.0.0.1', 0), Git)
            print(server.server_port, flush=True)
            server.timeout = 30
            server.handle_request()
            """, result.path(percentEncoded: false)]
        let portPipe = Pipe()
        relay.standardOutput = portPipe
        try relay.run()
        defer { if relay.isRunning { relay.terminate() } }
        portPipe.fileHandleForWriting.closeFile()
        let portText = String(decoding: portPipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)))
        let config = host.installation.packageGitConfiguration.deletingPathExtension().appendingPathExtension("json")
        try FileManager.default.createDirectory(at: host.installation.hostRoot, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["port": Int(port), "authorization": "Bearer test"]).write(to: config)

        let (server, endpoint) = try await listener(key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) {
            request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }
        let body = Data((0..<(96 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        let source = root.appending(path: "request")
        try body.write(to: source)
        try Data().write(to: result)
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: result)
        defer { try? input.close(); try? output.close() }
        let fetch = PackageFetch(repository: name, operation: .uploadPack, protocolV2: true, gzip: false)
        try await fetch.transfer(to: endpoint, coordinator: mac.pairing, input: input, output: output)
        let received = try Data(contentsOf: result)
        let newline = try #require(received.firstIndex(of: 10))
        let headers = try JSONDecoder().decode(PackageFetch.Response.self, from: received[..<newline])
        #expect(headers.status == 200)
        #expect(received.suffix(from: newline + 1) == body)

        // A coordinator that is not signed in answers with a status, which Git on the runner reports whatever the text says.
        try FileManager.default.removeItem(at: config)
        let answered = try Int(output.offset())
        try await fetch.transfer(to: endpoint, coordinator: mac.pairing, input: input, output: output)
        let denial = try Data(contentsOf: result).dropFirst(answered)
        let end = try #require(denial.firstIndex(of: 10))
        #expect(try JSONDecoder().decode(PackageFetch.Response.self, from: denial[..<end]).status == 403)
        let reason = "Sign in to GitHub on the coordinator to fetch private packages."
        #expect(String(decoding: denial.suffix(from: end + 1), as: UTF8.self) == reason)

        // An earlier coordinator refused the request instead. The fetch fails with its reason.
        let (earlier, refusing) = try await listener(key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) { _, reply, _ in
            try await reply(.refused(reason))
        }
        defer { earlier.cancel() }
        let refusal = try await #require(throws: HostSettingsError.self) {
            try await fetch.transfer(to: refusing, coordinator: mac.pairing, input: input, output: output)
        }
        #expect(refusal.message == reason)

        await runner.github.shutDown()
        await runner.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func damagedJobDefaultsDoNotPreventEndingManagement() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Coordinator", at: root.appending(path: "Host"))
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        _ = try await pair(host.managedMacs, with: runner.management)
        var options = HostJobOptions()
        options.environment = [.init(name: "GROUP", value: "managed")]
        try await runner.applyJobOptions(options, from: #require(runner.management.coordinator?.id))
        let file = runner.installation.hostRoot.appending(path: "JobDefaults/options.json")
        try Data("damaged".utf8).write(to: file)
        await runner.management.stopManagement()
        #expect(runner.management.coordinator == nil)
        #expect(runner.jobOptionsReadError != nil)
        await runner.management.shutDown()
        await host.managedMacs.shutDown()
    }

    @Test(arguments: [false, true])
    func theCoordinatorRegistersAndRemovesRunnersOnAPairedMac(switchesToVM: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 1, fullName: "owner/Project", isPrivate: true, visibility: "private")
        let installs = Installs()
        // The managed runner has no GitHub sign-in, so any GitHub request from it fails the test.
        let client = await GitHubTestTransport([]).client
        let managed = managedMac(at: root) { installation in
            try? GitHubHostConfiguration(repositories: [repository])
                .save(to: installation.hostRoot.appending(path: "github-host.json"))
            return GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
                installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory), client: client,
                authentication: GitHubAuthentication(clientID: "app", client: client, store: MemorySecretStore()),
                provisioner: RunnerProvisioner(
                    installation: installation, installerURL: root.appending(path: "unused-installer.sh"), client: client,
                    hostName: "Managed Runner", prepareArchive: { _ in installation.homeDirectory.appending(path: "runner.tar.gz") },
                    installRunner: { request in try await installs.install(request, in: installation, agentID: 2) }
                )
            )
        }
        defer { await closeAuditLogs(managed) }
        managed.github.storageIsReady = true
        try await managed.pool.configure(maximumConcurrentJobs: 1)
        await managed.refreshPoolStatus()
        let newRunner = RunnerProvisioner.runnerName(hostName: "Managed Runner", repository: repository, slot: 1)
        let newRunnerFolder = try managed.installation.runnersRoot().appending(path: newRunner)

        let installation = HostInstallation(homeDirectory: root.appending(path: "Coordinator"))
        let existing = try installation.runnersRoot().appending(path: "existing")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data(#"{"agentId":1,"agentName":"existing","gitHubUrl":"https://github.com/owner/Project"}"#.utf8)
            .write(to: existing.appending(path: ".runner"))
        try Data().write(to: existing.appending(path: ".xcode-runner-host"))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let listing: [GitHubTestTransport.Reply] = [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}]}"#),
        ]
        func runners(_ runners: [(id: Int, name: String)]) -> GitHubTestTransport.Reply {
            let listed = runners.map { #"{"id":\#($0.id),"name":"\#($0.name)","status":"online","busy":false,"labels":[]}"# }
            return .init(path: "/repos/owner/Project/actions/runners", body: #"{"runners":[\#(listed.joined(separator: ","))]}"#)
        }
        let bothRunners = runners([(1, "existing"), (2, newRunner)])
        let publicListing: [GitHubTestTransport.Reply] = [
            listing[0],
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":false,"visibility":"public"}]}"#),
        ]
        let transport = GitHubTestTransport(listing + [
            // Selecting the repository leaves this Mac's runner and registers one on the managed runner.
        ] + listing + [
            runners([(1, "existing")]),
            .init(path: "/repos/owner/Project/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            runners([(1, "existing")]),
            .init(path: "/repos/owner/Project/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repos/actions/runner/releases/latest", body: #"{"assets":[{"name":"actions-runner-osx-arm64-2.338.0.tar.gz","browser_download_url":"https://example.invalid/runner.tar.gz","digest":"sha256:\#(String(repeating: "a", count: 64))"}]}"#),
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration-token"}"#),
            bothRunners,
        ] + (switchesToVM ? publicListing : listing) + [
            // Unlinking or making the repository public retires the coordinator's runner first.
            bothRunners, bothRunners,
            .init(path: "/repos/owner/Project/actions/runners/1", body: "", status: 204),
        ] + (switchesToVM ? publicListing : []) + listing + [
            // The next synchronization reads the managed runner again and removes its runner.
            runners([(2, newRunner)]), runners([(2, newRunner)]), runners([(2, newRunner)]), runners([(2, newRunner)]),
            .init(path: "/repos/owner/Project/actions/runners/2", body: "", status: 204),
        ])
        let coordinatorClient = await transport.client
        let pool = HostExecutionPool(directory: installation.poolDirectory)
        try await pool.configure(maximumConcurrentJobs: 1)
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let coordinator = HostSettingsModel(
            installation: installation,
            github: GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
                installation: installation, pool: pool, client: coordinatorClient,
                authentication: GitHubAuthentication(clientID: "app", client: coordinatorClient, store: store)
            ),
            management: HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false),
            managedMacs: macs
        )
        defer { await closeAuditLogs(coordinator) }
        let mac = try await pair(macs, with: managed.management)
        try await waitForObservation { managed.management.managementPort != nil }
        await macs.checkStatus(of: mac.id, at: try local(managed.management.managementPort))
        await coordinator.github.restore()
        coordinator.github.storageIsReady = true

        #expect(try await coordinator.github.updateRepositorySelection([repository.id]) == nil)
        let request = try #require(await installs.requests.first)
        #expect(await installs.requests.count == 1)
        #expect(request.registrationToken == "registration-token")
        #expect(request.runnerName == newRunner)
        let status = try #require(coordinator.github.runnerStatuses.first)
        #expect(status.desiredCount == 2)
        #expect(status.onlineCount == 2)
        #expect(status.errorMessage == nil)
        // The managed runner does not register runners from its own selection while it is managed.
        #expect(try await managed.github.updateRepositorySelection([repository.id])?.contains("Coordinator registers this Mac's runners") == true)

        await managed.management.shutDown()
        if switchesToVM {
            macs.settings(of: mac.id)?.show(publicVM: .init(repositoryID: repository.id, repository: repository.fullName, state: .waitingForJob))
            await coordinator.github.synchronize()
            #expect(coordinator.github.runnerStatuses.first?.isUnlinked == true)
            #expect(coordinator.github.runnerStatuses.first?.errorMessage?.contains("Managed") == true)
        }
        let unlinkMessage = try await coordinator.github.updateRepositorySelection([])
        let problem = switchesToVM ? "Update the public runner" : "The Mac could not be reached"
        #expect(unlinkMessage?.contains("Managed: \(problem)") == true)
        #expect(try RunnerDirectory(url: existing).isRemoved())
        #expect(try !RunnerDirectory(url: newRunnerFolder).isRemoved())
        let record = installation.hostRoot.appending(path: "github-host.json")
        #expect(try GitHubHostConfiguration.load(from: record).unlinkedRepositories == [repository])

        // The listener keeps its last port after shutting down, so the new one is awaited.
        let stoppedPort = managed.management.managementPort
        managed.management.start()
        try await waitForObservation { managed.management.managementPort.map { $0 != stoppedPort } ?? false }
        await macs.checkStatus(of: mac.id, at: try local(managed.management.managementPort))
        let defaults = managed.installation.hostRoot.appending(path: "JobDefaults/options.json")
        try FileManager.default.createDirectory(at: defaults.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: defaults)
        managed.refreshJobOptions()
        #expect(managed.jobOptionsReadError != nil)
        await coordinator.github.synchronize()
        #expect(coordinator.github.errorMessage == nil)
        #expect(try RunnerDirectory(url: newRunnerFolder).isRemoved())
        #expect(coordinator.github.runnerStatuses.isEmpty)
        #expect(try GitHubHostConfiguration.load(from: record).unlinkedRepositories.isEmpty)
        #expect(await transport.requests.count == 25 + (switchesToVM ? publicListing.count : 0))

        await managed.management.shutDown()
        await macs.shutDown()
    }

    @Test func theAddRunnerSheetSetsUpThisMacAndAllowsThePairingThatShowsTheCoordinatorsCode() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // The service that the installer starts on this Mac, which answers once it is installed.
        let thisMac = managedMac(named: HostPane.macName, at: root)
        defer { await closeAuditLogs(thisMac) }
        let storage = try thisMac.installation.initializeStorage()
        await thisMac.configureDefaultPool()
        await thisMac.refreshPoolStatus()
        #expect(thisMac.poolStatus?.configuration.macOSJobs == 0)
        await thisMac.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        var isInstalled = false
        let setup = ThisMacSetup(install: { disk in
            #expect(disk == nil)
            isInstalled = true
        }, pairing: { request in
            guard isInstalled else { throw HostSettingsError("This Mac has no service.") }
            return try await thisMac.answer(pairing: request)
        }, hasHost: { isInstalled })
        let host = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let login = ClientLogin(setup: setup, isEnabled: { !isInstalled })
        login.refreshLoginItem()
        #expect(login.enabled)

        let sheet = AddMacModel(macs: host, thisMac: login.setup)
        #expect(setup.xcodeStorageWarning == nil)
        sheet.thisMac?.start()
        try await waitUntil { setup.phase == .waiting && setup.xcodeStorageWarning != nil }
        let report = try await thisMac.answer(pairing: .read)
        let volume = try #require(report.xcodeStorageAccessDeniedOnVolume)
        #expect(setup.xcodeStorageWarning?.contains(volume) == true)
        #expect(HostSettingsReport(thisMac).xcodeStorageWarning == nil)
        await thisMac.refreshXcodeStorageAccess(in: storage) { _, _, _ in .exited(0) }
        try await waitUntil { setup.xcodeStorageWarning == nil }
        #expect(!login.enabled)
        #expect(thisMac.management.pairingWindow?.role == .coordinator)
        try await waitForObservation { thisMac.management.pairingWindow?.port != nil }

        let pairing = Task { try await host.pair(at: try local(thisMac.management.pairingWindow?.port)) }
        try await waitForObservation { host.codeConfirmation != nil }
        let code = try #require(host.codeConfirmation?.code)
        // Another code than the service's is one that another Mac showed, and the local service refuses it.
        await #expect(throws: HostSettingsError.self) { try await setup.allowPairing(showing: code == "000000" ? "111111" : "000000") }
        await #expect(throws: (any Error).self) { _ = try await pairing.value }
        #expect(thisMac.management.coordinator == nil)

        setup.start()
        try await waitForObservation { setup.phase == .waiting && thisMac.management.pairingWindow?.port != nil }
        sheet.start()
        defer { sheet.stop() }
        host.pairableMacsChanged([.init(id: "this", name: HostPane.macName, endpoint: try local(thisMac.management.pairingWindow?.port))])
        sheet.pair()
        try await waitUntil { sheet.isPairingThisMac }
        #expect(sheet.codeRequest == nil)
        sheet.pairThisMac()
        try await waitUntil { sheet.isChoosingMac }
        let runner = try #require(host.macs.first)
        #expect(thisMac.management.coordinator?.name == "Coordinator")

        // General stays open when the sheet closes and the coordinator later removes this Mac.
        setup.sectionAppeared()
        defer { setup.sectionDisappeared() }
        try await waitForObservation { setup.phase == .managed && thisMac.management.managementPort != nil }
        await host.checkStatus(of: runner.id, at: try local(thisMac.management.managementPort))
        await host.remove(runner.id)
        try #require(thisMac.management.coordinator == nil)
        try await waitUntil { setup.phase == .ended }
        setup.start()
        try await waitUntil { setup.phase == .waiting }
        #expect(thisMac.management.pairingWindow?.role == .coordinator)

        await thisMac.management.shutDown()
        await host.shutDown()
    }

    @Test func addingThisMacKeepsPollingWhenTheCoordinatorLosesItsConfirmationReply() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Coordinator", at: root.appending(path: "Coordinator"))
        let runner = managedMac(named: HostPane.macName, at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        let client = PairedMacs(store: MemorySecretStore(), name: HostPane.macName, role: .client, browses: false)
        let shown = try await pair(client, with: host.management)
        let confirmationCount = Mutex(0)
        let delayed = Mutex<ManagedMacsReport?>(nil)
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read):
                try await reply(await host.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await host.github.answer(.read))
                guard case .macs(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.macs(await host.managedMacsRelay.report(for: shown.id, on: host)))
            case .macs(let change):
                if case .confirmCode = change {
                    // Lose the first request, then lose only the reply to the retry.
                    if confirmationCount.withLock({ $0 += 1; return $0 }) == 1 { throw NWError.posix(.ECONNRESET) }
                    let previous = await host.managedMacsRelay.report(for: shown.id, on: host)
                    delayed.withLock { $0 = previous }
                    _ = await host.managedMacsRelay.answer(change, from: shown.id, on: host)
                    throw NWError.posix(.ECONNRESET)
                }
                if let previous = delayed.withLock({ $0 }) { return try await reply(.macs(previous)) }
                try await reply(await host.managedMacsRelay.answer(change, from: shown.id, on: host).reply)
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer {
            server.task.cancel()
            await client.shutDown()
            await host.managedMacsRelay.shutDown()
            await host.managedMacs.shutDown()
            await host.management.shutDown()
        }
        await client.checkStatus(of: shown.id, at: server.endpoint)
        let setup = ThisMacSetup(install: { _ in }, pairing: { try await runner.answer(pairing: $0) }, hasHost: { true })
        let sheet = AddMacModel(macs: client.macsManaged(by: shown.id), thisMac: setup)
        var paired: ListedMac?
        sheet.onFinish = { paired = $0 }
        sheet.start()
        defer { sheet.stop(); await runner.management.shutDown() }
        setup.start()
        try await waitForObservation { host.managedMacs.isDiscovering && runner.management.pairingWindow?.port != nil }
        let endpoint = try local(runner.management.pairingWindow?.port)
        host.managedMacs.pairableMacsChanged([.init(id: "this", name: HostPane.macName, endpoint: endpoint)])
        try await waitUntil { sheet.selection == "this" }
        sheet.pair()
        try await waitUntil { sheet.isPairingThisMac }
        sheet.pairThisMac()
        try await waitUntil { sheet.retryMessage != nil }
        #expect(runner.management.pairingWindow?.request?.isAllowed == true)
        sheet.retryConfirmation()
        try await waitUntil { setup.phase == .managed && sheet.retryMessage != nil }
        #expect(sheet.codeRequest == nil)
        delayed.withLock { $0 = nil }
        try await waitUntil { sheet.isChoosingMac }
        #expect(sheet.errorMessage == nil && sheet.retryMessage == nil)
        #expect(try #require(paired).id == runner.management.coordinator?.id)
    }

    private func waitForSheetDismissal(in window: NSWindow, performing action: () -> Void) async throws {
        let (events, completion) = AsyncStream<Void>.makeStream()
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification, object: window, queue: nil
        ) { _ in completion.finish() }
        defer { NotificationCenter.default.removeObserver(observer) }
        action()
        for await _ in events {}
        try Task.checkCancellation()
        #expect(window.attachedSheet == nil)
    }

    @Test func clientVerifiesTheCoordinatorsCodeInRapportUI() async throws {
        _ = NSApplication.shared
        let coordinator = HostManagement(store: MemorySecretStore(), name: "Coordinator", advertises: false)
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let model = AddMacModel(macs: client)
        let sheet = AddMacViewController(model: model)
        let window = NSWindow(contentViewController: sheet)
        sheet.viewDidAppear()
        model.start()
        defer {
            sheet.viewWillDisappear()
            window.contentViewController = nil
            model.stop()
        }
        var finished = false
        model.onFinish = { _ in finished = true }
        func request() async throws {
            let endpoint = try await waitToPair(coordinator, as: .client)
            client.pairableMacsChanged([.init(id: "coordinator", name: coordinator.name, endpoint: endpoint)])
            model.pair()
            try await waitUntil {
                model.errorMessage != nil || (coordinator.pairingWindow?.request?.code != nil &&
                    window.attachedSheet?.firstResponder?.responds(to: NSSelectorFromString("text")) == true)
            }
            try #require(model.errorMessage == nil)
        }
        // Dismissing the PIN prompt after a refusal leaves Add Mac open to retry.
        try await request()
        try await waitForSheetDismissal(in: window) { coordinator.refusePairing() }
        try await waitForObservation { model.isChoosingMac }
        #expect(!finished && model.errorMessage != nil)

        try await request()
        let code = try #require(coordinator.pairingWindow?.request?.code)
        let editor = try #require(window.attachedSheet?.firstResponder as? NSView)
        func enter(_ digits: String) {
            for digit in digits { editor.insertText(String(digit)) }
        }
        enter(code == "000000" ? "111111" : "000000")
        try await waitUntil { (editor.value(forKey: "text") as? String)?.isEmpty == true || model.codeRequest == nil }
        #expect(model.codeRequest != nil)
        try await waitForSheetDismissal(in: window) { enter(code) }
        try await waitForObservation { model.codeConfirmation?.isConfirmed == true }
        #expect(!finished && client.macs.isEmpty)
        coordinator.allowPairing()
        try await waitForObservation { model.isChoosingMac }
        #expect(finished)
        #expect(client.clientHost?.name == "Coordinator")
        await coordinator.shutDown()
        await client.shutDown()
    }

    @Test func cancellingTheRunnerCodePromptStopsPairing() async throws {
        _ = NSApplication.shared
        let runner = HostManagement(store: MemorySecretStore(), name: "Runner", advertises: false)
        let coordinator = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let model = AddMacModel(macs: coordinator)
        let sheet = AddMacViewController(model: model)
        let parent = NSViewController()
        parent.view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let window = NSWindow(contentViewController: parent)
        defer { window.contentViewController = nil }
        var cancelled = false
        model.onFinish = { mac in
            cancelled = mac == nil
            parent.dismiss(sheet)
        }
        parent.presentAsSheet(sheet)
        try await waitForObservation { coordinator.isDiscovering }
        coordinator.pairableMacsChanged([.init(id: "runner", name: runner.name, endpoint: try await waitToPair(runner))])
        model.pair()
        try await waitUntil { model.errorMessage != nil || window.attachedSheet?.attachedSheet != nil }
        let prompt = try #require(window.attachedSheet?.attachedSheet)
        try await waitForSheetDismissal(in: window) { prompt.cancelOperation(nil) }
        try await waitForObservation { runner.pairingWindow == nil }
        #expect(cancelled && coordinator.macs.isEmpty && runner.coordinator == nil)
        await runner.shutDown()
        await coordinator.shutDown()
    }

    @Test func commandsPairACoordinatorWithAClientGivenItsCode() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)

        // A command confirms nothing before a Mac asks, and takes one wait at a time.
        await #expect(throws: HostSettingsError.self) { try await host.answer(pairing: .confirm(code: "000000")) }
        #expect(try await host.answer(pairing: .allow(.client)).window?.role == .client)
        await #expect(throws: HostSettingsError.self) { try await host.answer(pairing: .allow(.client)) }
        try await waitForObservation { host.management.pairingWindow?.port != nil }
        let endpoint = try local(host.management.pairingWindow?.port)

        // Another code than the one that this Mac shows for the request refuses it and ends the wait.
        let refused = Task { try await client.pair(at: endpoint) }
        try await waitForObservation { client.codeConfirmation != nil && host.management.pairingWindow?.request?.code != nil }
        let shown = try #require(try await host.answer(pairing: .read).window?.code)
        await #expect(throws: HostSettingsError.self) { try await host.answer(pairing: .confirm(code: shown == "000000" ? "111111" : "000000")) }
        #expect(host.management.pairingWindow == nil)
        await #expect(throws: (any Error).self) { try await refused.value }
        let afterRefusal: HostPairingReport = try await host.answer(pairing: .read)
        #expect(afterRefusal.clients.isEmpty && afterRefusal.ended?.paired == nil)
        #expect(host.management.pairingMessage(for: .client) != nil)
        #expect(host.management.pairingMessage(for: .coordinator) == nil)

        // The code that the paired Mac shows pairs the Macs once the paired Mac confirmed too.
        _ = try await host.answer(pairing: .allow(.client))
        try await waitForObservation { host.management.pairingWindow?.port != nil }
        let pairing = Task { try await client.pair(at: try local(host.management.pairingWindow?.port)) }
        try await waitForObservation { client.codeConfirmation != nil && host.management.pairingWindow?.request?.code != nil }
        let code = try #require(client.codeConfirmation?.code)
        let confirmed = try await host.answer(pairing: .confirm(code: code)).window
        #expect(confirmed?.isAllowed == true)
        client.confirmCode()
        let paired = try await pairing.value
        try await waitForObservation { host.management.pairingWindow == nil }
        let report: HostPairingReport = try await host.answer(pairing: .read)
        #expect(report.clients.map(\.name) == ["Client"] && report.clients.map(\.id) == [paired.id])
        // A command that confirmed the wait learns from its end that this Mac paired.
        #expect(report.ended == .init(id: try #require(confirmed?.id), paired: paired.id))
        // The report is what a command prints, and it has no key.
        #expect(try !String(decoding: JSONEncoder().encode(report), as: UTF8.self).contains("key"))

        #expect(try await host.answer(pairing: .removeClient(paired.id)).clients.isEmpty)
        await #expect(throws: HostSettingsError.self) { try await host.answer(pairing: .removeClient(paired.id)) }
        await host.management.shutDown()
        await client.shutDown()
    }

    @Test func aClientsCommandPairsWithACoordinatorGivenItsCode() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let store = MemorySecretStore()
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        // The paired Mac that is open while the command runs, with the pairings that it read when it started.
        let open = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        client.discoverPairableMacs()
        /// Lists the coordinator as found on the network while it waits for a paired Mac.
        func find() async throws -> PairedMacs.PairableMac {
            _ = try await host.answer(pairing: .allow(.client))
            try await waitForObservation { host.management.pairingWindow?.port != nil }
            let found = PairedMacs.PairableMac(id: UUID().uuidString, name: "Managed", endpoint: try local(host.management.pairingWindow?.port))
            client.pairableMacsChanged([found])
            return found
        }

        // Another code than this Mac's ends the pairing here, and the coordinator stops waiting for its confirmation.
        var shown: [String] = []
        await #expect(throws: HostLinkError.self) {
            _ = try await client.pair(with: try await find().id) { shown.append($0.code) } otherCode: {
                shown.last == "000000" ? "111111" : "000000"
            }
        }
        #expect(shown.count == 1 && client.macs.isEmpty)
        try await waitForObservation { host.management.pairingWindow?.request == nil }
        _ = try await host.answer(pairing: .cancel)

        // Each Mac's command gets the other's code, as an agent that runs both passes them on.
        let paired = try await client.pair(with: try await find().id) { shown.append($0.code) } otherCode: {
            try await waitForObservation { host.management.pairingWindow?.request?.code != nil }
            let hostCode = try #require(host.management.pairingWindow?.request?.code)
            _ = try await host.answer(pairing: .confirm(code: try #require(shown.last)))
            return hostCode
        }
        #expect(client.macs.map(\.listed) == [paired])
        #expect(ClientPairingReport(client).hosts.map(\.name) == ["Managed"])
        // The open client reads the coordinator that the command saved, so it does not save its earlier list over it.
        #expect(open.macs.isEmpty)
        open.reload()
        #expect(open.macs.map(\.listed) == [paired])
        try await waitUntil { host.management.clients.map(\.id) == [paired.id] }

        client.stopDiscoveringPairableMacs()
        await host.management.shutDown()
        await client.shutDown()
        await open.shutDown()
    }

    @Test func savedRunHistoryKeepsEarlierSubmissions() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), submission = UUID()
        let bytes = """
        [{"id":{"dashboard":"\(id)","submission":"\(submission)"},"dashboard":"Laptop","project":"App",
          "action":"build","requestedAt":123,"state":"succeeded","finishedAt":125}]
        """
        try Data(bytes.utf8).write(to: root.appending(path: "RunHistory.json"))
        let report = await RunHistory(root: root).report()
        #expect(report.runs.first?.id == HostRun.ID(client: id, submission: submission))
        #expect(report.runs.first?.client == "Laptop")
    }

    @Test func runHistoryFollowsThePairedCoordinatorAndKeepsTheListSearch() async throws {
        _ = NSApplication.shared
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([PairedMac(pairing: pairing, hostID: UUID())]))
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        let model = ClientWindowModel(pairing: client)
        let content = ClientSplitViewController(model: model)
        let window = NSWindow(contentViewController: content)
        defer { window.contentViewController = nil }
        let search = try #require(content.listItems.compactMap { $0 as? NSSearchToolbarItem }.first)
        let addRunner = try #require(content.actionItems.first { $0.itemIdentifier == .init("add-mac") })
        #expect(addRunner.isHidden)
        #expect(content.splitViewItems.map(\.behavior) == [.sidebar, .contentList, .default])
        let toolbar = NSToolbar(identifier: "Test")
        let items = content.toolbarDefaultItemIdentifiers(toolbar)
        #expect(!items.contains(.init("refresh")))
        let separator = try #require(items.firstIndex(of: .init("list-tracking-separator")))
        #expect(items.prefix(separator).suffix(3) == [.init("newRun"), .init("filter"), .init("search")])
        #expect(items.suffix(from: separator).contains([.init("openRunOnGitHub"), .init("stopRun"), .init("runAgain")]))
        #expect(items.last == .init("save-pane"))
        #expect(content.validateMenuItem(ClientSplitViewController.refreshCommand()))
        search.searchField.stringValue = "Reader"
        content.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search.searchField))
        model.pane = .settings(.runners)
        try await waitUntil { content.title == "All Runners" }
        #expect(search.isHidden)
        #expect(!addRunner.isHidden && !addRunner.isEnabled)
        #expect(content.splitViewItems.count == 2)
        #expect(!content.validateMenuItem(ClientSplitViewController.newRunCommand()))
        content.showRuns()
        try await waitUntil { content.title == "Runs" }
        #expect(addRunner.isHidden)
        #expect(!search.isHidden && search.searchField.stringValue == "Reader")
        #expect(content.splitViewItems.count == 3)
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.build)))
        let run = HostRun(operation: operation, client: pairing)
        content.showRun(run.id)
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == run.id }
        #expect(search.isHidden)
        #expect(content.splitViewItems.count == 2)
        content.goBack(nil)
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == nil }
        #expect(!search.isHidden && search.searchField.stringValue == "Reader")
        #expect(content.splitViewItems.count == 3)
        content.goForward(nil)
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == run.id }

        model.pane = .settings(.environments)
        try await waitUntil { content.title == "Build Settings" }
        let detail = try #require(content.splitViewItems.last?.viewController)
        #expect(content.splitViewItems.map(\.behavior) == [.sidebar, .contentList, .default])
        let environments = try #require(detail.children.first as? EnvironmentsController)
        model.panes?.environments.selectedEnvironment = .shared(.environment)
        model.pane = .runs
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == run.id }
        model.pane = .settings(.environments)
        try await waitUntil { detail.children.first === environments }
        #expect(environments.rootView.model.selectedEnvironment == .shared(.environment))
        #expect(content.title == "Environment Variables")
        #expect(content.splitViewItems.first?.bottomAlignedAccessoryViewControllers.count == 1)
        content.openRun(run.id)
        try await waitUntil { content.title == "Runs" && model.browser.openedRun == nil }
        #expect(!content.validateMenuItem(ClientSplitViewController.backCommand()))

        let other = HostPairing(id: UUID(), name: "Other", key: Data(repeating: 2, count: 32))
        try store.write(JSONEncoder().encode([PairedMac(pairing: other, hostID: UUID())]))
        client.reload()
        try await waitUntil { model.coordinator?.pairingID == other.id && model.browser.selection == .initial && content.title == "Runs" }
        #expect(model.panes?.environments !== environments.rootView.model)
        #expect(search.searchField.stringValue.isEmpty)
        #expect(!content.validateMenuItem(ClientSplitViewController.backCommand()))
        #expect(!content.validateMenuItem(ClientSplitViewController.forwardCommand()))
    }

    @Test func submittedRunStaysSelectedWhenItFinishesOutsideTheFilter() throws {
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.test)))
        var submitted = HostRun(operation: operation, client: client)
        let other = HostRun(operation: operation, client: client, requestedAt: submitted.requestedAt.addingTimeInterval(1))
        let browser = RunBrowser()
        let beforeSubmission = browser.selection
        browser.selection = .submitted(.mac(submitted.id))
        browser.show(RunReport(runs: [other]), selectionAtRequest: beforeSubmission)
        let pending = browser.history(in: [])
        #expect(pending.current == nil && pending.selection == .submitted(.mac(submitted.id)))
        browser.show(RunReport(runs: [other, submitted]), selectionAtRequest: browser.selection)
        let arrived = browser.history(in: [])
        #expect(arrived.visibleID == .mac(submitted.id))
        #expect(arrived.current?.row.context == "Laptop")
        browser.selection = arrived.selection
        browser.filter = .active
        submitted.runner = "Mini"
        submitted.state = .interrupted
        submitted.finishedAt = submitted.requestedAt.addingTimeInterval(125)
        let cache = try #require(CompilationCacheUsage(hits: 3, cacheableTasks: 4))
        submitted.compilationCache = cache
        browser.show(RunReport(runs: [other, submitted]), selectionAtRequest: browser.selection)
        let hidden = browser.history(in: [])
        #expect(hidden.rows.map(\.id) == [.mac(other.id)])
        #expect(hidden.visibleID == nil && hidden.current?.id == .mac(submitted.id))
        #expect(hidden.current?.row.context == "Laptop → Mini")
        #expect(hidden.current?.row.duration == "2m 5s")
        #expect(hidden.current?.matches("Cache hits \(cache.percent)") == true)
        browser.filter = .failed
        browser.search = "Mini"
        #expect(browser.history(in: []).visibleID == .mac(submitted.id))
        browser.search = "missing"
        #expect(browser.history(in: []).current?.id == .mac(submitted.id))
        browser.source = .github
        browser.search = ""
        #expect(browser.history(in: []).current?.id == .mac(submitted.id))
        browser.show(RunReport(runs: [other]), selectionAtRequest: browser.selection)
        #expect(browser.history(in: []).selection == .none)
    }

    @Test func macRunFiltersKeepCleanupWarningsSeparateFromTheOutcome() {
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let workflow = WorkflowInvocation(file: "ci.yml", event: "push", repository: "owner/App", sha: "abc123",
                                          ref: "refs/heads/main", base: "", definition: "", localWorkflows: [:], routingLabels: [])
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .workflow(workflow))
        var run = HostRun(operation: operation, client: client)
        run.state = .failed
        run.finishedAt = .now
        #expect(!RunBrowser.Filter.attention.includes(.mac(run, job: nil)))
        run.cleanupWarning = true
        let failed = RunBrowser.Item.mac(run, job: nil)
        #expect(RunBrowser.Filter.failed.includes(failed))
        #expect(RunBrowser.Filter.attention.includes(failed))
        run.state = .succeeded
        run.workflowSkipped = true
        #expect(!RunBrowser.Filter.succeeded.includes(.mac(run, job: nil)))
    }

    enum MacRunCase: CaseIterable {
        case succeeded, failed, interruptedAfterExit, interruptedBeforeExit
        case active, finishedLocally, localError, stoppedAfterExit, stoppedBeforeExit
    }

    @Test(arguments: MacRunCase.allCases)
    func macRunStatus(_ row: MacRunCase) {
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        var run = HostRun(operation: operation, client: client)
        run.state = .running
        let running = run
        let error = ClientJob.Phase.failed("Invalid result bundle.", exitCode: 0)

        func check(_ local: ClientJob.Phase?, _ title: String, _ state: HostRun.State,
                   code: Int32? = nil, transferStopped: Bool = false) {
            let status = MacRunStatus(run, local: local)
            #expect(status.title == title)
            #expect(status.state == state)
            #expect(status.visibleExitCode == code)
            #expect(status.transferStopped == transferStopped)
            #expect(status.active == (state == .running || state == .collecting))
            #expect(status.succeeded == (title == "Success"))
            #expect(status.failed == (state == .failed || state == .interrupted))
        }

        switch row {
        case .succeeded:
            run.record(.operation(.exited(0)))
            run.record(.operation(.finished()))
            check(error, "Success", .succeeded)
            run.workflowSkipped = true
            check(nil, "Skipped", .succeeded)
        case .failed:
            run.record(.refused("No runner available."))
            check(nil, "Failure", .failed)
            run = running
            run.record(.operation(.exited(0)))
            run.record(.refused("Invalid result bundle."))
            check(error, "Failure", .failed, code: 0)
            run = running
            run.record(.operation(.exited(65)))
            run.record(.operation(.finished()))
            check(.finished(0, skipped: false), "Failure", .failed, code: 65)
        case .interruptedAfterExit:
            run.state = .interrupted
            run.finishedAt = .now
            run.exitCode = 0
            check(error, "Success", .succeeded, transferStopped: true)
            run.workflowSkipped = true
            check(nil, "Skipped", .succeeded, transferStopped: true)
            run.workflowSkipped = false
            run.exitCode = 65
            check(nil, "Failure", .failed, code: 65, transferStopped: true)
        case .interruptedBeforeExit:
            run.state = .interrupted
            run.finishedAt = .now
            check(error, "Interrupted", .interrupted)
        case .active:
            check(nil, "In progress", .running)
            run.record(.operation(.exited(0)))
            check(.running("Receiving results…"), "Collecting", .collecting)
        case .finishedLocally:
            check(.finished(0, skipped: false), "Success", .succeeded)
            check(.finished(0, skipped: true), "Skipped", .succeeded)
            check(.finished(65, skipped: false), "Failure", .failed, code: 65)
        case .localError:
            check(error, "Could not complete run", .failed, code: 0)
            check(.failed("Disconnected.", exitCode: nil), "Could not complete run", .failed)
            check(.failed("Disconnected.", exitCode: 65), "Could not complete run", .failed, code: 65)
        case .stoppedAfterExit:
            check(.stopped(exitCode: 0, skipped: false), "Success", .succeeded, transferStopped: true)
            check(.stopped(exitCode: 0, skipped: true), "Skipped", .succeeded, transferStopped: true)
            check(.stopped(exitCode: 65, skipped: false), "Failure", .failed, code: 65, transferStopped: true)
        case .stoppedBeforeExit:
            check(.stopped(exitCode: nil, skipped: false), "Stopped", .interrupted)
        }
    }

    private func pairedClient(host: PairedMac, store: MemorySecretStore = .init()) throws -> PairedMacs {
        try store.write(JSONEncoder().encode([host]))
        return PairedMacs(store: store, name: "Client", role: .client, browses: false)
    }

    @MainActor private final class NotificationRecorder: RunNotificationCenter {
        let suite = UUID().uuidString
        var status = UNAuthorizationStatus.authorized
        var checks = 0
        var requests = 0
        var posted: [RunNotification] = []
        var delivered: [String] = []
        var removed: [String] = []

        deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

        func install(on pairing: PairedMacs) throws -> RunNotifications {
            let notifications = RunNotifications(center: self, defaults: try #require(UserDefaults(suiteName: suite)), pairing: pairing)
            pairing.clientJobs.notifications = notifications
            return notifications
        }

        func authorizationStatus() async -> UNAuthorizationStatus {
            checks += 1
            return status
        }

        func requestPermission() async throws -> Bool {
            requests += 1
            status = .denied
            return false
        }

        func post(_ notification: RunNotification) { posted.append(notification) }
        func deliveredIdentifiers() async -> [String] { delivered }
        func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
            removed.append(contentsOf: identifiers)
        }
    }

    // Exercise detail visibility and sheet transitions without ordering a window on screen.
    private final class ClientWindow: NSWindow {
        override var isVisible: Bool { true }
        override var occlusionState: NSWindow.OcclusionState { .visible }
    }

    @Test(arguments: RunNotification.Preference.allCases)
    func runNotificationContentAndExclusions(preference: RunNotification.Preference) throws {
        let id = HostRun.ID(client: UUID(), submission: UUID())
        let title = "Test · Reader"
        let outcomes: [(Int32?, Bool, String)] = [
            (0, false, "Succeeded."),
            (65, false, "Failed (exit 65)."),
            (nil, true, "Could not complete run."),
            (0, true, "Succeeded, but there was a problem with its results."),
            (65, true, "Failed (exit 65)."),
        ]
        for (code, issue, body) in outcomes {
            func notification(_ action: RunPlan.Action = .test, cancelled: Bool = false, visible: Bool = false) -> RunNotification? {
                RunNotification(preference: preference, id: id, title: title, action: action,
                                exitCode: code, workflowSkipped: false, hasIssue: issue, isCancelled: cancelled, isDetailVisible: visible)
            }
            #expect(notification(.archive) == nil)
            #expect(notification(cancelled: true) == nil)
            #expect(notification(visible: true) == nil)
            if preference == .off || (preference == .failures && code == 0 && !issue) {
                #expect(notification() == nil)
            } else {
                let notice = try #require(notification())
                #expect(notice.title == title && notice.body == body)
                #expect(notice.id == id)
                #expect(Set(notice.id.notificationInfo.keys) == ["dashboard", "submission"])
                #expect(HostRun.ID(notificationInfo: notice.id.notificationInfo) == id)
                #expect(notice.id.notificationIdentifier == "\(id.client.uuidString).\(id.submission.uuidString)")
            }
        }
    }

    @Test(arguments: RunNotification.Preference.allCases, [false, true])
    func skippedWorkflowNotifications(preference: RunNotification.Preference, hasIssue: Bool) {
        let id = HostRun.ID(client: UUID(), submission: UUID())
        let notice = RunNotification(preference: preference, id: id, title: "Workflow · ci.yml",
                                     action: .workflow, exitCode: 0, workflowSkipped: true, hasIssue: hasIssue,
                                     isCancelled: false, isDetailVisible: false)
        if preference == .off || (preference == .failures && !hasIssue) {
            #expect(notice == nil)
        } else {
            #expect(notice?.body == (hasIssue ? "Skipped, but there was a problem with its results." : "Skipped."))
        }
    }

    @Test func runNotificationPermissionIsRequestedOnlyWhenEnablingNotifications() async throws {
        let center = NotificationRecorder()
        center.status = .notDetermined
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let notifications = try center.install(on: client)
        #expect(notifications.preference == .off)
        await notifications.select(.off)
        #expect(center.checks == 0 && center.requests == 0)
        await notifications.select(.failures)
        #expect(center.requests == 1)
        await notifications.select(.all)
        #expect(center.requests == 1)
        let restored = try center.install(on: client)
        #expect(restored.preference == .all)
        let app = Client(pairing: client)
        app.menuNeedsUpdate(app.statusMenu)
        let submenu = try #require(app.statusMenu.item(withTitle: "Run Notifications")?.submenu)
        #expect(submenu.items.filter { $0.state == .on }.map(\.title) == ["All Finished Runs"])
        try await waitUntil { submenu.item(withTitle: "Open Notification Settings…")?.isHidden == false }
        #expect(submenu.item(withTitle: "Notifications are off in System Settings.")?.isHidden == false)
        #expect(center.requests == 1)
    }

    @Test func onlyUnseenClientCompletionsPostAndOpeningTheRunRemovesItsNotification() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let client = try pairedClient(host: host)
        let jobs = client.clientJobs
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        let plan = RunPlan(scheme: "Reader")
        let off = jobs.submit(plan, to: host)
        await off.task?.value
        #expect(off.isUnopenedFailure && center.posted.isEmpty && center.checks == 0)
        await notifications.select(.failures)
        let visible = jobs.submit(plan, to: host)
        visible.isDetailVisible = true
        let stopped = jobs.submit(plan, to: host)
        stopped.stop()
        await visible.task?.value
        await stopped.task?.value
        #expect(center.posted.isEmpty)
        let job = jobs.submit(plan, to: host)
        await job.task?.value
        #expect(center.posted.map(\.id) == [job.id])
        let notice = try #require(center.posted.first)
        #expect(notice.title == "Build · Reader")
        #expect(notice.body == "Could not complete run.")
        #expect(notifications.presentationOptions(for: job.id) == [.banner, .list])
        _ = NSApplication.shared
        let content = ClientSplitViewController(model: ClientWindowModel(pairing: client))
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
        }
        notifications.didFinishLaunching { [weak content] in content?.openRun($0) }
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: notice.id.notificationInfo)
        content.viewDidAppear()
        #expect(job.isDetailVisible)
        #expect(notifications.presentationOptions(for: job.id).isEmpty)
        #expect(!job.isUnopenedFailure && center.removed == [job.id.notificationIdentifier])
        center.status = .denied
        let denied = jobs.submit(plan, to: host)
        await denied.task?.value
        #expect(denied.isUnopenedFailure && client.runMenu.failures.first?.id == denied.id)
        #expect(center.posted.map(\.id) == [job.id])
        await notifications.select(.off)
        center.status = .authorized
        await jobs.submit(plan, to: host).task?.value
        #expect(center.posted.map(\.id) == [job.id])
    }

    @Test func runToolbarFollowsTheDisplayedJob() async throws {
        _ = NSApplication.shared
        let coordinator = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let pairing = try pairedClient(host: coordinator)
        let model = ClientWindowModel(pairing: pairing)
        let content = ClientSplitViewController(model: model)
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
            await pairing.shutDown()
        }
        let stop = try #require(content.actionItems.first { $0.itemIdentifier == .init("stopRun") })
        let again = try #require(content.actionItems.first { $0.itemIdentifier == .init("runAgain") })
        let job = pairing.clientJobs.submit(RunPlan(scheme: "Reader"), to: coordinator)
        content.openRun(job.id)
        content.viewDidAppear()
        #expect(!stop.isHidden && again.isHidden)
        let task = try #require(job.task)
        let stopAction = try #require(stop.action)
        try #require(content.tryToPerform(stopAction, with: stop))
        #expect(task.isCancelled)
        await task.value
        try await waitUntil { stop.isHidden && !again.isHidden }

        content.showRun(job.id)
        try await waitUntil { model.browser.openedRun == job.id }
        model.browser.selection = .none
        let repeatAction = try #require(again.action)
        try #require(content.tryToPerform(repeatAction, with: again))
        let sheet = try #require(content.presentedViewControllers?.first as? NSHostingController<NewRunView>)
        #expect(sheet.rootView.plan.scheme == "Reader")
        try sheet.rootView.finish(nil)
        try await waitUntil { window.attachedSheet == nil }
        content.goBack(nil)
        try await waitUntil { model.browser.openedRun == nil && stop.isHidden && again.isHidden }
    }

    @Test func aPendingSelectionCannotAcknowledgeAJobAfterTheClientCloses() async throws {
        _ = NSApplication.shared
        let coordinator = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let pairing = try pairedClient(host: coordinator)
        let model = ClientWindowModel(pairing: pairing)
        let content = ClientSplitViewController(model: model)
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
            await pairing.shutDown()
        }
        let first = pairing.clientJobs.submit(RunPlan(scheme: "First"), to: coordinator)
        content.openRun(first.id)
        try await waitUntil { first.isDetailVisible }

        let job = pairing.clientJobs.submit(RunPlan(scheme: "Reader"), to: coordinator)
        model.browser.showSubmission(.mac(job.id))
        content.viewDidDisappear()
        await job.task?.value
        #expect(job.isUnopenedFailure)
        content.viewWillAppear()
        content.viewDidAppear()
        #expect(job.isDetailVisible && !job.isUnopenedFailure)
    }

    @Test func dismissingALocalFailureRemovesItsNotification() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let client = try pairedClient(host: host)
        let jobs = client.clientJobs
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        await notifications.select(.failures)
        let job = jobs.submit(RunPlan(scheme: "Reader"), to: host)
        await job.task?.value
        #expect(center.posted.map(\.id) == [job.id])

        jobs.dismiss(job)
        #expect(jobs.jobs.isEmpty)
        #expect(center.removed == [job.id.notificationIdentifier])
    }

    @Test func aNotificationReturnsToTheSubmittingMacAfterSwitchingGroups() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let service = managedMac(named: host.management.name, at: root.appending(path: "Local"))
        defer { await closeAuditLogs(service) }
        let pairing = try pairedClient(host: shown)
        defer {
            await pairing.shutDown()
            await host.management.shutDown()
        }
        await pairing.checkStatus(of: shown.id, at: endpoint)
        let model = ClientWindowModel(pairing: pairing, service: service)
        _ = NSApplication.shared
        let content = ClientSplitViewController(model: model)
        let center = NotificationRecorder()
        let notifications = try center.install(on: pairing)
        await notifications.select(.failures)
        notifications.didFinishLaunching { [weak content] in content?.openRun($0) }
        #expect(model.coordinator?.localSettings === service)
        model.showPairedHost()
        let source = directory.appending(path: "Package.swift")
        try Data().write(to: source)
        let jobs = pairing.clientJobs
        let remote = jobs.submit(RunPlan(source: source, scheme: "App"), to: shown,
                                 installation: service.installation, endpoint: { _ in endpoint })
        model.showThisMac()
        #expect(model.coordinator?.localSettings === service)
        await remote.task?.value
        #expect(remote.exitCode == 3)
        let remoteNotice = try #require(center.posted.first)
        let local = try jobs.submit(RunPlan(scheme: "Missing checkout"), on: service)
        model.showPairedHost()
        await local.task?.value
        let localNotice = try #require(center.posted.first { $0.id == local.id })
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: localNotice.id.notificationInfo)
        #expect(model.coordinator?.localSettings === service)
        #expect(model.shownPane == .runs && model.browser.selection == .submitted(.mac(local.id)))
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: remoteNotice.id.notificationInfo)
        #expect(model.coordinator?.remoteHost == shown)
        #expect(model.shownPane == .runs && model.browser.selection == .submitted(.mac(remote.id)))
        await pairing.remove(shown.id)
        try await waitUntil { model.coordinator?.localSettings === service }
        #expect(jobs.jobs.map(\.id) == [local.id])
    }

    @Test func anUnavailableRunStillOpensFromItsNotificationAfterQuit() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        let source = directory.appending(path: "Package.swift")
        try Data().write(to: source)
        let client = try pairedClient(host: shown)
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        await notifications.select(.failures)
        let job = client.clientJobs.submit(RunPlan(source: source, scheme: "App"), to: shown,
                                                 installation: .init(homeDirectory: root), endpoint: { _ in endpoint })
        await job.task?.value
        let report = await host.operations.history.report()
        await host.management.shutDown()
        #expect(report.runs.first { $0.id == job.id }?.state == .failed)
        let notice = try #require(center.posted.first)
        #expect(notice.body == "Could not complete run.")
        await client.shutDown()
        #expect(center.removed.isEmpty)

        let relaunched = try pairedClient(host: shown)
        let restored = try center.install(on: relaunched)
        let browser = RunBrowser()
        await restored.respond(to: UNNotificationDefaultActionIdentifier, userInfo: notice.id.notificationInfo)
        restored.didFinishLaunching { browser.showSubmission(.mac($0)) }
        #expect(browser.selection == .submitted(.mac(job.id)))
        browser.show(report, selectionAtRequest: browser.selection)
        #expect(browser.history(in: []).visibleID == .mac(job.id))
    }

    @Test func removingACoordinatorClearsOnlyItsDeliveredNotificationsFromPreviousLaunches() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let store = MemorySecretStore()
        let client = try pairedClient(host: host, store: store)
        let center = NotificationRecorder()
        let first = HostRun.ID(client: host.id, submission: UUID())
        let second = HostRun.ID(client: host.id, submission: UUID())
        let other = HostRun.ID(client: UUID(), submission: first.submission)
        center.delivered = [first, other, second].map(\.notificationIdentifier)
        _ = try center.install(on: client)

        store.remove()
        client.reload()
        try await waitUntil { !center.removed.isEmpty }
        #expect(center.removed == [first.notificationIdentifier, second.notificationIdentifier])
    }

    @Test func notificationClickSelectsTheRunWhenItsHistoryArrivesAfterLaunch() async throws {
        let pairing = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.test)))
        let run = HostRun(operation: operation, client: pairing)
        let another = HostRun(operation: operation, client: pairing)
        let client = try pairedClient(host: PairedMac(pairing: pairing, hostID: UUID()))
        let notifications = try NotificationRecorder().install(on: client)
        let browser = RunBrowser()
        var opened: [HostRun.ID] = []
        let beforeClick = browser.selection
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: run.id.notificationInfo)
        notifications.didFinishLaunching { id in
            opened.append(id)
            browser.showSubmission(.mac(id))
        }
        #expect(opened == [run.id])
        browser.show(RunReport(runs: [another]), selectionAtRequest: beforeClick)
        #expect(browser.history(in: []).selection == .submitted(.mac(run.id)))
        browser.show(RunReport(runs: [another, run]), selectionAtRequest: browser.selection)
        #expect(browser.history(in: []).visibleID == .mac(run.id))
        await notifications.respond(to: UNNotificationDismissActionIdentifier, userInfo: run.id.notificationInfo)
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: ["submission": "invalid"])
        await notifications.respond(to: UNNotificationDefaultActionIdentifier, userInfo: another.id.notificationInfo)
        #expect(opened == [run.id, another.id])
        #expect(browser.selection == .run(.mac(another.id)))
    }

    @Test func historyRequestedAfterSelectionClearsAMissingMacRunWithoutALocalJob() {
        let browser = RunBrowser()
        browser.showSubmission(.mac(HostRun.ID(client: UUID(), submission: UUID())))
        browser.show(RunReport(runs: []), selectionAtRequest: browser.selection)
        let history = browser.history(in: [])
        #expect(history.selection == .none)
        #expect(history.submissionMessage == nil)
    }

    @Test func runMenuFollowsOnlyJobsSubmittedInThisApp() async throws {
        let pairing = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let host = PairedMac(pairing: pairing, hostID: UUID())
        let client = try pairedClient(host: host)
        let jobs = client.clientJobs
        let browser = RunBrowser()
        var operation = RemoteOperation(repository: "App", name: "Reader", directory: "",
                                        command: .xcode(.init(.build, arguments: ["--scheme=Reader"])))
        let cli = HostRun(operation: operation, client: pairing)
        var other = HostRun(operation: operation, client: HostPairing(id: UUID(), name: "Other", key: Data()))
        other.state = .failed
        other.finishedAt = .now
        let external = RunReport(runs: [cli, other])
        browser.show(external, selectionAtRequest: .initial)
        jobs.trimCompleted(for: host.id, report: external)
        #expect(client.runMenu.icon == .idle)
        for item in browser.history(in: [], jobs: jobs.jobs).rows { #expect(!item.row.isUnopenedFailure) }

        // A missing checkout fails locally without connecting to a coordinator.
        let job = jobs.submit(RunPlan(scheme: "Reader"), to: host)
        job.isDetailVisible = true
        job.isDetailVisible = false
        #expect(client.runMenu.icon == .active)
        #expect(client.runMenu.inProgress.map(\.id) == [job.id])
        operation.submission = .init(id: job.id.submission, requestedAt: .now)
        var run = HostRun(operation: operation, client: pairing)
        run.state = .interrupted
        run.finishedAt = .now
        let report = RunReport(runs: [cli, other, run])
        await job.task?.value
        jobs.trimCompleted(for: host.id, report: report)
        browser.show(report, selectionAtRequest: .initial)
        #expect(client.runMenu.inProgress.isEmpty)
        #expect(client.runMenu.icon == .failure)
        let failure = try #require(client.runMenu.failures.first)
        #expect(failure.id == run.id && failure.title == run.title)
        #expect(failure.status == "Could not complete run")
        browser.filter = .succeeded
        browser.source = .github
        browser.search = "missing"
        browser.showSubmission(.mac(failure.id))
        let history = browser.history(in: [], jobs: jobs.jobs)
        #expect(history.visibleID == .mac(job.id))
        #expect(history.current?.row.isUnopenedFailure == true)
        #expect(history.current?.matches("Unopened") == false)
        job.isDetailVisible = true
        job.isDetailVisible = false
        #expect(history.current?.row.isUnopenedFailure == false)
        #expect(client.runMenu.icon == .idle && client.runMenu.failures.isEmpty)
        #expect(browser.history(in: [], jobs: jobs.jobs).current?.row.status == "Interrupted")
        jobs.trimCompleted(for: host.id, report: external)
        #expect(jobs.jobs.isEmpty)
    }

    @Test func runMenuExcludesJobsStillStoppingOnAPreviousCoordinator() async throws {
        let previous = PairedMac(pairing: HostPairing(id: UUID(), name: "Previous", key: Data()), hostID: UUID())
        let current = PairedMac(pairing: HostPairing(id: UUID(), name: "Current", key: Data()), hostID: UUID())
        let store = MemorySecretStore()
        let client = try pairedClient(host: previous, store: store)
        let jobs = client.clientJobs
        let old = jobs.submit(RunPlan(scheme: "Old"), to: previous)
        #expect(client.runMenu.icon == .active)

        // Take both snapshots before yielding to the task that removes the old job.
        store.remove()
        client.reload()
        try #require(jobs.jobs.first === old && old.task != nil)
        #expect(client.runMenu.inProgress.isEmpty)
        #expect(client.runMenu.icon == .idle)

        try store.write(JSONEncoder().encode([current]))
        client.reload()
        let job = jobs.submit(RunPlan(scheme: "New"), to: current)
        #expect(client.runMenu.inProgress.map(\.id) == [job.id])
        #expect(client.runMenu.icon == .active)
        await client.shutDown()
    }

    @Test(arguments: [nil, RunPlan.Action.build, .archive])
    func failureBehindNewRunSheetStaysUnopenedUntilItsDetailReturns(submission: RunPlan.Action?) async throws {
        _ = NSApplication.shared
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32)), hostID: UUID())
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([host]))
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        let content = ClientSplitViewController(model: ClientWindowModel(pairing: client))
        let window = ClientWindow(contentViewController: content)
        defer {
            content.viewDidDisappear()
            window.contentViewController = nil
        }
        let jobs = client.clientJobs
        let job = jobs.submit(RunPlan(scheme: "First"), to: host)
        content.openRun(job.id)
        content.viewDidAppear()
        try #require(job.isDetailVisible)

        let command = ClientSplitViewController.newRunCommand()
        let action = try #require(command.action)
        try #require(content.tryToPerform(action, with: command))
        let sheet = try #require(content.presentedViewControllers?.first as? NSHostingController<NewRunView>)
        try #require(window.attachedSheet != nil)
        await job.task?.value
        #expect(job.isUnopenedFailure)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        #expect(job.isUnopenedFailure)

        if submission == .archive {
            sheet.rootView.archived(UUID())
        } else {
            try sheet.rootView.finish(submission.map { RunPlan(action: $0, scheme: "Next") })
        }
        try await waitUntil { window.attachedSheet == nil }
        if submission == .build {
            let next = try #require(jobs.jobs.first { $0 !== job })
            await next.task?.value
            #expect(next.isDetailVisible)
        }
        #expect(job.isUnopenedFailure == (submission != nil))
    }

    @Test func runMenuKeepsAFailureInReachWhenManyRunsAreActive() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data()), hostID: UUID())
        let client = try pairedClient(host: host)
        let jobs = client.clientJobs
        let failed = jobs.submit(RunPlan(scheme: "First"), to: host)
        await failed.task?.value
        let active = (1...RunMenu.limit).map { jobs.submit(RunPlan(scheme: "Build \($0)"), to: host) }
        let menu = client.runMenu
        #expect(menu.icon == .failure)
        #expect(menu.inProgress.map(\.id) == active.reversed().dropLast().map(\.id))
        #expect(menu.failures.map(\.id) == [failed.id])
        #expect(menu.remaining == 1)
        failed.isDetailVisible = true
        #expect(client.runMenu.icon == .active && client.runMenu.remaining == 0)
        for job in active { job.stop() }
        for job in active { await job.task?.value }
        #expect(client.runMenu.icon == .idle)
        for job in active { #expect(!job.isUnopenedFailure) }
    }

    @Test func staleRunHistoryUsesTheLastSuccessfulReadUntilItRecovers() {
        let browser = RunBrowser()
        browser.failure = "Offline"
        #expect(browser.staleSince == nil)
        let checked = Date.now
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "Reader", directory: "", command: .xcode(.init(.test)))
        let waiting = HostRun(operation: operation, client: client, requestedAt: checked.addingTimeInterval(-60))
        var finished = HostRun(operation: operation, client: client, requestedAt: checked.addingTimeInterval(-30))
        finished.state = .succeeded
        finished.finishedAt = checked
        let report = RunReport(runs: [finished, waiting])
        browser.show(report, selectionAtRequest: browser.selection, at: checked)
        browser.selection = browser.history(in: []).selection
        browser.failure = "Offline"
        #expect(browser.staleSince == checked)
        let stale = browser.history(in: [])
        #expect(stale.inProgress.map(\.id) == [.mac(waiting.id)])
        #expect(stale.rows.map(\.id) == [.mac(waiting.id), .mac(finished.id)])
        #expect(stale.visibleID == .mac(waiting.id))
        browser.filter = .active
        #expect(browser.history(in: []).rows.map(\.id) == [.mac(waiting.id)])

        browser.filter = .all
        browser.show(report, selectionAtRequest: browser.selection, at: checked.addingTimeInterval(30))
        #expect(browser.staleSince == nil && browser.failure == nil)
        let recovered = browser.history(in: [])
        #expect(recovered.inProgress.map(\.id) == [.mac(waiting.id)])
        #expect(recovered.remaining.map(\.id) == [.mac(finished.id)])
    }

    @Test(arguments: [true, false])
    func pairingWithACoordinatorAgainClearsOnlyItsRemovalNotice(sameHost: Bool) async throws {
        let store = MemorySecretStore()
        let host = HostManagement(store: store, name: "Studio", advertises: false)
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let original = try await pair(client, with: host)
        await host.shutDown()
        await client.remove(original.id)
        let notice = try #require(client.removalNotice)
        #expect(notice == "Couldn’t confirm disconnection from Studio. In General on Studio, remove Laptop under Paired Macs.")

        let next = HostManagement(store: sameHost ? store : MemorySecretStore(), name: "Studio", advertises: false)
        let replacement = try await pair(client, with: next)
        #expect(replacement.id != original.id)
        #expect((replacement.hostID == original.hostID) == sameHost)
        #expect(client.removalNotice == (sameHost ? nil : notice))
        await next.shutDown()
        await client.shutDown()
    }

    @Test func clientsPairWithACoordinatorThatKeepsManagingItsMacs() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostStore = MemorySecretStore()
        let host = managedMac(store: hostStore, at: root)
        defer { await closeAuditLogs(host) }
        // A coordinator with paired runners can still appear on a paired Mac.
        let runner = HostManagement(store: MemorySecretStore(), name: "Runner", advertises: false)
        _ = try await pair(host.managedMacs, with: runner)
        #expect(!host.canAllowManagement)
        await host.configureDefaultPool()
        await host.refreshPoolStatus()

        let first = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let second = PairedMacs(store: MemorySecretStore(), name: "Other Client", role: .client, browses: false)
        let shown = try await pair(first, with: host.management, access: .admin)
        let alsoShown = try await pair(second, with: host.management, access: .admin)
        #expect(host.management.coordinator == nil)
        #expect(host.management.clients.map(\.name) == ["Client", "Other Client"])
        #expect(host.canAddMacs)
        #expect(HostManagement(store: hostStore, name: "Managed", advertises: false).clients == host.management.clients)

        try await waitForObservation { host.management.ports[shown.id] != nil && host.management.ports[alsoShown.id] != nil }
        let otherEndpoint = try local(host.management.ports[alsoShown.id])
        await first.checkStatus(of: shown.id, at: try local(host.management.ports[shown.id]))
        await second.checkStatus(of: alsoShown.id, at: otherEndpoint)
        #expect(first.status(of: shown.id) == .online)
        #expect(second.status(of: alsoShown.id) == .online)
        #expect(second.settings[alsoShown.id]?.report?.poolStatus?.configuration.maximumConcurrentJobs == HostInstallation.defaultMaximumConcurrentJobs)
        // The menu bar item's menu names the coordinator with its state and jobs.
        let menuBar = Client(pairing: second)
        menuBar.menuNeedsUpdate(menuBar.statusMenu)
        #expect(menuBar.statusMenu.items.first?.title == "Managed")
        #expect(menuBar.statusMenu.items.first?.subtitle == "Starting · 0 running · 0 waiting · Limit 4")
        let pairingMenu = NSMenu(title: "Pairing")
        menuBar.menuNeedsUpdate(pairingMenu)
        let addRunner = try #require(pairingMenu.item(withTitle: "Add Runner…"))
        #expect(menuBar.validateMenuItem(addRunner))

        // A client already paired with a coordinator refuses a second request before opening a connection.
        await #expect(throws: HostSettingsError.self) { try await first.pair(at: otherEndpoint) }
        #expect(first.clientHost == shown)
        #expect(host.management.clients.map(\.id) == [shown.id, alsoShown.id])

        // Either Mac ends the pairing, and the other client stays.
        await first.remove(shown.id)
        #expect(first.macs.isEmpty)
        #expect(first.message == nil)
        #expect(first.removalNotice == nil)
        try await waitUntil { host.management.clients.map(\.id) == [alsoShown.id] }
        let readAt = second.settings[alsoShown.id]?.readAt
        host.management.removeClient(alsoShown.id)
        #expect(HostManagement(store: hostStore, name: "Managed", advertises: false).clients.isEmpty)
        await second.checkStatus(of: alsoShown.id, at: otherEndpoint)
        guard case .unreachable = second.status(of: alsoShown.id) else {
            Issue.record("Expected the coordinator to be unreachable, not \(second.status(of: alsoShown.id))")
            return
        }
        #expect(second.settings[alsoShown.id]?.readAt == readAt)
        menuBar.menuNeedsUpdate(menuBar.statusMenu)
        #expect(menuBar.statusMenu.items.first?.subtitle == "Not responding")
        #expect(!menuBar.validateMenuItem(addRunner))
        Client(pairing: first).menuNeedsUpdate(pairingMenu)
        #expect(pairingMenu.items.map(\.title) == ["Pair Coordinator…"])

        await host.management.shutDown()
        await runner.shutDown()
        await host.managedMacs.shutDown()
        await first.shutDown()
        await second.shutDown()
    }

    @Test func removalChecksRunsOnTheCoordinatorAndKeepsTheLastCountIfItStopsAnswering() async throws {
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Studio", key: Data(count: 32)), hostID: UUID())
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([host]))
        let client = PairedMacs(store: store, name: "Laptop", role: .client, browses: false)
        let pane = MacPaneModel(macs: client, id: host.id, removed: {})
        let disconnect = try #require(pane.removal)
        #expect(String(localized: disconnect.button) == "Disconnect Coordinator…")
        #expect(String(localized: disconnect.question) == "Disconnect Studio?")
        #expect(String(localized: disconnect.action) == "Disconnect")
        let pairing = "This Mac will disconnect from Studio. To show it again, pair the Macs again."
        let unknown = "Couldn’t check for runs in progress on Studio. " + pairing
        #expect(await pane.removalConsequence() == unknown)

        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        var active = HostRun(operation: operation, client: host.pairing)
        active.state = .running
        let reads = Mutex(0)
        let resume = AsyncStream<Void>.makeStream()
        let server = try await listener(key: host.pairing.symmetricKey, identity: host.id.uuidString) { [active] request, reply, _ in
            guard case .runs = request else { return try await reply(.refused("No settings.")) }
            let read = reads.withLock { count in count += 1; return count }
            switch read {
            case 1: try await reply(.runs(RunReport(runs: [])))
            case 2:
                for await _ in resume.stream {}
                try await reply(.runs(RunReport(runs: [active])))
            default: try await reply(.refused("Run history unavailable."))
            }
        }
        defer { server.task.cancel() }
        await client.checkStatus(of: host.id, at: server.endpoint)
        _ = try await client.clientReply(.runs, from: host)
        var shown = false
        let checking = Task {
            defer { shown = true }
            return await pane.removalConsequence()
        }
        try await waitUntil { shown || reads.withLock { $0 } == 2 }
        #expect(!shown)
        resume.continuation.finish()
        let warning = "1 run on Studio may stop. " + pairing
        #expect(await checking.value == warning)
        #expect(await pane.removalConsequence() == warning)
        #expect(reads.withLock { $0 } == 3)

        let coordinator = PairedMacs(store: store, name: "Coordinator", role: .coordinator, browses: false)
        await coordinator.checkStatus(of: host.id, at: server.endpoint)
        let runner = MacPaneModel(macs: coordinator, id: host.id, removed: {})
        let remove = try #require(runner.removal)
        #expect(String(localized: remove.button) == "Remove Runner…")
        #expect(String(localized: remove.question) == "Remove Studio?")
        #expect(String(localized: remove.action) == "Remove")
        #expect(await runner.removalConsequence() == "This Mac will stop managing Studio. To manage it again, pair the Macs again.")
        #expect(reads.withLock { $0 } == 3)
        await coordinator.shutDown()
        await client.shutDown()
    }

    @Test func removalCountsOnlyRunsUsingTheSelectedPairing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root)
        defer { await closeAuditLogs(host) }
        let runner = HostManagement(store: MemorySecretStore(), name: "Mini", advertises: false)
        let managed = try await pair(host.managedMacs, with: runner)
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        let endpoint = try local(host.management.ports[shown.id])
        await client.checkStatus(of: shown.id, at: endpoint)
        let laptop = try #require(host.management.clients.first)
        let other = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        let history = host.operations.history
        let pane = MacPaneModel(macs: host.managedMacs, id: managed.id, removed: {})
        let pairing = "This Mac will stop managing Mini. To manage it again, pair the Macs again."
        #expect(await pane.removalConsequence() == pairing)
        _ = try await client.clientReply(.runs, from: shown)
        let queued = history.begin(HostRun(operation: operation, client: laptop))
        var local = HostRun(operation: operation, client: other)
        local.state = .running
        history.begin(local)
        var forwarded = HostRun(operation: operation, client: laptop)
        forwarded.state = .running
        forwarded.runnerID = managed.id
        forwarded.runner = "Before renaming"
        history.begin(forwarded)
        #expect(await pane.removalConsequence() == "1 run on Mini may stop. " + pairing)
        #expect(host.management.removalConsequence(of: laptop) ==
            "1 run will stop. 1 queued run will be cancelled. Laptop can no longer connect to this Mac. To show this Mac there again, pair the Macs again.")
        let relay = client.macsManaged(by: shown.id)
        let throughHost = MacPaneModel(macs: relay, id: managed.id, relay: (client, shown.id), removed: {})
        let relayedPairing = "Studio will stop managing Mini. To manage it again, pair the Macs again."
        #expect(await throughHost.removalConsequence() == "1 run on Mini may stop. " + relayedPairing)
        #expect(await client.removalImpact(of: shown.listed) == "1 run on Studio may stop. 1 queued run may be cancelled.")
        history.interrupt(queued)
        history.interrupt(forwarded.id)
        #expect(await throughHost.removalConsequence() == relayedPairing)
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        #expect(!throughHost.canRemove)
        #expect(throughHost.removalCandidate == managed.listed)
        let removal = try #require(throughHost.removal)
        #expect(String(localized: removal.button) == "Remove Runner…")
        #expect(await throughHost.removalConsequence() == "Couldn’t check for runs in progress on Mini. " + relayedPairing)
        client.browsingStateChanged(.ready)
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(await pane.removalConsequence() == pairing)
        #expect(host.management.removalConsequence(of: laptop) ==
            "Laptop can no longer connect to this Mac. To show this Mac there again, pair the Macs again.")
        let second = HostManagement(store: MemorySecretStore(), name: "Worker", advertises: false)
        let peer = try await pair(host.managedMacs, with: second)
        host.managedMacs.settings(of: peer.id)?.packageListenerError = "Package service unavailable."
        await relay.remove(managed.id)
        #expect(relay.listedMacs == [peer.listed])
        #expect(runner.coordinator?.id == managed.id)
        await client.refresh(shown.id)
        #expect(client.removalNotice == "Couldn’t confirm disconnection from Mini. In General on Mini, turn on Coordinator and choose Stop Management.")
        #expect(relay.paneMessage == "Worker: Package service unavailable.")
        client.dismissRemovalNotice()
        await client.refresh(shown.id)
        #expect(client.removalNotice == nil)
        #expect(relay.paneMessage == "Worker: Package service unavailable.")
        await history.flush()
        await second.shutDown()
        await runner.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
        await client.shutDown()
    }

    @Test func aCoordinatorReportClearsTheRefreshFailureAfterTheLastRunnerLeaves() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Studio", at: root)
        defer { await closeAuditLogs(coordinator) }
        let runner = HostManagement(store: MemorySecretStore(), name: "Mini", advertises: false)
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        defer {
            await runner.shutDown()
            await coordinator.managedMacs.shutDown()
            await coordinator.management.shutDown()
            await client.shutDown()
        }
        let mac = try await pair(coordinator.managedMacs, with: runner)
        let shown = try await pair(client, with: coordinator.management, access: .admin)
        try await waitForObservation { coordinator.management.ports[shown.id] != nil }
        let endpoint = try local(coordinator.management.ports[shown.id])
        await client.checkStatus(of: shown.id, at: endpoint)
        let relay = client.macsManaged(by: shown.id)
        #expect(relay.listedMacs == [mac.listed])

        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        await relay.refresh(mac.id)
        let failure = try #require(relay.paneMessage)
        await coordinator.managedMacs.remove(mac.id)
        let notice = try #require(coordinator.managedMacs.message)
        #expect(failure != notice)

        client.browsingStateChanged(.ready)
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(relay.listedMacs.isEmpty)
        #expect(relay.paneMessage == notice)
    }

    @Test(arguments: [true, false])
    func aClientReadsWhetherARemovedRunnerWasToldFromTheCoordinatorsReply(reported: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Studio", at: root)
        defer { await closeAuditLogs(coordinator) }
        let runner = HostManagement(store: MemorySecretStore(), name: "Mini", advertises: false)
        let mac = try await pair(coordinator.managedMacs, with: runner)
        await runner.shutDown()
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let shown = try await pair(client, with: coordinator.management, access: .admin)
        // Answers as the coordinator does, or as an earlier coordinator that reported the removal only in its message.
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            var request = request
            if case .settings(.read) = request {
                try await reply(await coordinator.answer(.read))
                guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(await coordinator.github.answer(.read))
                request = try await next()
            }
            guard case .macs(let macs) = request,
                  case .macs(var report) = await coordinator.managedMacsRelay.answer(macs, from: shown.id, on: coordinator).reply else {
                throw HostLinkError.unexpectedReply
            }
            if !reported { report.unconfirmedRemoval = nil }
            try await reply(.macs(report))
        }
        defer { server.task.cancel() }
        await client.checkStatus(of: shown.id, at: server.endpoint)
        let relay = client.macsManaged(by: shown.id)
        #expect(relay.listedMacs == [mac.listed])

        await relay.remove(mac.id)
        #expect(relay.listedMacs.isEmpty)
        let report = try #require(coordinator.managedMacs.message)
        #expect(coordinator.managedMacs.unconfirmedRemoval == .init(mac: mac.id, report: report))
        if reported {
            #expect(client.removalNotice == "Couldn’t confirm disconnection from Mini. In General on Mini, turn on Coordinator and choose Stop Management.")
            #expect(relay.paneMessage == nil)
        } else {
            #expect(client.removalNotice == nil)
            #expect(relay.paneMessage == report)
        }
        await coordinator.managedMacs.shutDown()
        await coordinator.management.shutDown()
        await client.shutDown()
    }

    @Test func managedRunnerListsRemainCompatibleWithEarlierPeers() throws {
        struct PreviousMac: Codable {
            let id: HostPairing.ID
            let name: String
            let status: PairedMacs.Status
            let settings: HostSettingsReport?
            let readAt: Date?
            let publicVM: PublicRunnerStatus?
        }
        let encoder = PropertyListEncoder()
        let decoder = PropertyListDecoder()
        var mac = ManagedMacsReport.Mac(id: UUID(), hostID: UUID(), name: "Mini", status: .notFound, settings: nil, readAt: nil)
        let previous = try decoder.decode([PreviousMac].self, from: encoder.encode([mac]))
        #expect(previous.map(\.id) == [mac.id])
        let restored = try decoder.decode([ManagedMacsReport.Mac].self, from: encoder.encode(previous))
        mac.hostID = nil
        #expect(restored == [mac])
    }

    @Test(arguments: [true, false])
    func pairingARunnerAgainThroughItsCoordinatorClearsOnlyItsRemovalNotice(hadHostID: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Studio", at: root.appending(path: "Host"))
        defer { await closeAuditLogs(host) }
        let store = MemorySecretStore()
        let runnerRoot = root.appending(path: "Runner")
        let runner = managedMac(named: "Mini", store: store, at: runnerRoot)
        let other = managedMac(named: "Mini", at: root.appending(path: "Other"))
        defer { await closeAuditLogs(runner, other) }
        let original = try await pair(host.managedMacs, with: runner.management)
        // The coordinator has the runner's last report but no longer has an endpoint for it.
        runner.sampleResources()
        let session = try #require(runner.resourceHistory.samples.last?.clock?.session)
        host.managedMacs.settings(of: original.id)?.show(HostSettingsReport(runner))
        await runner.management.shutDown()
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        await client.checkStatus(of: shown.id, at: try local(host.management.ports[shown.id]))
        let relay = client.macsManaged(by: shown.id)
        if !hadHostID {
            // An older coordinator omitted the Mac ID at removal, even if it updates before pairing again.
            var previous = host.managedMacsRelay.report(for: shown.id, on: host)
            previous.macs[0].hostID = nil
            relay.show(previous)
        }
        await relay.remove(original.id)
        #expect(runner.management.coordinator?.id == original.id)
        let notice = try #require(client.removalNotice)
        #expect(notice == host.managedMacs.removalNotice)

        relay.discoverPairableMacs()
        try await waitUntil { host.managedMacs.isDiscovering }
        func add(_ mac: HostSettingsModel, id: String) async throws {
            let endpoint = try await waitToPair(mac.management)
            host.managedMacs.pairableMacsChanged([.init(id: id, name: "Mini", endpoint: endpoint)])
            try await waitUntil { relay.waitingMacs.first?.id == id }
            let pairing = Task { try await relay.pair(with: id) }
            try await waitForObservation { relay.codeConfirmation != nil && mac.management.pairingWindow?.request?.code != nil }
            try await relay.confirmCode()
            mac.management.allowPairing()
            let added = try await pairing.value
            #expect(added.id != original.id)
            try await waitForObservation { mac.management.managementPort != nil }
            mac.sampleResources()
            await host.managedMacs.checkStatus(of: added.id, at: try local(mac.management.managementPort))
            await client.refresh(shown.id)
        }

        #expect(other.management.hostID != original.hostID)
        try await add(other, id: "other")
        #expect(client.removalNotice == notice)
        #expect(host.managedMacs.removalNotice != nil)
        let restarted = managedMac(named: "Mini", store: store, at: runnerRoot)
        defer { await closeAuditLogs(restarted) }
        #expect(restarted.management.hostID == original.hostID)
        await restarted.management.stopManagement()
        try await add(restarted, id: "original")
        #expect(try #require(restarted.resourceHistory.samples.last?.clock?.session) != session)
        if !hadHostID {
            #expect(client.removalNotice == notice)
            client.dismissRemovalNotice()
        }
        #expect(client.removalNotice == nil)
        #expect(host.managedMacs.removalNotice == nil)
        #expect(relay.paneMessage == nil)
        relay.stopDiscoveringPairableMacs()
        await host.managedMacsRelay.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
        await restarted.management.shutDown()
        await other.management.shutDown()
        await client.shutDown()
    }

    @Test func aCoordinatorRegistersItsRunnersAfterAClientChangesItsJobLimit() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        let installs = Installs()
        let listing: [GitHubTestTransport.Reply] = [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}]}"#),
        ]
        let noRunners = GitHubTestTransport.Reply(path: "/repos/owner/Project/actions/runners", body: #"{"runners":[]}"#)
        let names = (1...2).map { RunnerProvisioner.runnerName(hostName: "Coordinator", repository: repository, slot: $0) }
        let registered = names.enumerated().map { index, name in
            #"{"id":\#(index + 1),"name":"\#(name)","status":"offline","busy":false,"labels":[{"name":"xcode-runnerkit"}]}"#
        }
        // Restoring the sign-in lists the repositories, and the limit change synchronizes once.
        let transport = GitHubTestTransport(listing + listing + [
            noRunners,
            .init(path: "/repos/owner/Project/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repos/actions/runner/releases/latest", body: #"{"assets":[{"name":"actions-runner-osx-arm64-2.338.0.tar.gz","browser_download_url":"https://example.invalid/runner.tar.gz","digest":"sha256:\#(String(repeating: "a", count: 64))"}]}"#),
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration-token"}"#),
            .init(path: "/repositories/1", body: #"{"id":1,"full_name":"owner/Project","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/1/actions/permissions/fork-pr-workflows-private-repos", body: #"{"run_workflows_from_fork_pull_requests":false}"#),
            .init(path: "/repositories/1/actions/runners/registration-token", body: #"{"token":"registration-token"}"#),
            .init(path: noRunners.path, body: #"{"runners":[\#(registered.joined(separator: ","))]}"#),
        ])
        let githubClient = GitHubClient { request in
            let (data, response) = try await transport.send(request)
            // The installer's registrations do not invalidate the session's cached empty listing.
            if request.url?.path == noRunners.path, request.cachePolicy == .useProtocolCachePolicy {
                return (Data(noRunners.body.utf8), response)
            }
            return (data, response)
        }
        let credentials = MemorySecretStore()
        try credentials.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let host = managedMac(at: root) { installation in
            try? GitHubHostConfiguration(repositories: [repository])
                .save(to: installation.hostRoot.appending(path: "github-host.json"))
            return GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
                installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory), client: githubClient,
                authentication: GitHubAuthentication(clientID: "app", client: githubClient, store: credentials),
                provisioner: RunnerProvisioner(
                    installation: installation, installerURL: root.appending(path: "unused-installer.sh"), client: githubClient,
                    hostName: "Coordinator", prepareArchive: { _ in installation.homeDirectory.appending(path: "runner.tar.gz") },
                    installRunner: { request in
                        let index = try #require(names.firstIndex(of: request.runnerName))
                        try await installs.install(request, in: installation, agentID: index + 1)
                    }
                )
            )
        }
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        await host.refreshPoolStatus()
        await host.github.restore()
        host.github.storageIsReady = true

        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        await client.checkStatus(of: shown.id, at: try local(host.management.ports[shown.id]))
        let settings = try #require(client.settings[shown.id])

        settings.runnerDraft.pool.capacityInput = "-1"
        await client.applyPoolConfiguration(of: shown.id)
        #expect(settings.runnerDraft.errors[.pool] == "Enter a whole number of zero or more for each job limit.")
        settings.runnerDraft.pool.capacityInput = "2"
        #expect(await client.applyPoolConfiguration(of: shown.id))
        #expect(try host.pool.configuration()?.maximumConcurrentJobs == 2)
        // The coordinator registers the runners for its new limit, as after its own Apply. The paired Mac sends no token.
        try await waitUntil { await installs.requests.count == 2 }
        try await waitUntil { !host.github.isSynchronizing }
        #expect(await installs.requests.allSatisfy { $0.registrationToken == "registration-token" })
        #expect(host.github.report.runnerStatuses.first?.registeredCount == 2)
        for name in names {
            let folder = RunnerDirectory(url: try host.installation.runnersRoot().appending(path: name))
            #expect(try folder.jobRegistration()?.repositoryID == repository.id)
        }
        #expect(await transport.requests.count == 14)
        await #expect(throws: HostLinkError.refused("Managed changes its runners only for its coordinator.")) {
            _ = try await client.requestRunners(.inventory, from: shown.id)
        }

        await host.management.shutDown()
        await client.shutDown()
    }

    @Test func aClientSignsACoordinatorInToGitHubAndChoosesItsRepositories() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        let organizationRepository = GitHubRepository(id: 2, fullName: "team/Shared", isPrivate: true, visibility: "internal")
        let publicRepo = GitHubRepository(id: 3, fullName: "team/Widget", isPrivate: false, visibility: "public")
        let privateRepo = GitHubRepository(id: 4, fullName: "team/Secret", isPrivate: true, visibility: "private")
        let transport = GitHubTestTransport([
            .init(path: "/login/device/code", body: #"{"device_code":"device-secret","user_code":"USER-CODE","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#),
            .init(path: "/login/oauth/access_token", body: #"{"access_token":"token-secret"}"#),
            .init(path: "/user", body: #"{"id":1,"login":"owner"}"#),
            .init(path: "/user/installations", body: #"{"installations":[{"id":10,"account":{"id":1},"html_url":"https://github.com/settings/installations/10"}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project"}]}"#),
            .init(path: "/user/installations", body: #"{"installations":[{"id":10},{"id":20}]}"#),
            .init(path: "/user/installations/10/repositories", body: #"{"repositories":[{"id":1,"full_name":"owner/Project"}]}"#),
            .init(path: "/user/installations/20/repositories", body: #"{"repositories":[{"id":2,"full_name":"team/Shared","private":true,"visibility":"internal"},{"id":3,"full_name":"team/Widget","private":false,"visibility":"public"},{"id":4,"full_name":"team/Secret","private":true,"visibility":"private"}]}"#),
        ])
        let githubClient = await transport.client
        // The coordinator asks GitHub for the token once the test lets its wait end, as after the person authorizes the app.
        let authorized = AsyncStream<Void>.makeStream()
        let authentication = GitHubAuthentication(clientID: "app", client: githubClient, store: MemorySecretStore(), sleep: { _ in
            for await _ in authorized.stream { return }
        })
        var openedOnHost: [URL] = []
        let host = managedMac(at: root) { installation in
            GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) },
                installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                app: GitHubApp(clientID: "app", slug: "host-app"), client: githubClient, authentication: authentication,
                openURL: { openedOnHost.append($0); return true }
            )
        }
        defer { await closeAuditLogs(host) }
        await host.github.restore()
        var opened: [URL] = []
        let client = PairedMacs(
            store: MemorySecretStore(), name: "Client", role: .client, browses: false, openURL: { opened.append($0); return true }
        )
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        let endpoint = try local(host.management.ports[shown.id])
        await client.checkStatus(of: shown.id, at: endpoint)
        let settings = try #require(client.settings[shown.id])
        #expect(settings.github?.hasRestored == true)
        #expect(settings.github?.accountLogin == nil)

        // The code appears on the paired Mac, and GitHub's page opens there and not on the coordinator.
        await client.signIn(to: shown.id)
        #expect(settings.github?.signInCode?.userCode == "USER-CODE")
        #expect(opened == [URL(string: "https://github.com/login/device")!])
        #expect(openedOnHost.isEmpty)
        func sent() throws -> String { String(decoding: try JSONEncoder().encode(try #require(settings.github)), as: UTF8.self) }
        #expect(try !sent().contains("device-secret"))

        // The coordinator finishes the sign-in and keeps the token. The paired Mac's next read shows the account.
        authorized.continuation.yield()
        try await waitUntil { host.github.account != nil && !host.github.isConnecting }
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(settings.github?.accountLogin == "owner")
        #expect(settings.github?.selectableRepositories == [repository])
        #expect(try !sent().contains("token-secret"))
        // The app's only installation is for the account that signed in, so the page that opens is that installation's.
        client.addRepositories(to: shown.id)
        #expect(opened.last == URL(string: "https://github.com/settings/installations/10")!)
        #expect(settings.github?.addOrganizationURL == URL(string: "https://github.com/apps/host-app/installations/new"))
        client.addRepositories(to: shown.id, organization: true)
        #expect(opened.last == settings.github?.addOrganizationURL)
        await client.reloadRepositories(of: shown.id)
        #expect(settings.github?.selectableRepositories == [repository, privateRepo, organizationRepository, publicRepo])
        let window = ClientWindowModel(pairing: client)
        let panes = try #require(window.panes)
        let native = panes.repositories(.privateRunners)
        let isolated = panes.repositories(.publicRunners)
        let other = panes.repositories(.other)
        #expect(window.sidebarGroups[2].rows.map(\.title) == ["Private", "Public", "Other"])
        #expect(panes.general.repositories.isEmpty && !panes.general.showsSave)
        #expect(native.showsSave && isolated.showsSave && other.showsSave)
        #expect(native.repositories == [privateRepo])
        #expect(isolated.repositories == [publicRepo])
        #expect(other.repositories == [repository, organizationRepository])
        #expect(other.repositoryRows.map(\.status) == ["Visibility unverified", "Internal"])
        other.selection = [organizationRepository.id]
        other.save()
        let reopened = OverviewModel(coordinator: .remote(client, shown), pane: .repositories(.other))
        #expect(reopened.isSaving)
        try await waitUntil { !reopened.isSaving }
        // The reply acknowledges the write before the paired Mac has read the result of runner registration.
        #expect(settings.github?.isSavingSelection == true)
        #expect(settings.githubError == nil)
        #expect(settings.github?.savedRepositoryIDs == [organizationRepository.id])
        let record = host.installation.hostRoot.appending(path: "github-host.json")
        let saved = try GitHubHostConfiguration.load(from: record)
        #expect(saved.repositories == [organizationRepository])
        #expect(saved.viewOnly == [organizationRepository.id])
        // The coordinator's own window shows the selection, as it does for any change it did not make.
        #expect(host.github.selectedRepositoryIDs == [organizationRepository.id])
        // The coordinator reports what registering the runners waits for, as its own Apply does.
        try await waitUntil { !host.github.isSavingSelection }
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(settings.github?.errorMessage?.contains("pending until storage is ready") == true)

        #expect(!reopened.canSave && reopened.canRetryRegistration)
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        #expect(reopened.connection != nil && reopened.github?.registrationNeedsRetry == true)
        #expect(!reopened.showsRetryRegistration && !reopened.canRetryRegistration)
        client.browsingStateChanged(.ready)
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(reopened.showsRetryRegistration && reopened.canRetryRegistration)
        // Another client edits the coordinator before this one retries registration.

        let latest: Set<Int> = [repository.id, organizationRepository.id]
        try host.github.saveSelection(latest)
        reopened.retryRegistration()
        try await waitUntil { !reopened.isSaving && !host.github.isSavingSelection }
        #expect(host.github.savedRepositoryIDs == latest)
        let option = HostJobOptions.Entry(name: "LANG", value: "en_US.UTF-8")
        let environments = panes.environments
        #expect(environments.showsSave)
        environments[jobOptions: .environment] = [option]
        #expect(!reopened.canSave)
        environments.save()
        try await waitUntil { !environments.isSaving }
        #expect(host.github.savedRepositoryIDs == latest)
        #expect(reopened.selection == latest)
        try await waitUntil { !host.github.isSavingSelection }
        #expect(host.jobOptions?.environment == [option])
        await client.checkStatus(of: shown.id, at: endpoint)

        native.selection.insert(privateRepo.id)
        isolated.selection = [publicRepo.id]
        isolated.revert()
        #expect(native.hasEdits && !isolated.hasEdits)
        isolated.selection = [publicRepo.id]

        // A concurrent update to another section must survive this Mac's stale read.
        try host.github.saveSelection([repository.id])
        try #require(isolated.canSave)
        isolated.save()
        try await waitUntil { !isolated.isSaving && !host.github.isSavingSelection }
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(host.github.savedRepositoryIDs == [repository.id, publicRepo.id])
        #expect(native.selection == [privateRepo.id] && native.hasEdits)
        #expect(!isolated.hasEdits)
        #expect(reopened.selection == [repository.id])
        let invalid = RepositoryEdits(scope: .privateRunners, login: "owner", added: [], removed: [publicRepo.id])
        #expect(throws: HostSettingsError.self) { try invalid.applying(to: host.github.report) }
        // Saving Private leaves a pending change in Other alone.
        other.selection.insert(organizationRepository.id)
        native.save()
        try await waitUntil { !native.isSaving && !host.github.isSavingSelection }
        #expect(settings.githubError == nil && !native.hasEdits)
        #expect(host.github.savedRepositoryIDs == [repository.id, privateRepo.id, publicRepo.id])
        #expect(host.github.selectedPublicRepositories == [publicRepo])
        #expect(other.hasEdits)
        other.revert()
        #expect(other.selection == [repository.id])

        #expect(panes.general.accountErrors.isEmpty)
        panes.general.signOut(confirmedLogin: "previous-account")
        try await waitUntil { panes.general.accountErrors.first?.contains("account changed") == true }
        #expect(settings.github?.accountLogin == "owner")
        environments[jobOptions: .environment] = []
        #expect(environments.canSave)
        environments.selectedEnvironment = .repository(privateRepo.id)
        #expect(!environments.showsSave && !environments.canSave)
        environments.revert()
        environments.save()
        #expect(!environments.isSaving && environments.hasEdits)
        environments.selectedEnvironment = nil
        #expect(!environments.showsSave)
        environments.selectedEnvironment = .shared(.environment)
        #expect(environments.showsSave && environments.canSave)
        environments.revert()
        #expect(environments[jobOptions: .environment] == [option])
        environments.selectedEnvironment = .repository(privateRepo.id)
        environments.updateEnvironment(visible: true)
        environments.updateEnvironment(visible: false)
        #expect(environments.repositoryEnvironment?.login == "owner")
        other.query = "Project"
        other.owner = "owner"
        await client.signOut(of: shown.id, confirmedLogin: "owner")
        try await waitUntil { other.query.isEmpty && other.owner.isEmpty }
        #expect(window.sidebarGroups[2].rows.map(\.title) == ["Private", "Public"])
        #expect(settings.github?.accountLogin == nil)
        environments.updateEnvironment(visible: false)
        #expect(environments.repositoryEnvironment == nil)
        #expect(host.github.account == nil)
        #expect(await transport.requests.count == 8)

        await host.management.shutDown()
        await client.shutDown()
    }

    @Test func discoveryStopsAfterTheHostSettingsAreReleased() async {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let macs: PairedMacs
        let relay: ManagedMacsRelay
        weak var releasedHost: HostSettingsModel?
        do {
            let host = managedMac(at: root)
            defer { await closeAuditLogs(host) }
            releasedHost = host
            macs = host.managedMacs
            relay = host.managedMacsRelay
            _ = await relay.answer(.discover, from: nil, on: host)
        }
        #expect(releasedHost == nil)
        #expect(macs.isDiscovering)
        #expect(!AddMacModel(macs: macs).isLookingForMacs)
        await relay.shutDown()
        #expect(!macs.isDiscovering)
    }

    #if arch(arm64)
    @available(macOS 27, *)
    @Test func publicVMOnCoordinatorWithdrawsOnPauseAndReceivesLocalJob() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 1
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 1))
        let dispatch = host.github.dispatch
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9])
        dispatch.open(intake)
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 1)
        controls.update(dispatch.plan([.init(id: 1, fullName: "owner/Project1", isPrivate: false, visibility: "public")],
                                      for: host.management.hostID))
        let slot = PublicVMSlot(1, controls: controls)
        let location = GitHubJobDispatch.Slot(mac: host.management.hostID, number: 1)
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { for fd in sockets { close(fd) } }
        let wire = try VMWire(sockets[0])
        let idle = Task { try await slot.waitForJob(on: wire, at: location, coordinator: nil) }
        defer { idle.cancel() }
        try await waitUntil { dispatch.capacity(for: 1) == 1 }
        await controls.apply(.init(id: UUID(), operation: .setPaused(true)))
        #expect(try await idle.value == nil)
        #expect(dispatch.capacity(for: 1) == 0)
        await controls.apply(.init(id: UUID(), operation: .setPaused(false)))
        let pressured = Task { try await slot.waitForJob(on: wire, at: location, coordinator: nil) }
        defer { pressured.cancel() }
        try await waitUntil { dispatch.capacity(for: 1) == 1 }
        controls.update(dispatch.plan(controls.repositories, for: host.management.hostID))
        controls.memoryPressure = 2
        #expect(slot.isReady(for: 1))
        controls.memoryPressure = 4
        #expect(try await pressured.value == nil)
        #expect(dispatch.capacity(for: 1) == 0)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() }
        controls.memoryPressure = 2
        try await slot.runIfAvailable {
            let waiting = Task { try await slot.waitForJob(on: wire, at: location, coordinator: nil) }
            defer { waiting.cancel() }
            try await waitUntil { dispatch.capacity(for: 1) == 1 }
            try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
            let job = try #require(try await waiting.value)
            #expect(job.jit == "one-job" && job.runnerID == 9)
            #expect(slot.report?.repository == "owner/Project1")
            try slot.consume(1)
            slot.release()
            try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: nil, in: intake)
            try await dispatch.finish(location, id: job.id, error: nil)
        }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
    }

    private func nativeFolder(at root: URL, repository: Int, kind: RunnerWorkload = .simulator) throws -> NativeRunnerFolder {
        let directory = RunnerDirectory(url: root.appending(path: "\(repository)-\(kind.rawValue)", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
        try Data().write(to: directory.url.appending(path: ".xcode-runner-host"))
        try JSONEncoder().encode(["workFolder": "Work"]).write(to: directory.registrationFile)
        let registration = try directory.configureJobRunner(repositoryID: repository, labels: [kind.rawValue])
        return try NativeRunnerFolder(directory, registration: registration, xcode: nil)
    }

    @Test func nativePoolOffersExcludeDirectRunsAndWaiters() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let pool = host.pool
        let a = try nativeFolder(at: root, repository: 1)
        let b = try nativeFolder(at: root, repository: 2)
        let mac = try nativeFolder(at: root, repository: 1, kind: .macOS)
        let limits = try await pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 0))
        #expect(NativeRunnerFolder.enabled(a.registration, limits: limits, access: host.xcodeStorageAccess))
        #expect(!NativeRunnerFolder.enabled(mac.registration, limits: limits, access: host.xcodeStorageAccess))
        func choices() async throws -> [[Int: NativeRunnerFolder]] {
            NativeRunnerSlot.choices([a, b], status: try await pool.status(), failures: [:])
        }
        #expect(try await choices() == [[1: a, 2: b]])
        let direct = try #require(try await pool.reserveAvailableSlot())
        #expect(try await choices().isEmpty)
        let waiter = try await pool.enqueue(requestedAt: .now)
        try await direct.withDescriptor { _ in }
        #expect(try await choices().isEmpty)
        let next = try #require(try await pool.reserve(waiter))
        try await next.withDescriptor { _ in }
        #expect(try await choices().count == 1)
    }

    @Test func macOSJobsUseTheVerifiedDiskImageAcrossRestarts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let host = managedMac(at: root)
        let storage = try host.installation.initializeStorage()
        let image = XcodeJobImage(storage: storage, installation: host.installation)
        defer {
            do {
                try await host.audit.close()
                try await image.eject()
                try FileManager.default.removeItem(at: root)
            } catch { Issue.record(error) }
        }
        host.storageDidBecomeAvailable(storage)
        let mac = try nativeFolder(at: root, repository: 1, kind: .macOS)
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1))
        let original = storage.buildDirectory.appending(path: "previous")
        try Data("original".utf8).write(to: original)
        func check() async {
            await host.refreshXcodeStorageAccess(in: storage, run: { tool, file, disclaim in
                if file.deletingLastPathComponent().path == storage.buildDirectory.path {
                    return .exited(disclaim ? 1 : 0)
                }
                return try await XcodeStorageAccess.runLipo(tool, file: file, disclaim: disclaim)
            }, isExternal: { _ in true })
        }
        try Data("unrelated".utf8).write(to: storage.macOSJobImage)
        await check()
        #expect(host.macOSStorage == nil)
        #expect(HostPairingReport(host.management).xcodeStoragePreparationError?.contains(storage.macOSJobImage.path) == true)
        #expect(try Data(contentsOf: storage.macOSJobImage) == Data("unrelated".utf8))
        try FileManager.default.removeItem(at: storage.macOSJobImage)
        await check()
        #expect(host.xcodeStoragePreparationError == nil)
        let jobs = try #require(host.macOSStorage)
        #expect(jobs.directory.path == image.jobs.path)
        #expect(host.activeStorageDirectory == storage.directory)
        #expect(host.xcodeStorageAccess.deniedVolume == nil)
        let slot = NativeRunnerSlot(service: UUID(), workload: .macOS, number: 0, coordinator: nil, folders: [1: mac])
        let target = try await slot.claim(1, on: host)
        let selected = try #require(slot.jobStorage)
        #expect(target.workFolder == jobs.workDirectory.appending(component: mac.directory.name).path)
        slot.release(on: host)
        let environment = host.installation.environment(for: selected, cacheStorage: storage)
        let hosted = try #require(try HostInstallation.hostedConfiguration(environment: environment))
        #expect(hosted.storage.buildDirectory.path == jobs.buildDirectory.path)
        #expect(hosted.cacheStorage.directory.path == storage.directory.path)
        let mixed = XcodeInvocation(.test, arguments: ["--destination=platform=iOS Simulator", "--", "-destination", "platform=macOS"])
        #expect(try host.jobStorage(for: .simulator, command: .xcode(mixed))?.directory == jobs.directory)
        let simulator = XcodeInvocation(.test, arguments: ["--destination=platform=iOS Simulator"])
        #expect(try host.jobStorage(for: .simulator, command: .xcode(simulator))?.directory == storage.directory)
        let previous = jobs.buildDirectory.appending(path: "retained")
        try Data("retained".utf8).write(to: previous)
        let again = try #require(try await image.prepare(createIfNeeded: false))
        #expect(again.volumeUUID == jobs.volumeUUID)
        let destination = root.appending(path: "Moved")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let conflict = jobs.directory.appending(path: "Nested")
        try FileManager.default.createDirectory(at: conflict, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await host.installation.requestStorageDirectory(conflict) }
        try FileManager.default.removeItem(at: conflict)
        _ = try await host.installation.requestStorageDirectory(destination)
        await #expect(throws: (any Error).self) { try await host.installation.prepareStorageForLaunch() }
        #expect(try host.installation.storage()?.directory == storage.directory)
        // Leave the backing device attached, as can happen on an interrupted mount.
        let unmount = try Process.run(URL(filePath: "/usr/sbin/diskutil"), arguments: ["unmount", host.installation.macOSJobMount.path])
        unmount.waitUntilExit()
        try #require(unmount.terminationStatus == 0)
        await #expect(throws: (any Error).self) { try await slot.claim(1, on: host) }
        #expect(slot.selected == nil)
        let installation = host.installation
        await host.refreshXcodeStorageAccess(in: storage) { _, file, disclaim in
            if disclaim, file.deletingLastPathComponent().path == jobs.buildDirectory.path, try installation.developerDirectory() == nil {
                try installation.saveDeveloperDirectory(root)
                await host.refreshPoolStatus()
                return .exited(0)
            }
            return .exited(disclaim ? 1 : 0)
        }
        #expect(host.savedDeveloperDirectory != nil)
        #expect(host.macOSStorage == nil)
        #expect(throws: HostAvailability.self) { try host.jobStorage(for: .simulator, command: .xcode(mixed)) }
        try installation.saveDeveloperDirectory(nil)
        await host.refreshPoolStatus()
        await check()
        let remounted = try #require(host.macOSStorage)
        #expect(remounted.volumeUUID == jobs.volumeUUID)
        #expect(try Data(contentsOf: previous) == Data("retained".utf8))
        #expect(try Data(contentsOf: original) == Data("original".utf8))
        let wrongDisk = HostInstallation.Storage(directory: storage.directory, volumeUUID: UUID().uuidString)
        await #expect(throws: HostInstallation.ConfigurationError.self) { try await XcodeJobImage(storage: wrongDisk, installation: host.installation).eject() }
        try await RemoteOperations.requireStorage(jobs)
        let moved = try await host.installation.waitForStorageForLaunch(beforeMigration: { active in
            try await host.operations.prepareForMigration(active)
        }, onUnavailable: { error in Issue.record(error) })
        let copy = XcodeJobImage(storage: moved, installation: host.installation)
        defer {
            do { try await copy.eject() }
            catch { Issue.record(error) }
        }
        let restarted = managedMac(at: root)
        defer { await closeAuditLogs(restarted) }
        restarted.storageDidBecomeAvailable(moved)
        let readable = managedMac(at: root)
        defer { await closeAuditLogs(readable) }
        readable.storageDidBecomeAvailable(moved)
        try Data().write(to: installation.macOSJobMount)
        await readable.refreshXcodeStorageAccess(in: moved) { _, _, _ in .exited(0) }
        #expect(readable.xcodeStorageAccess.deniedVolume == nil)
        #expect(HostSettingsReport(readable).xcodeStorageWarning?.contains(installation.macOSJobMount.path) == true)
        try FileManager.default.removeItem(at: installation.macOSJobMount)
        await restarted.refreshXcodeStorageAccess(in: moved) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        #expect(restarted.mountedJobStorage?.directory.path == copy.jobs.path)
        #expect(restarted.macOSStorage == nil)
        #expect(restarted.xcodeStorageAccess.deniedVolume != nil)
        await restarted.refreshXcodeStorageAccess(in: moved) { _, _, _ in .exited(0) }
        let mounted = try #require(restarted.macOSStorage)
        #expect(try Data(contentsOf: mounted.buildDirectory.appending(path: "retained")) == Data("retained".utf8))
    }

    @Test func aMoveCleansUpInterruptedOperationsInTheOriginalJobImage() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        let image = XcodeJobImage(storage: storage, installation: host.installation)
        let files = FileManager.default
        defer {
            await host.management.shutDown()
            await closeAuditLogs(host)
            do {
                try await image.eject()
                try files.removeItem(at: root)
            } catch { Issue.record(error) }
        }
        await host.refreshXcodeStorageAccess(in: storage, run: { _, file, disclaim in
            .exited(disclaim && file.deletingLastPathComponent().path == storage.buildDirectory.path ? 1 : 0)
        }, isExternal: { _ in true })
        let jobs = try #require(host.macOSStorage)
        try Data().write(to: directory.appending(path: "block-cleanup"))
        let status = try await RemoteOperationClient.run(
            .xcode(.init(.build)), in: Checkout.containing(directory), on: shown, at: endpoint,
            outputDirectory: root.appending(path: "Output"), warning: { _ in }
        ) { _ in }
        #expect(status == 3)
        let build = jobs.buildDirectory.appending(path: "Remote")
        let leftover = build.appending(path: try #require(files.contentsOfDirectory(atPath: build.path).first))
        try #require(chflags(leftover.appending(path: "Job/CleanupBlocked").path, 0) == 0)
        try await image.eject()
        try await host.operations.prepareForMigration(storage)
        let reopened = try #require(try await image.prepare(createIfNeeded: false))
        #expect(reopened.directory == jobs.directory)
        #expect(!files.fileExists(atPath: leftover.path))
    }

    @Test func xcodeStorageAccessWithdrawsAndRestoresOnlyMacOSOffers() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let storage = try host.installation.initializeStorage()
        let limits = try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 1))
        let folders = try RunnerWorkload.allCases.map { try nativeFolder(at: root, repository: 1, kind: $0) }
        let service = UUID()
        func report(_ configuration: HostExecutionPool.Configuration) -> NativeReport {
            NativeReport(service: service, folders: folders.filter {
                NativeRunnerFolder.enabled($0.registration, limits: configuration, access: host.xcodeStorageAccess)
            })
        }
        let id = host.management.hostID
        let other = UUID()
        let jobs = try #require(host.github.native[.macOS])
        let initial = report(limits)
        var disabled = limits
        disabled.macOSJobs = 0
        let withoutMacOS = report(disabled)
        _ = try await host.github.nativePlan(initial, from: id)
        try jobs.updateLabels([1: ["xcode-27"]], for: other)
        #expect(jobs.commonLabels(for: 1, on: [id, other]) == [RunnerWorkload.macOS.rawValue])
        let (intake, _) = try await publicIntake(1, at: root, runners: [])
        jobs.open(intake)
        let mac = try #require(folders.first { $0.workload == .macOS })
        let slot = NativeRunnerSlot(service: service, workload: .macOS, number: 0, coordinator: nil, folders: [1: mac])
        let waiting = Task { try await slot.receive(on: host) { _ in } }
        defer { waiting.cancel() }
        try await waitUntil { jobs.capacity(for: 1) == 1 }

        await host.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        let denied = report(limits)
        #expect(denied == withoutMacOS)
        #expect(denied.labels[.macOS] == nil)
        #expect(denied.labels[.simulator]?[1] == [RunnerWorkload.simulator.rawValue])
        #expect(denied.labels[.checks]?[1] == [RunnerWorkload.checks.rawValue])
        _ = try await host.github.nativePlan(denied, from: id)
        #expect(jobs.commonLabels(for: 1, on: [id, other]) == ["xcode-27", RunnerWorkload.macOS.rawValue])
        #expect(jobs.capacity(for: 1) == 0)
        await #expect(throws: CancellationError.self) { _ = try await slot.claim(1, on: host) }

        await host.refreshXcodeStorageAccess(in: storage) { _, _, _ in .exited(0) }
        #expect(try host.pool.configuration() == limits)
        #expect(report(limits) == initial)
        _ = try await host.github.nativePlan(report(limits), from: id)
        #expect(jobs.capacity(for: 1) == 1)
    }

    @Test func nativeRunnerFailureExcludesOnlyItsFolderForOneMinute() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let status = try await host.pool.status()
        let a = try nativeFolder(at: root, repository: 1)
        let b = try nativeFolder(at: root, repository: 2)
        let start = ContinuousClock.now
        let failures = [
            a.directory.url: NativeRunnerFolder.Failure(message: "Runner failed", failedAt: start),
            b.directory.url: NativeRunnerFolder.Failure(message: "Finish report failed", failedAt: nil)
        ]
        let before = start.advanced(by: .seconds(59))
        #expect(NativeRunnerSlot.choices([a], status: status, failures: failures, now: before).isEmpty)
        #expect(NativeRunnerSlot.choices([a, b], status: status, failures: failures, now: before) == [[2: b]])
        #expect(NativeRunnerSlot.choices([a, b], status: status, failures: failures, now: start.advanced(by: .seconds(60))) == [[1: a, 2: b]])
    }

    @Test func nativeCoordinatorClaimsItsFolderAndStopsOnlyAnUnusedRunner() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let folder = try nativeFolder(at: root, repository: 1)
        let slot = NativeRunnerSlot(service: UUID(), workload: .simulator, number: 0, coordinator: nil, folders: [1: folder])
        let dispatch = try #require(host.github.native[.simulator])
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        try dispatch.updateLabels([1: folder.labels], for: host.management.hostID)
        dispatch.open(intake)
        let job = try await slot.receive(on: host) { #expect($0 == folder) }
        #expect(job.jit == "one-job" && job.runnerID == 9)
        let body = try #require(await transport.requests.last?.httpBody)
        let request = try JSONDecoder().decode([String: String].self, from: body)
        #expect(request["name"] == folder.registration.name)
        #expect(request["workFolder"] == folder.directory.url.appending(path: "Work").path)
        #expect(try await host.pool.status()?.freeSlots == 0)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let run = Task {
            try await slot.run(withdrawn: { dispatch.plan([], for: host.management.hostID).withdrawn.contains(job.id) },
                               worker: { false }, observed: { Issue.record("No worker has started") }) { _ in
                signal.yield()
                try await Task.sleep(for: .seconds(5))
            }
        }
        defer { run.cancel() }
        for await _ in started { break }
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        await #expect(throws: CancellationError.self) { try await run.value }
        slot.release(on: host)
        try await slot.finish(job, error: nil, on: host) { _ in throw HostLinkError.unexpectedReply }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        #expect(try await host.pool.status()?.freeSlots == 1)
        #expect(!host.github.reservations.contains(folder.directory.url))
    }

    @Test(arguments: [false, true])
    func nativeHandoffTimeoutReleasesTheClaim(waitingForCompletion: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = managedMac(at: root)
        defer { await closeAuditLogs(runner) }
        try await runner.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let folder = try nativeFolder(at: root, repository: 1)
        let coordinator = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 7, count: 32))
        let slot = NativeRunnerSlot(service: UUID(), workload: .simulator, number: 0, coordinator: coordinator, folders: [1: folder])
        let key = try coordinator.coordinatorKey
        let waiting = Mutex(false)
        let (server, endpoint) = try await listener(key: key) { request, reply, next in
            guard case .nativeReady = request else { throw HostLinkError.unexpectedReply }
            try await reply(.prepareNative(1))
            guard case .nativePrepared(let target) = try await next() else { throw HostLinkError.unexpectedReply }
            #expect(target == folder.target)
            if waitingForCompletion {
                let job = GitHubRunnerJob(id: UUID(), repositoryID: 1, repository: "owner/Project", runnerID: 9, jit: "one-job", policy: nil)
                try await reply(.runnerJob(job))
                guard case .runnerReceived(job.id) = try await next() else { throw HostLinkError.unexpectedReply }
            }
            waiting.withLock { $0 = true }
            try await Task.sleep(for: .seconds(3))
            waiting.withLock { $0 = false }
            try await reply(.refused("The runner was still waiting"))
        }
        defer { server.cancel() }
        var failures: [URL: NativeRunnerFolder.Failure] = [:]
        do {
            _ = try await HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
                try await slot.receive(over: link, timeout: .milliseconds(300)) { id in
                    let target = try await slot.claim(id, on: runner)
                    #expect(try await runner.pool.status()?.freeSlots == 0)
                    #expect(runner.github.reservations.contains(folder.directory.url))
                    return target
                }
            }
            Issue.record("An incomplete handoff started a runner")
        } catch {
            #expect(error as? HostLinkError == .timedOut)
            slot.release(on: runner, after: error, failures: &failures)
        }
        #expect(waiting.withLock { $0 })
        #expect(!runner.github.reservations.contains(folder.directory.url))
        let status = try await runner.pool.status()
        #expect(status?.freeSlots == 1)
        #expect(NativeRunnerSlot.choices([folder], status: status, failures: failures).isEmpty)
        let direct = try #require(try await runner.pool.reserveAvailableSlot())
        try await direct.withDescriptor { _ in }
    }

    enum NativeRunnerExit: CaseIterable { case unused, ranJob, withdrawn, cancelled }

    @Test(arguments: NativeRunnerExit.allCases)
    func nativeRunnerExitRequiresAnObservedWorker(_ exit: NativeRunnerExit) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let folder = try nativeFolder(at: root, repository: 1)
        let slot = NativeRunnerSlot(service: UUID(), workload: .simulator, number: 0, coordinator: nil, folders: [1: folder])
        let dispatch = try #require(host.github.native[.simulator])
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        try dispatch.updateLabels([1: folder.labels], for: host.management.hostID)
        dispatch.open(intake)
        let job = try await slot.receive(on: host) { _ in }
        let audit = RunnerAudit(job: job, slot: 0, workload: slot.offer.workload.rawValue, coordinator: nil,
                                installation: host.installation, settings: host)
        let (launched, start) = AsyncStream<Void>.makeStream()
        let (running, done) = AsyncStream<Void>.makeStream()
        var observed = false
        let run = Task {
            try await slot.run(audit: audit, withdrawn: { exit == .withdrawn }, worker: { exit == .ranJob }, observed: {
                observed = true
                done.finish()
            }) { _ in
                audit.launched()
                start.finish()
                if exit != .unused { for await _ in running {} }
                audit.exitStatus = 0
            }
        }
        defer { run.cancel() }
        for await _ in launched {}
        if exit == .cancelled { run.cancel() }
        var failures: [URL: NativeRunnerFolder.Failure] = [:]
        do { try await run.value }
        catch {
            #expect(exit == .unused || error is CancellationError && exit != .ranJob)
            _ = slot.recordFailure(error, in: &failures)
        }
        #expect(observed == (exit == .ranJob))
        slot.release(on: host)
        audit.cleanedUp()
        guard case .audit(let page) = await host.answerAudit(.list(.init(dispatchID: job.id.uuidString))) else {
            throw HostLinkError.unexpectedReply
        }
        let records = page.events.filter { $0.category == "runner" }
        let listener = try #require(records.first { $0.event == "runner.listenerExit" })
        #expect(records.first?.event == "runner.cleanup")
        #expect(listener.mac == "coordinator" && listener.details["elapsedMS"] != nil)
        #expect(records.contains { $0.event == "runner.workerObserved" } == observed)
        switch exit {
        case .unused: #expect(listener.reason == "startupFailed")
        case .withdrawn: #expect(listener.reason == "withdrawn")
        case .cancelled: #expect(listener.reason == "cancelled")
        case .ranJob: #expect(listener.outcome == "finished" && listener.details["executionMS"] != nil)
        }
        let failure = failures[folder.directory.url]
        if exit == .unused {
            #expect(failure?.message == "The GitHub runner exited while a job was still awaiting pickup. See the runner log.")
        } else {
            #expect(failure == nil)
        }
        let status = try await host.pool.status()
        let failedAt = failure?.failedAt ?? .now
        #expect(NativeRunnerSlot.choices([folder], status: status, failures: failures, now: failedAt.advanced(by: .seconds(59))).isEmpty == (exit == .unused))
        #expect(NativeRunnerSlot.choices([folder], status: status, failures: failures, now: failedAt.advanced(by: .seconds(60))) == [[1: folder]])
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        try await slot.finish(job, error: failure?.message, on: host) { _ in throw HostLinkError.unexpectedReply }
        #expect(await transport.requests.last?.httpMethod == "DELETE")
        await intake.trace.timeline.flush()
        let log = try String(contentsOf: root.appending(path: "github-job-timeline.jsonl"), encoding: .utf8)
        let ended = try #require(log.split(separator: "\n").first { $0.contains(job.id.uuidString) && $0.contains("admissionEnded") })
        #expect(ended.contains(exit == .unused ? #""outcome":"failed""# : #""outcome":"finished""#))
    }

    enum FinishPairing: CaseIterable { case unchanged, removedDuringSend, replacedBeforeFinish }

    @Test(arguments: FinishPairing.allCases)
    func nativeReverseConnectionRetriesFinishAfterTheCoordinatorRestarts(_ pairing: FinishPairing) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        let runner = managedMac(at: root.appending(path: "runner"))
        let mac = try await pair(host.managedMacs, with: runner.management)
        defer {
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
            await closeAuditLogs(host, runner)
        }
        let key = try mac.pairing.coordinatorKey
        let (server, endpoint) = try await listener(key: key) { request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }
        try await runner.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let service = UUID()
        let folder = try nativeFolder(at: root, repository: 1)
        let coordinator = try #require(runner.management.coordinator)
        let slot = NativeRunnerSlot(service: service, workload: .simulator, number: 0, coordinator: coordinator, folders: [1: folder])
        let dispatch = try #require(host.github.native[.simulator])
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9])
        try dispatch.restore(in: root)
        try dispatch.updateLabels([1: folder.labels], for: mac.id)
        dispatch.open(intake)
        async let waiting = HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
            try await slot.receive(over: link) { try await slot.claim($0, on: runner) }
        }
        try await waitForObservation { dispatch.capacity(for: 1) == 1 }
        #expect(host.github.native[.macOS]?.capacity(for: 1) == 0)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        let job = try await waiting
        #expect(job.repositoryID == 1 && job.runnerID == 9)
        try dispatch.restore(in: root)
        await dispatch.reconnect(mac.id, service: service)
        #expect(dispatch.capacity(for: 1) == 1)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        slot.release(on: runner)
        if pairing == .replacedBeforeFinish {
            await runner.management.stopManagement()
            let other = PairedMacs(store: MemorySecretStore(), name: "Other", role: .coordinator, browses: false)
            defer { await other.shutDown() }
            _ = try await pair(other, with: runner.management)
        }
        var attempts = 0
        let usage = try #require(CompilationCacheUsage(hits: 0, cacheableTasks: 12))
        let clock = ManualClock()
        let interval = PairedMacs.settingsInterval
        try await HostLink.$clock.withValue(clock) {
            async let retry: Void = {
                if pairing != .replacedBeforeFinish {
                    try await clock.waitForTimer(after: interval)
                    clock.advance(by: interval)
                }
            }()
            try await slot.finish(job, error: nil, usage: usage, on: runner) { request in
                attempts += 1
                if pairing == .removedDuringSend && attempts == 1 { await runner.management.stopManagement() }
                if attempts == 1 { throw HostLinkError.timedOut }
                return try await HostLink.send(request, to: endpoint, key: key, identity: "listener")
            }
            try await retry
        }
        switch pairing {
        case .unchanged:
            #expect(attempts == 2)
            let action = ActionJob(id: 37, name: "Test", status: "completed", conclusion: "success", htmlUrl: nil, steps: nil, runnerId: 9)
            #expect(await ActionCacheHistory(root: root).measurements(repository: 1, jobs: [action])[37] == usage)
        case .removedDuringSend: #expect(attempts == 1)
        case .replacedBeforeFinish: #expect(attempts == 0)
        }
        if pairing != .unchanged {
            dispatch.unpair(mac.id)
            try await waitForObservation { dispatch.capacity(for: 1) == 0 }
        }
        #expect(await transport.requests.last?.url?.path.hasSuffix("/agents/9") == true)
        #expect(dispatch.capacity(for: 1) == 0)
        let restarted = GitHubJobDispatch(workload: .simulator)
        try restarted.restore(in: root)
        #expect(restarted.capacity(for: 1) == 0)
    }

    enum NativeDemand: CaseIterable { case withdrawn, reassigned, started }

    @Test(.timeLimit(.minutes(1)), arguments: NativeDemand.allCases)
    func publicDispatchUsesCurrentNativeDemand(afterWithdrawal: NativeDemand) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let simulator = try #require(host.github.native[.simulator])
        let (builds, _) = try await publicIntake(1, at: root, runners: [9], assigned: 1)
        simulator.open(builds)
        let busy = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        try simulator.updateLabels([1: []], for: busy.mac)
        let native = NativeOffer(service: UUID(), workload: .simulator, number: 1, repositories: [1])
        let job = try await simulator.offer(busy, pinned: nil, native: native, prepare: { _ in
            RunnerTarget(name: "iOS", workFolder: "Work")
        }) { _ in }
        try simulator.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: builds)
        try #require(simulator.plan([], for: busy.mac).withdrawn.contains(job.id))
        let started = #"[{"messageType":"JobStarted","runnerId":9,"runnerRequestId":77}]"#
        let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(started.utf8))
        let assigned = afterWithdrawal == .reassigned ? 1 : 0
        try simulator.receive(afterWithdrawal == .started ? events : [],
                              statistics: .init(totalAssignedJobs: assigned, totalAvailableJobs: 0), pollID: UUID(), in: builds)

        let vm = host.github.dispatch
        let (checks, _) = try await publicIntake(2, at: root, runners: [10], setID: 2)
        defer {
            await builds.trace.timeline.flush()
            await checks.trace.timeline.flush()
        }
        vm.open(checks)
        let idle = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let (selected, choice) = AsyncStream<UUID>.makeStream()
        let offers = [busy, idle].map { slot in
            Task.immediate { try await vm.offer(slot, pinned: nil) { _ in choice.yield(slot.mac) } }
        }
        defer { for task in offers { task.cancel() } }
        try #require(vm.capacity(for: 2) == 2)
        try vm.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: checks)
        var choices = selected.makeAsyncIterator()
        #expect(await choices.next() == (afterWithdrawal == .withdrawn ? busy : idle).mac)
    }

    @Test func nativeRunnerRefusesAStolenSlotBeforeJITAndAnotherMacTakesTheJob() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1))
        let folder = try nativeFolder(at: root, repository: 1)
        let first = NativeRunnerSlot(service: UUID(), workload: .simulator, number: 0, coordinator: nil, folders: [1: folder])
        let jobs = try #require(host.github.native[.simulator])
        let other = try #require(host.github.native[.macOS])
        let macOnly = NativeOffer(service: UUID(), workload: .macOS, number: 0, repositories: [1])
        let wrong = Task {
            try await other.offer(.init(mac: UUID(), number: 0), pinned: nil, native: macOnly, prepare: { _ in
                Issue.record("A macOS slot received a Simulator job")
                throw HostLinkError.unexpectedReply
            }) { _ in }
        }
        defer { wrong.cancel() }
        try await waitUntil { other.capacity(for: 1) == 1 }
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9])
        try jobs.updateLabels([1: folder.labels], for: host.management.hostID)
        jobs.open(intake)
        let waiting = Task { try await first.receive(on: host) { _ in } }
        defer { waiting.cancel() }
        try await waitUntil { jobs.capacity(for: 1) == 1 }
        let direct = try #require(try await host.pool.reserveAvailableSlot())
        try jobs.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        #expect(try await host.pool.status()?.waitingJobCount == 0)
        try #require(await transport.requests.count == 3)
        let second = NativeOffer(service: UUID(), workload: .simulator, number: 0, repositories: [1])
        let secondMac = UUID()
        try jobs.updateLabels([1: folder.labels], for: secondMac)
        let job = try await jobs.offer(.init(mac: secondMac, number: 0), pinned: nil, native: second, prepare: { _ in
            RunnerTarget(name: "second", workFolder: "/work")
        }) { _ in }
        #expect(job.runnerID == 9 && other.capacity(for: 1) == 1)
        #expect(await transport.requests.count == 4)
        try await direct.withDescriptor { _ in }
    }

    @Test func publicVMCanReportCacheUsageBeforeTheCoordinatorResumesListening() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        let runner = managedMac(at: root.appending(component: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        let mac = try await pair(host.managedMacs, with: runner.management)
        defer {
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
        }
        let directory = host.installation.hostRoot
        let previous = GitHubJobDispatch()
        let (intake, _) = try await publicIntake(1, at: directory, runners: [9], assigned: 1, after: [
            .init(path: "/_apis/runtime/runnerscalesets/1", body: #"{"statistics":{"totalAssignedJobs":0}}"#)
        ])
        try previous.restore(in: directory)
        previous.open(intake)
        let job = try await previous.offer(.init(mac: mac.id, number: 1), pinned: nil) { _ in }
        host.github.dispatch.open(intake)
        let usage = try #require(CompilationCacheUsage(hits: 7, cacheableTasks: 8))
        let message = HostLinkRequest.publicVMFinished(slot: 1, id: job.id, error: nil, usage: usage)
        try await host.managedMacs.answerPackageRequest(message, from: mac.pairing, reply: { reply in
            guard case .completed = reply else { throw HostLinkError.unexpectedReply }
        }, next: { throw HostLinkError.unexpectedReply })
        let action = ActionJob(id: 17, name: "Test", status: "completed", conclusion: "success", htmlUrl: nil, steps: nil, runnerId: 9)
        #expect(await ActionCacheHistory(root: directory).measurements(repository: 1, jobs: [action])[17] == usage)
    }

    @Test func publicVMReverseConnectionWithdrawsAndAcknowledgesDelivery() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        let runner = managedMac(at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        let mac = try await pair(host.managedMacs, with: runner.management)
        defer {
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
        }
        let key = try mac.pairing.coordinatorKey
        let (server, endpoint) = try await listener(key: key) { request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }
        let dispatch = host.github.dispatch
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9, 10])
        try dispatch.restore(in: root)
        dispatch.open(intake)
        let request = HostLinkRequest.publicVMReady(slot: 1, repositoryID: nil, supportsSwiftBuild: true)
        try await HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
            try await link.send(request)
            try await waitUntil { await dispatch.capacity(for: 1) == 1 }
        }
        try await waitUntil { dispatch.capacity(for: 1) == 0 }
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
        try await HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
            try await link.send(request)
            guard case .runnerJob(let job) = try await link.receive() else { throw HostLinkError.unexpectedReply }
            #expect(job.runnerID == 9)
        }
        try await waitUntil { await transport.requests.last?.httpMethod == "DELETE" }
        let job = try await HostLink.exchange(with: endpoint, key: key, identity: "listener") { link in
            try await link.send(request)
            guard case .runnerJob(let job) = try await link.receive() else { throw HostLinkError.unexpectedReply }
            try await link.send(.runnerReceived(job.id))
            guard case .completed = try await link.receive() else { throw HostLinkError.unexpectedReply }
            return job
        }
        #expect(job.runnerID == 10)
        var untrusted = SigningFrame(challenge: "private-challenge", bytes: Data("product".utf8))
        untrusted.token = "unverified-actor"
        let denied = try await HostLink.send(.signingJob(repository: 1, runner: 10, publicVM: true, request: untrusted),
                                             to: endpoint, key: key, identity: "listener")
        guard case .signingFrame(let refusal) = denied else { throw HostLinkError.unexpectedReply }
        #expect(refusal.error != nil)
        guard case .audit(let audit) = await host.answerAudit(.list(.init(category: "signing"))) else {
            throw HostLinkError.unexpectedReply
        }
        let event = try #require(audit.events.first)
        #expect(event.event == "signing.authorization" && event.outcome == "refused")
        #expect(event.details["dispatchID"] == job.id.uuidString && event.actor == mac.id.uuidString)
        #expect(event.source == "vm" && event.details["actorLogin"] == nil)
        let serialized = String(decoding: try JSONEncoder().encode(audit), as: UTF8.self)
        #expect(!serialized.contains("unverified-actor") && !serialized.contains("private-challenge"))
        await host.audit.flush()
        #expect(dispatch.capacity(for: 1) == 1)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        let error = "The guest Actions listener ended with status 4."
        let usage = try #require(CompilationCacheUsage(hits: 5, cacheableTasks: 9))
        let result = HostLinkRequest.publicVMFinished(slot: 1, id: job.id, error: error, usage: usage)
        guard case .completed = try await HostLink.send(result, to: endpoint, key: key, identity: "listener")
        else { throw HostLinkError.unexpectedReply }
        let action = ActionJob(id: 37, name: "Test", status: "completed", conclusion: "failure", htmlUrl: nil, steps: nil, runnerId: 10)
        #expect(await ActionCacheHistory(root: root).measurements(repository: 1, jobs: [action])[37] == usage)
        #expect(dispatch.plan([], for: mac.id).errors[1] == error)
        #expect(dispatch.plan([], for: UUID()).errors[1] == nil)
        #expect(await transport.requests.last?.url?.path.hasSuffix("agents/10") == true)
    }

    @available(macOS 27, *)
    @Test func disabledPublicVMSlotRetriesItsFinishAndFreesDemandForAnotherMac() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        let runner = managedMac(at: root.appending(path: "Runner"))
        let mac = try await pair(host.managedMacs, with: runner.management)
        defer {
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
            await closeAuditLogs(host, runner)
        }
        let key = try mac.pairing.coordinatorKey
        let (server, endpoint) = try await listener(key: key) { request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }
        let dispatch = host.github.dispatch
        try dispatch.restore(in: root)
        let set = "/_apis/runtime/runnerscalesets/1"
        let (intake, transport) = try await publicIntake(1, at: root, runners: [9], assigned: 1, after: [
            .init(path: set, body: #"{"statistics":{"totalAssignedJobs":1}}"#),
            .init(path: set + "/generatejitconfig", body: #"{"encodedJITConfig":"next","runner":{"id":10}}"#)
        ])
        dispatch.open(intake)
        let controls = PublicRunnerControls(installation: runner.installation)
        controls.hostedCount = 2
        let slot = PublicVMSlot(2, controls: controls)
        defer { await slot.stopFinishRetry() }
        let first = GitHubJobDispatch.Slot(mac: mac.id, number: slot.number)
        let job = try await dispatch.offer(first, pinned: nil) { _ in }
        let failure = "The guest Actions listener ended with status 4."
        var attempts = 0
        let usage = try #require(CompilationCacheUsage(hits: 1, cacheableTasks: 3))
        let clock = ManualClock()
        await HostLink.$clock.withValue(clock) {
            await #expect(throws: HostLinkError.timedOut) {
                try await slot.reportFinish(id: job.id, error: failure, usage: usage) { request in
                    attempts += 1
                    if attempts == 1 { throw HostLinkError.timedOut }
                    return try await HostLink.send(request, to: endpoint, key: key, identity: "listener")
                }
            }
        }
        async let reuse: Void = HostLink.$clock.withValue(clock) {
            try await slot.runIfAvailable { Issue.record("A new VM would retire the outstanding cache report") }
        }
        // Both the retry and the attempt to reuse the slot wait for the same interval.
        try await clock.waitForTimer(after: PairedMacs.settingsInterval, count: 2)
        #expect(slot.state == .finishing)
        controls.hostedCount = 1
        #expect(slot.draining)
        let body = #"[{"messageType":"JobAssigned","runnerRequestId":78}]"#
        let events = try JSONDecoder().decode([GitHubRunnerScaleSet.Offer].self, from: Data(body.utf8))
        try dispatch.receive(events, statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: UUID(), in: intake)
        let second = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        async let waiting = dispatch.offer(second, pinned: nil) { _ in }
        try await waitForObservation { dispatch.capacity(for: 1) == 2 }
        clock.advance(by: PairedMacs.settingsInterval)
        let next = try await waiting
        try await reuse
        #expect(attempts == 2)
        let action = ActionJob(id: 1, name: "Build", status: "completed", conclusion: "failure", htmlUrl: nil, steps: nil, runnerId: 9)
        #expect(await ActionCacheHistory(root: root).measurements(repository: 1, jobs: [action])[1] == usage)
        #expect(next.repositoryID == 1 && next.runnerID == 10)
        #expect(dispatch.plan([], for: mac.id).errors[1] == failure)
        #expect(dispatch.capacity(for: 1) == 1)
        #expect(await transport.requests.contains { $0.httpMethod == "DELETE" && $0.url?.path.hasSuffix("agents/9") == true })
    }

    @available(macOS 27, *)
    @Test func publicVMClaimsOnlySelectedRepositoriesAndDrainsWhenTheCoordinatorChanges() async throws {
        let installation = HostInstallation(homeDirectory: .temporaryDirectory.appending(path: UUID().uuidString))
        let controls = PublicRunnerControls(installation: installation)
        let first = GitHubRepository(id: 1, fullName: "owner/A", isPrivate: false, visibility: "public")
        let second = GitHubRepository(id: 2, fullName: "owner/B", isPrivate: false, visibility: "public")
        let activities = RunActivityCounter()
        let slot = PublicVMSlot(1, controls: controls, beginActivity: activities.begin)
        controls.updateRepositories([first, second, .init(id: 3, fullName: "o/Unknown"),
                                     .init(id: 4, fullName: "o/Private", isPrivate: true, visibility: "private")])
        #expect(controls.repositoryIDs == [1, 2])
        try await slot.withFreshGuest {
            try await slot.claim(first.id, name: first.fullName)
            await #expect(throws: PublicRunnerControls.Paused.self) { try await slot.claim(second.id, name: second.fullName) }
            slot.release() // GitHub withdrew the first offer before dispatch.
            try await slot.claim(second.id, name: second.fullName)
            #expect(activities.started == 0)
            try slot.consume(second.id)
            controls.updateRepositories([first])
            #expect(slot.report?.repository == second.fullName)
            slot.release()
            #expect(activities.active == 1)
            await #expect(throws: PublicRunnerControls.Paused.self) { try await slot.claim(first.id, name: first.fullName) }
        }
        #expect(activities.active == 0)
        try await slot.withFreshGuest {
            await #expect(throws: PublicRunnerControls.Paused.self) { try await slot.claim(second.id, name: second.fullName) }
            try await slot.claim(first.id, name: first.fullName)
            try slot.consume(first.id)
            #expect(slot.report?.repository == first.fullName)
        }
        #expect(activities.started == 2 && activities.active == 0)
        let fixed = PublicRunnerControls(installation: installation, pinnedRepositoryID: second.id)
        fixed.updateRepositories([first])
        #expect(fixed.repositoryIDs.isEmpty)
        fixed.updateRepositories([first, second])
        #expect(fixed.repositories == [second])
        fixed.coordinatorChanged = true
        #expect(fixed.shouldDrain)
        #expect(throws: PublicRunnerControls.Paused.self) { try fixed.checkAdmission() }
        fixed.hostedCount = 1
        fixed.updateRepositories([first])
        #expect(fixed.repositoryIDs.isEmpty)
        fixed.updateRepositories([first, second])
        #expect(fixed.repositoryIDs == [second.id])

        let original = URL(filePath: "/Volumes/VM/Runner", directoryHint: .isDirectory)
        let pairing = UUID()
        let previous = VMDeployment(initial: original, repositoryID: nil, coordinator: nil, pairing: UUID())
        #expect(VMDeployment.identity(for: nil, localID: nil, previous: previous) == previous.pairing)
        #expect(VMDeployment.identity(for: pairing, localID: nil, previous: previous) == pairing)
    }

    @available(macOS 27, *)
    @Test func concurrentPublicVMsDrainOnlyTheRetiringSlot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let file = installation.hostRoot.appending(path: "settings.json")
        #expect(throws: CocoaError.self) { try VMStorage(record: file) }
        let settings = try VMStorage(initial: root, record: file)
        try settings.pin()
        #expect(try VMStorage(record: file).directory == settings.directory)
        let coordinator = HostPairing(id: UUID(), name: "Coordinator", key: nil)
        await #expect(throws: HostLinkError.rejected) {
            try await VMImage.serve(storage: settings, repositoryID: nil, coordinator: coordinator, pairing: coordinator.id, settings: nil)
        }
        let controls = PublicRunnerControls(installation: installation, storage: settings, pinnedRepositoryID: 7)
        let first = PublicVMSlot(1, controls: controls)
        let activities = RunActivityCounter()
        let second = PublicVMSlot(2, controls: controls, beginActivity: activities.begin)
        #expect(controls.vmCount == 1)
        #expect(PublicVMSlot.directoryName(1) != PublicVMSlot.directoryName(2))
        #expect(second.report == nil)
        await controls.apply(.init(id: UUID(), operation: .setVMCount(2)))
        let repository = GitHubRepository(id: 7, fullName: "owner/Project", isPrivate: false, visibility: "public")
        controls.update(.init(repositories: [repository], listening: [7], readySlots: [2], errors: [:], completed: [], withdrawn: []))
        second.state = .waitingForJob
        #expect([first, second].filter { $0.isReady(for: 7) }.map(\.number) == [2])
        #expect(try VMStorage(initial: root, record: file).vmCount == 2)
        try controls.checkAdmission(slot: 1)
        try controls.checkAdmission(slot: 2)
        first.state = .running
        await #expect(throws: CancellationError.self) {
            try await second.withFreshGuest {
                try await second.claim(7, name: "owner/Project")
                await controls.apply(.init(id: UUID(), operation: .setVMCount(1)))
                #expect(first.report?.state == .running)
                #expect(second.report?.state == .finishing)
                try second.consume(7)
                second.release()
                #expect(activities.active == 1)
                throw CancellationError()
            }
        }
        #expect(activities.active == 0)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission(slot: 2) }
        try controls.checkAdmission(slot: 1)
        second.state = .preparingVM
        #expect(second.report == nil)
        await controls.apply(.init(id: UUID(), operation: .setVMCount(3)))
        #expect(controls.receipt?.error != nil && controls.vmCount == 1)
        await controls.apply(.init(id: UUID(), operation: .setVMCount(2)))
        await controls.apply(.init(id: UUID(), operation: .setPaused(true)))
        #expect(first.report?.state == .finishing && second.report?.state == .paused)
        await controls.apply(.init(id: UUID(), operation: .setPaused(false)))
        #expect(!first.draining && !second.draining)
        try settings.request(root.deletingLastPathComponent().appending(path: UUID().uuidString).path)
        #expect(first.draining && second.draining)
        await settings.moveIfNeeded(prepare: { throw HostSettingsError("Guest cleanup failed.") }) { _, _ in
            Issue.record("A failed cleanup must not move VM storage.")
        }
        #expect(settings.status(volumes: nil).error?.contains("Guest cleanup failed.") == true)
        #expect(!first.draining && !second.draining)
    }
    #endif

    @Test func guestBookmarkCannotOpenAReplacementFolderAtTheSamePath() throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let guest = root.appending(path: ".xhr-transient-vm", directoryHint: .isDirectory)
        try files.createDirectory(at: guest, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(VMFiles.GuestFolder(guest))
        let folder = try JSONDecoder().decode(VMFiles.GuestFolder.self, from: data)
        let opened = try folder.resolve()
        #expect(opened.resolvingSymlinksInPath().path == guest.resolvingSymlinksInPath().path)
        opened.stopAccessingSecurityScopedResource()

        let old = root.appending(path: "Old")
        try files.moveItem(at: guest, to: old)
        try files.createDirectory(at: guest, withIntermediateDirectories: false)
        try files.removeItem(at: old)
        #expect(throws: (any Error).self) { try folder.resolve() }
    }

    @Test func aVMImageLockIsFreeOnceReleasedWhileAnotherProcessStarts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Until it runs its program, a new process holds a copy of each descriptor that its parent leaves open to it,
        // and a lock lasts as long as any copy. Setup locks the image again right after building its cache.
        let relocking = Task.detached {
            while !Task.isCancelled { try VMFiles.lock(root).close() }
        }
        for _ in 0..<200 {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/true")
            try await withCheckedThrowingContinuation { (exit: CheckedContinuation<Void, any Error>) in
                process.terminationHandler = { _ in exit.resume() }
                do { try process.run() } catch { exit.resume(throwing: error) }
            }
        }
        relocking.cancel()
        try await relocking.value
    }

    @Test func runnerStorageKeepsTheChosenDiskAndRejectsAMissingMount() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = RunnerDisk(mount: root.appending(path: "External Disk"), uuid: UUID().uuidString)
        var requested: RunnerDisk?
        let setup = ThisMacSetup(install: { selected in
            requested = selected
            _ = try await selected?.prepare()
        }, hasHost: { false })
        setup.selectedDisk = disk
        setup.start()
        try await waitUntil { if case .failed = setup.phase { return true }; return false }
        #expect(requested == disk)
        #expect(!FileManager.default.fileExists(atPath: disk.directory.path))

        for destination in [nil, disk.directory] {
            let host = HostInstallation(homeDirectory: root.appending(path: UUID().uuidString))
            let storage = try host.initializeStorage(at: destination)
            let expected = (destination ?? host.defaultStorageDirectory).resolvingSymlinksInPath()
            let image = try VMStorage.createImageDirectory(at: nil, storage: storage.directory)
            #expect(image.deletingLastPathComponent().path == expected.path)
            #expect(storage.compilationCacheDirectory.deletingLastPathComponent().resolvingSymlinksInPath().path == expected.path)
        }
        #expect(throws: HostSettingsError.self) { try VMStorage.createImageDirectory(at: nil, storage: nil) }
        let explicit = root.appending(path: "Separate VM")
        let created = try VMStorage.createImageDirectory(at: explicit.path, storage: nil)
        #expect(created.path == explicit.resolvingSymlinksInPath().path)
    }

    @Test func publicStorageSwitchesOnlyAfterVerifyingTheCopiedTemplate() async throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = root.appending(path: "Original", directoryHint: .isDirectory)
        let destination = root.appending(path: "New storage", directoryHint: .isDirectory)
        let record = root.appending(path: "settings.json")
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        let template = ["HardwareModel", "MachineID", "AuxiliaryStorage", "System.asif", "Cache.asif"]
        for name in template + [".xhr-transient-vm", "Session-7.json", "VM.lock"] {
            try Data(name.utf8).write(to: source.appending(path: name))
        }
        let storage = try VMStorage(initial: source, record: record)
        #expect(!files.fileExists(atPath: record.path))
        #expect(throws: (any Error).self) { try storage.request(root.path) }
        let alias = root.appending(path: "Template alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: source)
        #expect(throws: HostSettingsError.self) { try storage.request(alias.appending(path: "New").path) }
        let aliased = try VMStorage(initial: alias, record: root.appending(path: "alias.json"))
        #expect(throws: HostSettingsError.self) { try aliased.request(source.appending(path: "New").path) }
        try files.removeItem(at: alias)
        try files.createSymbolicLink(at: alias, withDestinationURL: root)
        #expect(aliased.directory == source.resolvingSymlinksInPath())
        try storage.setVMCount(2)
        try storage.request(destination.path)
        let resumed = try VMStorage(initial: source, record: record)
        #expect(resumed.directory.path == source.path)
        let interrupted = root.appending(path: "interrupted.json")
        await resumed.moveIfNeeded { (copy: URL, _: FileHandle) async throws in
            try files.copyItem(at: record, to: interrupted)
            #expect(resumed.directory.path == source.path)
            #expect(try files.contentsOfDirectory(atPath: copy.path).sorted() == (template + ["VM.lock"]).sorted())
            for name in template {
                #expect(try Data(contentsOf: copy.appending(path: name)) == Data(name.utf8))
            }
        }
        #expect(resumed.status(volumes: nil).error == nil)
        #expect(resumed.directory.path == destination.path)
        #expect(try Data(contentsOf: source.appending(path: "System.asif")) == Data("System.asif".utf8))
        let locked = root.appending(path: "locked.json")
        try files.copyItem(at: interrupted, to: locked)
        let maintenance = try VMFiles.lock(destination)
        let blocked = try VMStorage(initial: source, record: locked)
        await blocked.moveIfNeeded { _, _ in Issue.record("A locked template was replaced.") }
        #expect(blocked.directory.path == source.path)
        #expect(try Data(contentsOf: destination.appending(path: "System.asif")) == Data("System.asif".utf8))
        #expect(throws: HostSettingsError.self) { _ = try VMFiles.lock(destination) }
        try maintenance.close()
        let disposable = destination.appending(path: ".xhr-transient-vm")
        try files.createDirectory(at: disposable, withIntermediateDirectories: false)
        let recovery = try VMStorage(initial: source, record: interrupted)
        try Data("partial".utf8).write(to: destination.appending(path: "System.asif"), options: .atomic)
        await recovery.moveIfNeeded { (copy: URL, _: FileHandle) async throws in
            #expect(try Data(contentsOf: copy.appending(path: "System.asif")) == Data("System.asif".utf8))
        }
        #expect(recovery.directory.path == destination.path)
        #expect(!files.fileExists(atPath: disposable.path))
        try resumed.request(root.appending(path: "Failed").path)
        await resumed.moveIfNeeded { _, _ in throw HostSettingsError("Verification failed.") }
        let restarted = try VMStorage(initial: source, record: record)
        #expect(restarted.directory.path == destination.path)
        #expect(restarted.pending == nil && restarted.vmCount == 2)
        #expect(!files.fileExists(atPath: root.appending(path: "Failed").path))
        #expect(restarted.status(volumes: nil).error?.contains("Verification failed.") == true)
    }

    @Test func sidebarClearsTheWarningAndItsDescriptionWhenTheMacRecovers() async throws {
        _ = NSApplication.shared
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = managedMac(at: root)
        defer { await closeAuditLogs(settings) }
        settings.runnerScanError = "Could not read the folder."
        let sidebar = SidebarViewController(model: serviceWindow(settings))
        let window = NSWindow(contentViewController: sidebar)
        defer { window.contentViewController = nil }
        window.setContentSize(NSSize(width: 220, height: 400))
        sidebar.view.layoutSubtreeIfNeeded()
        let outline = try #require((sidebar.view as? NSScrollView)?.documentView as? NSOutlineView)
        let cell = try #require(outline.view(atColumn: 0, row: outline.numberOfRows - 1, makeIfNecessary: true) as? NSTableCellView)
        #expect(cell.toolTip == "Could not check GitHub runners.")
        #expect(cell.accessibilityLabel() == "\(HostPane.macName), Could not check GitHub runners.")

        settings.runnerScanError = nil
        try await waitUntil { cell.toolTip == nil }
        #expect(cell.accessibilityLabel() == HostPane.macName)
    }

    @Test func publicVMReportsReachBothSidebarsWithoutOfferingNativeSlots() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 7, fullName: "owner/Project", isPrivate: false, visibility: "public")
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        try GitHubHostConfiguration(repositories: [repository]).save(to: installation.hostRoot.appending(path: "github-host.json"))
        let host = managedMac(named: "Coordinator", at: root)
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        defer {
            await runner.management.shutDown()
            await host.management.shutDown()
            await host.managedMacs.shutDown()
        }
        let mac = try await pair(host.managedMacs, with: runner.management)
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil && runner.management.managementPort != nil }
        let hostEndpoint = try local(host.management.ports[shown.id])
        let nativeEndpoint = try local(runner.management.managementPort)
        let managed = client.macsManaged(by: shown.id)
        let model = ClientWindowModel(pairing: client, pane: .managedMac(mac.id))
        let pane = MacPaneModel(macs: managed, id: mac.id, relay: (client, shown.id), removed: {})
        host.storageDidBecomeAvailable(try installation.initializeStorage())
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 3)
        _ = await host.readRunnerSlots()
        var sampler = RunnerMetricSampler()
        host.publicVM = .init(repositoryID: 0, repository: nil, state: .waitingForJob,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: sampler.sample(), vmCount: 1,
                           slots: [.init(number: 1, state: .waitingForJob, guest: nil, error: nil)], hosted: true))
        host.runnerScanError = "Could not read runner services."
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(model.sidebarGroups.last?.rows.last?.title == mac.name)
        let hostRow = try #require(model.sidebarGroups.last?.rows.first { $0.title == shown.name })
        #expect(client.settings(of: shown.id)?.report?.publicVM?.availability == "1 of 1 ready")
        #expect(hostRow.status == RunnerStatus(
            symbol: "exclamationmark.triangle.fill", color: .systemRed, warning: "Could not check GitHub runners."
        ))
        #expect(model.sidebarGroups.dropLast().flatMap(\.rows).allSatisfy { $0.status == nil })
        host.runnerScanError = nil
        let restarted = ManagedMacsRelay().report(for: shown.id, on: host)
        _ = await runner.answer(.saveRunnerLabels(["old"]))
        await host.managedMacs.checkStatus(of: mac.id, at: nativeEndpoint)
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(pane.draft?.runnerLabels == "old")
        let native = try #require(pane.report)
        var slowPoll = host.managedMacsRelay.report(for: shown.id, on: host)
        let priorCapacity = await host.managedMacs.readRunnerSlots()
        slowPoll.runnerMacs = [try #require(slowPoll.runnerMacs.first)] + priorCapacity
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        model.pane = .settings(.runners)
        model.showRunners(slowPoll, on: shown.id)
        let live = try #require(model.inventory(for: shown.id))
        #expect(live.first?.publicVM?.availability == "1 of 1 ready")
        #expect(model.sidebarGroups.last?.rows.first { $0.title == shown.name }?.status == nil)
        #expect(live.last == priorCapacity.last)
        model.pane = .settings(.managedMac(mac.id))

        // The VM service uses only the outbound pairing. It never advertises a native runner.
        let (server, endpoint) = try await listener(key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) {
            request, reply, next in
            try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
        }
        defer { server.cancel() }
        for state in [RunnerServiceState.preparingVM, .waitingForJob, .startingJob, .running] {
            let details = PublicRunnerStatus.Details(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil, hostSample: sampler.sample())
            guard case .publicRunnerPlan = try await HostLink.send(.publicRunnerReport(repositoryID: repository.id, state: state, details: details, activity: []),
                to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) else {
                Issue.record("The coordinator did not accept the VM report.")
                return
            }
            await client.checkStatus(of: shown.id, at: hostEndpoint)
            #expect(model.sidebarGroups.compactMap(\.title) == ["Settings", "Repositories", "Runners"])
            #expect(managed.runnerStatus(of: mac.listed).publicVM?.state == state)
            #expect(model.inventory(for: shown.id)?.last?.publicVM?.availability == state.rawValue)
            #expect(model.sidebarGroups.last?.rows.last?.status == nil)
            #expect(model.shownPane == .settings(.managedMac(mac.id)))
            #expect(pane.publicVM?.repository == repository.fullName)
            #expect(pane.publicVM?.state == state)
            #expect(pane.report == nil && !pane.showsSave && !pane.canRemove)
            #expect(pane.removalCandidate == nil)
        }
        #expect(pane.publicVM?.details?.cpuCount == 6)
        sampler = RunnerMetricSampler()
        let first = sampler.sample()
        let latest = sampler.sample()
        let usage = try #require(CompilationCacheUsage(hits: 19, cacheableTasks: 21))
        var details = PublicRunnerStatus.Details(
            cpuCount: 6, memoryBytes: 12 * 1024 * 1024 * 1024, volumeFreeBytes: 50_000_000_000,
            guest: .init(macOS: "27.2.1", xcode: "27.3", iOSRuntimes: ["18.6 (22G86)", "27.3 (24C64)"], preflight: usage), hostSample: latest, isPaused: false
        )
        let poolReport = HostLinkRequest.publicRunnerReport(repositoryID: nil, state: .waitingForJob, details: details, activity: [first, latest])
        let plan = try await HostLink.send(poolReport, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
        guard case .publicRunnerPlan(let selection, change: nil) = plan else {
            Issue.record("The coordinator did not answer the public pool.")
            return
        }
        #expect(selection.repositories.isEmpty)
        let storage = try VMStorage(initial: runner.installation.hostRoot, record: root.appending(path: "vm.json"))
        details.storage = storage.status(volumes: [])
        details.vmCount = 1
        let update = HostLinkRequest.publicRunnerReport(
            repositoryID: repository.id, state: .running, details: details, activity: [first, latest]
        )
        guard case .publicRunnerPlan = try await HostLink.send(update, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) else {
            Issue.record("The coordinator did not accept public runner metrics.")
            return
        }
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(pane.publicVM?.details == details)
        #expect(pane.resourceHistory.samples == [latest])
        #expect(try await managed.readActivity(of: mac.id, after: first.clock) == [latest])
        let activity = Task { await pane.watchActivity() }
        defer { activity.cancel() }
        try await waitUntil { pane.resourceHistory.samples == [first, latest] }
        activity.cancel()
        await activity.value
        // The service polls its coordinator as it would during a real job. Only an acknowledged change updates the toggle.
        let controls = PublicRunnerControls(installation: runner.installation, storage: storage)
        let target = try #require(pane.publicVM?.target)
        let paired = try #require(host.managedMacs.settings(of: mac.id))
        let folder = RunnerDirectory(url: try runner.installation.runnersRoot().appending(path: "Previous"))
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try Data().write(to: folder.registrationFile)
        for known in [false, true] {
            let check = Task { try await paired.requestPublicChange(.checkNativeRunners([repository.id, 42, 43]), target: target) }
            defer { check.cancel() }
            try await waitUntil { paired.awaitingPublicChange }
            guard case .publicRunnerPlan(_, change: let change?) = try await HostLink.send(
                update, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString
            ) else {
                Issue.record("The coordinator did not request the native registration check.")
                return
            }
            if known {
                try folder.configureJobRunner(repositoryID: 42, labels: [])
                try folder.markUnregistering(from: 43)
            }
            await controls.apply(change)
            details.receipt = controls.receipt
            let result = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
            _ = try await HostLink.send(result, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
            if known { #expect(try await check.value.nativeRepositoryIDs == [42, 43]) }
            else { await #expect(throws: HostSettingsError.self) { try await check.value } }
            #expect(paired.publicVM?.details?.receipt?.nativeRepositoryIDs == nil)
        }
        let stale = PublicRunnerChange.Target(session: UUID(), repository: target.repository)
        await managed.setPublicPaused(true, target: stale, of: mac.id)
        #expect(pane.pauseError != nil)
        #expect(host.managedMacs.settings(of: mac.id)?.awaitingPublicChange == false)
        for paused in [true, false] {
            let task = Task { await managed.setPublicPaused(paused, target: target, of: mac.id) }
            defer { task.cancel() }
            try await waitUntil { host.managedMacs.settings(of: mac.id)?.awaitingPublicChange == true }
            let poll = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
            let reply = try await HostLink.send(poll, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
            guard case .publicRunnerPlan(_, change: let change?) = reply else {
                Issue.record("The public runner did not receive its change.")
                return
            }
            #expect(pane.isChangingPause)
            await controls.apply(change)
            #expect(PublicRunnerControls(installation: runner.installation).isPaused == paused)
            #expect(controls.reportedState(.waitingForJob) == (paused ? .paused : .waitingForJob))
            #expect(controls.reportedState(.startingJob) == (paused ? .finishing : .startingJob))
            if paused { #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() } }
            else { try controls.checkAdmission() }
            details.isPaused = controls.isPaused
            details.receipt = controls.receipt
            let report = HostLinkRequest.publicRunnerReport(
                repositoryID: repository.id, state: controls.reportedState(.running), details: details, activity: []
            )
            _ = try await HostLink.send(report, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
            await task.value
            #expect(pane.publicVM?.details?.isPaused == paused)
            #expect(pane.publicVM?.state == (paused ? .finishing : .running))
            #expect(!pane.isChangingPause && pane.pauseError == nil)
        }
        pane.setVMCount(2, target: target)
        try await waitUntil { host.managedMacs.settings(of: mac.id)?.awaitingPublicChange == true }
        let beforeCount = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
        guard case .publicRunnerPlan(_, change: let countChange?) = try await HostLink.send(
            beforeCount, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString
        ) else {
            Issue.record("Missing VM count request.")
            return
        }
        await controls.apply(countChange)
        details.vmCount = controls.vmCount
        details.receipt = controls.receipt
        details.slots = [
            .init(number: 1, state: .running, guest: details.guest, error: nil),
            .init(number: 2, state: .preparingVM, guest: nil, error: nil)
        ]
        let afterCount = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
        _ = try await HostLink.send(afterCount, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
        try await waitUntil { !pane.changingVMCount }
        #expect(pane.publicVM?.details?.vmCount == 2 && pane.vmCountError == nil)
        #expect(pane.publicVM?.details?.slots == details.slots)
        let newFolder = root.appending(path: "NewVM").path
        #expect(pane.showsSave && !pane.hasEdits)
        pane.editPublicStorage(newFolder, target: target)
        let reopened = MacPaneModel(macs: managed, id: mac.id, relay: (client, shown.id), removed: {})
        #expect(reopened.publicStoragePath == newFolder && reopened.canSave)
        #expect(pane.canSave)
        pane.revert()
        #expect(pane.publicStoragePath == runner.installation.hostRoot.path)
        pane.editPublicStorage(newFolder, target: target)
        pane.save()
        try await waitUntil { host.managedMacs.settings(of: mac.id)?.awaitingPublicChange == true }
        let poll = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .running, details: details, activity: [])
        guard case .publicRunnerPlan(_, change: let edit?) = try await HostLink.send(
            poll, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString
        ) else {
            Issue.record("Missing VM storage request.")
            return
        }
        await controls.apply(edit)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() }
        #expect(controls.reportedState(.running) == .finishing)
        details.receipt = controls.receipt
        details.storage = storage.status(volumes: [])
        details.repositories = [.init(id: repository.id, fullName: repository.fullName, error: "Approval missing")]
        let receipt = HostLinkRequest.publicRunnerReport(repositoryID: repository.id, state: .finishing, details: details, activity: [])
        _ = try await HostLink.send(receipt, to: endpoint, key: mac.pairing.coordinatorKey, identity: mac.id.uuidString)
        try await waitUntil { !pane.isSaving }
        #expect(pane.publicVM?.details?.storage?.pending?.path == newFolder)
        #expect(!pane.showsSave && !pane.canEditPublicStorage && !pane.hasEdits)
        let hostModel = serviceWindow(host)
        #expect(hostModel.sidebarGroups.last?.title == "Runners")
        #expect(hostModel.sidebarGroups.last?.rows.map(\.title) == ["All Runners", HostPane.macName, mac.name])
        #expect(host.managedMacs.nativeMacs.isEmpty)
        guard case .macs(let inventory) = try await client.clientReply(.macs(.listRunners), from: shown) else {
            Issue.record("The paired Mac could not read the VM inventory.")
            return
        }
        model.pane = .settings(.runners)
        // Clients that predate VM status use this field to decide whether native settings are editable.
        #expect(inventory.macs.first?.status != .online)
        #expect(pane.connection?.status == .online)
        model.showRunners(slowPoll, on: shown.id)
        #expect(model.inventory(for: shown.id)?.last?.publicVM == pane.publicVM)
        model.showRunners(inventory, on: shown.id)
        let status = try #require(inventory.runnerMacs.last)
        #expect(status.publicVM == pane.publicVM)
        #expect(status.slots.available == 0 && status.slots.workloads == nil)
        #expect(HostControl.Runners.summary(status).contains(repository.fullName))

        let settings = try #require(host.managedMacs.settings(of: mac.id))
        // A native save and slot read that finished late cannot undo the switch.
        settings.show(native)
        #expect(settings.publicVM == pane.publicVM)
        #expect(status.withNativeCapacity(from: priorCapacity) == status)
        let publicPane = try #require(model.panes?.repositories(.publicRunners))
        #expect(publicPane.publicRepositoryErrors[repository.id] == "Approval missing")
        settings.show(publicVM: pane.publicVM, expiresAfter: .zero)
        try await waitUntil { settings.publicVM?.state == .offline }
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(pane.publicVM?.state == .offline)
        #expect(publicPane.publicRepositoryErrors.isEmpty)
        #expect(model.sidebarGroups.last?.title == "Runners")
        #expect(model.inventory(for: shown.id)?.last?.publicVM?.availability == nil)
        #expect(model.sidebarGroups.last?.rows.last?.status == RunnerStatus(
            symbol: "questionmark.circle", color: .secondaryLabelColor, warning: "Not found on the local network"
        ))

        let unavailable = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { _, reply, _ in
            try await reply(.refused("Native service unavailable"))
        }
        defer { unavailable.task.cancel() }
        await host.managedMacs.checkStatus(of: mac.id, at: unavailable.endpoint)
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        #expect(pane.publicVM?.state == .offline)
        #expect(pane.connection?.status == .unreachable("Native service unavailable"))
        let unreachable = RunnerStatus(
            symbol: "exclamationmark.triangle.fill", color: .systemOrange, warning: "Native service unavailable"
        )
        #expect(model.sidebarGroups.last?.rows.last?.status == unreachable)
        #expect(hostModel.sidebarGroups.last?.rows.last?.status == unreachable)

        // A restarted coordinator has no service report until the first heartbeat or native read.
        managed.show(restarted)
        #expect(model.sidebarGroups.last?.rows.last?.title == mac.name)
        #expect(pane.report == nil && pane.publicVM == nil)

        _ = await runner.answer(.saveRunnerLabels(["new"]))
        await host.managedMacs.checkStatus(of: mac.id, at: nativeEndpoint)
        await client.checkStatus(of: shown.id, at: hostEndpoint)
        model.showRunners(inventory, on: shown.id)
        #expect(model.inventory(for: shown.id)?.last?.publicVM == nil)
        #expect(pane.draft?.runnerLabels == "new")
        #expect(!pane.hasEdits)
        #expect(model.sidebarGroups.map(\.title) == [nil, "Settings", "Repositories", "Runners"])
        #expect(model.sidebarGroups[1].rows.map(\.title) == ["General", "Environments"])
        #expect(model.sidebarGroups[2].rows.map(\.title) == ["Private", "Public"])
        #expect(model.sidebarGroups[3].rows.map(\.title) == ["All Runners", shown.name, mac.name])
        model.select(model.sidebarGroups[2].rows[1].pane)
        #expect(model.shownPane == .settings(.repositories(.publicRunners)))
        #expect(model.title == "Public Repositories")
        hostModel.select(hostModel.sidebarGroups[2].rows[0].pane)
        #expect(hostModel.pane == .settings(.repositories(.privateRunners)))
        #expect(hostModel.title == "Private Repositories")
        model.select(try #require(model.sidebarGroups.last?.rows.last?.pane))
        #expect(model.shownPane == .settings(.managedMac(mac.id)))
        #expect(pane.publicVM == nil && pane.report != nil && pane.showsSave)
        #expect(host.managedMacs.nativeMacs == [mac])
    }

    @Test func aClientReachesManagedRunnersThroughTheCoordinator() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Coordinator", at: root.appending(path: "Host"))
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        var restarts = 0
        runner.restartHost = { restarts += 1 }
        await runner.configureDefaultPool()
        await runner.refreshPoolStatus()
        runner.sampleResources()
        runner.sampleResources()
        await runner.refreshExternalVolumes()
        let mountedVolumes = try #require(runner.externalVolumes)
        var ownDefaults = HostJobOptions()
        ownDefaults.environment = [.init(name: "RUN_GROUP", value: "local")]
        try await runner.saveJobOptions(.init([.environment: ownDefaults.environment]))
        let managed = try await pair(host.managedMacs, with: runner.management)
        try await waitForObservation { runner.management.managementPort != nil }
        runner.jobStorage = .init(startedAt: .now, freeBytes: 0, volumeUUID: nil)
        await host.managedMacs.checkStatus(of: managed.id, at: try local(runner.management.managementPort))

        // The paired Mac pairs with the coordinator only, and lists its managed runner.
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await pair(client, with: host.management, access: .admin)
        try await waitForObservation { host.management.ports[shown.id] != nil }
        let endpoint = try local(host.management.ports[shown.id])
        // The runner list can arrive before the paired Mac has read the coordinator's settings.
        let window = ClientWindowModel(pairing: client, pane: .runners)
        window.showRunners(host.managedMacsRelay.report(for: shown.id, on: host), on: shown.id)
        let macs = client.macsManaged(by: shown.id)
        let sample = try #require(window.inventory(for: shown.id)?.last)
        #expect(sample.slots.workloads == runner.runnerSlots.workloads)
        #expect(window.sidebarGroups.last?.rows.last?.status == nil)
        window.pane = .runs
        #expect(window.inventory(for: shown.id)?.last == sample)

        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(macs.listedMacs == [managed.listed])
        #expect(macs.status(of: managed.id) == .online)
        #expect(window.sidebarGroups.last?.rows.last?.status?.warning?.contains("Job storage is low on space") == true)
        runner.jobStorage = nil
        #expect(runner.management.clients.isEmpty)

        let overview = OverviewModel(coordinator: .remote(client, shown), pane: .environments)
        let batchMode = HostJobOptions.Entry(name: "SWIFT_ENABLE_BATCH_MODE", value: "NO")
        let enabled = HostJobOptions.Entry(name: "TEST_RUNNER_LANGUAGE", value: "ja")
        let disabled = HostJobOptions.Entry(name: "EXTRA", value: "off", isEnabled: false)
        overview.swiftBatchCount = 10
        overview[jobOptions: .buildSettings] = [batchMode]
        overview[jobOptions: .environment] = [enabled, disabled]
        overview.save()
        try await waitForObservation { !overview.isSaving }
        #expect(overview.jobOptionsError == nil)
        #expect(host.jobOptions?.environment == [enabled, disabled])
        try await waitForObservation { runner.jobOptions == host.jobOptions?.enabledEntries }
        #expect(runner.jobOptions?.swiftBatchCount == 10)
        overview.swiftBatchCount = nil
        #expect(runner.jobOptions?.environment == [enabled])
        #expect(try runner.installation.parameters.read().options(managedBy: runner.management.coordinator?.id).buildSettings == [batchMode])
        overview[jobOptions: .environment] = []
        overview.revert()
        #expect(overview[jobOptions: .environment] == [enabled, disabled])
        #expect(overview.swiftBatchCount == 10)

        // The settings report carries only the latest sample. Opening Activity also retrieves the runner's history.
        let pane = MacPaneModel(macs: macs, id: managed.id, relay: (client, shown.id), removed: {})
        #expect(pane.report?.externalVolumes == mountedVolumes)
        let (requests, queue) = AsyncStream<VMSetupRequest>.makeStream()
        runner.vmSetup = VMSetupStatus()
        runner.vmSetupRequests = queue
        try await pane.prepareVM(.existing(directory: "/Volumes/VM/Runner"))
        #expect(pane.report?.vmSetup?.isRunning == true)
        #expect(host.vmSetup == nil)
        queue.finish()
        var iterator = requests.makeAsyncIterator()
        guard case .existing(let folder) = await iterator.next() else {
            Issue.record("Setup did not reach the selected Mac.")
            return
        }
        #expect(folder == "/Volumes/VM/Runner")
        runner.vmSetup = nil
        runner.vmSetupRequests = nil
        let activity = Task { await pane.watchActivity() }
        defer { activity.cancel() }
        try await waitUntil { pane.resourceHistory.samples == runner.resourceHistory.samples }
        let clock = try #require(runner.resourceHistory.samples.last?.clock)
        runner.sampleResources()
        runner.sampleResources()
        #expect(try await macs.readActivity(of: managed.id, after: clock) == Array(runner.resourceHistory.samples.suffix(2)))
        try await waitUntil { pane.resourceHistory.samples == runner.resourceHistory.samples }
        // It changes the Mac through the coordinator, with the checks of the Mac's own window.
        let settings = try #require(macs.settings(of: managed.id))
        #expect(settings.runnerDraft.pool.capacityInput == String(HostInstallation.defaultMaximumConcurrentJobs))
        settings.runnerDraft.pool.capacityInput = "-1"
        await macs.applyPoolConfiguration(of: managed.id)
        #expect(settings.runnerDraft.errors[.pool] == "Enter a whole number of zero or more for each job limit.")
        settings.runnerDraft.pool.capacityInput = "2"
        #expect(await macs.applyPoolConfiguration(of: managed.id))
        #expect(try runner.pool.configuration()?.maximumConcurrentJobs == 2)
        // The coordinator's own pane for the Mac shows the change as well.
        #expect(host.managedMacs.settings[managed.id]?.report?.poolStatus?.configuration.maximumConcurrentJobs == 2)
        settings.runnerDraft.storageDirectory = "Storage"
        await macs.saveStorageDirectory(of: managed.id)
        #expect(settings.runnerDraft.errors[.storage] == "Enter an absolute folder path.")
        await macs.setPaused(true, of: managed.id)
        #expect(settings.pauseError == nil)
        #expect(runner.isPaused)
        #expect(settings.report?.isPaused == true)
        guard case .macs(let inventory) = try await HostLink.send(.macs(.listRunners), to: endpoint,
            key: shown.pairing.symmetricKey, identity: shown.id.uuidString) else {
            Issue.record("The coordinator did not return its runners.")
            return
        }
        #expect(inventory.runnerMacs.map(\.name) == [shown.name, managed.name])
        #expect(inventory.macs.first?.hostID == managed.hostID)
        let pausedSlots = try #require(inventory.runnerMacs.last?.slots)
        #expect(pausedSlots.state == "paused" && pausedSlots.available == 0 && pausedSlots.limit == 2)
        #expect(pausedSlots.active == 0 && pausedSlots.waiting == 0)
        #expect(pausedSlots.workloads?.map(\.limit) == [2, 0, 0])
        await macs.restart(managed.id)
        #expect(settings.restartError == nil)
        try await waitUntil { restarts == 1 }

        // The coordinator pairs with a waiting Mac, and the person enters its code on the paired Mac.
        let other = HostManagement(store: MemorySecretStore(), name: "Other", advertises: false)
        let waiting = try await waitToPair(other)
        let sheet = AddMacModel(macs: macs)
        sheet.start()
        #expect(sheet.isLookingForMacs)
        try await waitUntil { host.managedMacs.isDiscovering }
        host.managedMacs.pairableMacsChanged([.init(id: "other", name: "Other", endpoint: waiting)])
        try await waitUntil { macs.waitingMacs == [WaitingMac(id: "other", name: "Other")] }
        sheet.pair()
        try await waitForObservation { macs.codeConfirmation != nil && other.pairingWindow?.request?.code != nil }
        #expect(macs.codeConfirmation?.code == other.pairingWindow?.request?.code)
        #expect(other.pairingWindow?.request?.requesterName == "Coordinator")
        // Only the paired Mac that started the pairing gets its code and confirms it.
        let anotherClient = UUID()
        let attempt = try #require(host.managedMacsRelay.report(for: shown.id, on: host).pairingAttempt)
        #expect(host.managedMacsRelay.report(for: anotherClient, on: host).codeConfirmation == nil)
        _ = await host.managedMacsRelay.answer(.confirmCode(attempt: attempt), from: anotherClient, on: host)
        #expect(host.managedMacs.codeConfirmation?.isConfirmed == false)
        let code = try #require(other.pairingWindow?.request?.code)
        #expect(!sheet.verify(code == "000000" ? "111111" : "000000"))
        #expect(host.managedMacs.codeConfirmation?.isConfirmed == false)
        #expect(sheet.verify(code))
        other.allowPairing()
        try await waitUntil { sheet.isChoosingMac }
        let added = try #require(macs.listedMacs.first { $0.name == "Other" })
        #expect(added.name == "Other")
        #expect(host.managedMacs.macs.map(\.id) == [managed.id, added.id])
        #expect(other.coordinator?.name == "Coordinator")
        sheet.stop()
        #expect(!sheet.isLookingForMacs)

        // Removing a Mac on the paired Mac ends its pairing with the coordinator.
        try await waitForObservation { other.managementPort != nil }
        await host.managedMacs.checkStatus(of: added.id, at: try local(other.managementPort))
        await macs.remove(added.id)
        #expect(macs.paneMessage == nil)
        #expect(macs.listedMacs == [managed.listed])
        #expect(host.managedMacs.macs.map(\.id) == [managed.id])
        try await waitUntil { other.coordinator == nil }

        // A Mac that the coordinator cannot reach appears that way, with the time the coordinator last read it.
        await client.checkStatus(of: shown.id, at: endpoint)
        let readAt = try #require(settings.readAt)
        await runner.management.shutDown()
        // The failed read leaves the graph and settings visible with the connection error.
        try await waitUntil { pane.activityError != nil }
        #expect(pane.resourceHistory.samples == runner.resourceHistory.samples)
        activity.cancel()
        await macs.refresh(managed.id)
        guard case .unreachable = macs.status(of: managed.id) else {
            Issue.record("Missing runner connection failure")
            return
        }
        #expect(pane.report != nil && !pane.canSave)
        #expect(settings.readAt == readAt)

        // The runner keeps the last defaults offline and receives edits before taking another forwarded build.
        var changed = try #require(host.jobOptions)
        changed.environment = []
        overview[jobOptions: .environment] = []
        overview.save()
        try await waitUntil { !overview.isSaving }
        #expect(!overview.hasEdits)
        #expect(host.jobOptions == changed)
        #expect(try runner.installation.parameters.read().options(managedBy: runner.management.coordinator?.id).environment == [enabled])
        runner.management.start()
        try await waitForObservation { runner.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: managed.id, at: try local(runner.management.managementPort))
        #expect(try runner.installation.parameters.read().options(managedBy: runner.management.coordinator?.id) == changed.enabledEntries)
        await runner.management.stopManagement()
        #expect(try runner.installation.parameters.read().options(managedBy: runner.management.coordinator?.id) == ownDefaults)
        await runner.management.shutDown()

        await host.management.shutDown()
        await host.managedMacsRelay.shutDown()
        await host.managedMacs.shutDown()
        await other.shutDown()
        await client.shutDown()
    }

    /// Stands in for `xcode-runner` on a runner: prints how the runner ran it and leaves a log and a result bundle. `test`
    /// runs until the runner stops it.
    private func operationTool(at root: URL) throws -> URL {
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

    /// Runs Git and suspends until it exits. Every test of this suite runs on the main actor, so blocking it for a
    /// process holds up the replies that the other tests wait for.
    private func git(_ arguments: String..., in directory: URL) async throws {
        let git = Process()
        git.executableURL = URL(filePath: "/usr/bin/git")
        git.arguments = ["-C", directory.path(percentEncoded: false), "-c", "user.name=Test", "-c", "user.email=test@example.com"] + arguments
        git.standardOutput = FileHandle.nullDevice
        // A cancelled test waits for Git too: reading the status of a process that is still running raises an exception.
        try await withCheckedThrowingContinuation { (exit: CheckedContinuation<Void, any Error>) in
            git.terminationHandler = { _ in exit.resume() }
            do { try git.run() } catch { exit.resume(throwing: error) }
        }
        #expect(git.terminationStatus == 0)
    }

    /// A coordinator that a paired Mac paired with, and a checkout on the paired Mac with a file for each state that Git
    /// knows.
    private func hostAndCheckout(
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

    private func makeCheckout(at root: URL, githubRepository: GitHubRepository? = nil) async throws -> URL {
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
    private func remoteFolders(in storage: HostInstallation.Storage) -> [String] {
        [storage.workDirectory, storage.buildDirectory].flatMap {
            (try? FileManager.default.contentsOfDirectory(atPath: $0.appending(path: "Remote").path(percentEncoded: false))) ?? []
        }
    }


    @Test func archivePreparationRequiresARepositoryAndEndsWhenTheSheetCloses() async throws {
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        defer { await pairing.shutDown() }
        let archive = ArchiveModel(coordinator: .remote(pairing, shown))
        archive.refresh()
        archive.stop()
        #expect(!archive.fetching)
        archive.repository = 1
        #expect(archive.fetching)
        archive.stop()
        #expect(!archive.fetching)
        #expect(archive.repository == nil)
    }

    @Test func runtimeProgressEndsOnCancellationAndWhenTheRunnerOmitsTheCatalog() async throws {
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, _ in
            guard case .simulatorRuntimes(.list, _) = request else { return try await reply(.refused("No settings")) }
            let report = RuntimeInventory(mac: "Coordinator", xcode: "26", developerDirectory: "/Xcode", installed: [], installations: [])
            try await reply(.simulatorRuntimes(.list(report)))
        }
        defer { server.task.cancel(); await pairing.shutDown() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let model = SimulatorRuntimesModel(pane: MacPaneModel(macs: pairing, id: shown.id, removed: {}))
        defer { model.stop() }
        model.refresh()
        #expect(model.isLoading)
        model.stop()
        #expect(!model.isLoading)
        model.refresh()
        try await waitUntil { model.inventory != nil }
        #expect(!model.isLoading)
        model.showsDownloads = true
        #expect(model.isLoading)
        try await waitUntil { model.inventory?.catalogError != nil }
        #expect(!model.isLoading)
    }

    @Test func returningToRepositoryEntriesRestartsACancelledReadAndLeavesASaveAlone() async throws {
        let shown = PairedMac(pairing: HostPairing(id: UUID(), name: "Coordinator", key: Data(count: 32)), hostID: UUID())
        let pairing = try pairedClient(host: shown)
        let repository = GitHubRepository(id: 1, fullName: "owner/App", isPrivate: true, visibility: "private")
        let requests = Mutex((lists: 0, saving: false, held: true))
        let server = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, _ in
            guard case .repositoryEntries(let edit) = request else { return try await reply(.refused("No settings")) }
            let value: String
            switch edit.action {
            case .list:
                let first = requests.withLock { $0.lists += 1; return $0.lists == 1 }
                if first { try await waitUntil { requests.withLock { !$0.held } } }
                value = "listed"
            case .set(_, let saved, _):
                requests.withLock { $0.saving = true }
                try await waitUntil { requests.withLock { !$0.held } }
                value = saved
            default: throw HostLinkError.unexpectedReply
            }
            try await reply(.repositoryEntries([.init(name: "REGION", value: value)]))
        }
        defer { server.task.cancel(); await pairing.shutDown() }
        await pairing.checkStatus(of: shown.id, at: server.endpoint)
        let model = OverviewModel(coordinator: .remote(pairing, shown), pane: .environments)
        let environment = RepositoryEnvironmentModel(repository: repository, login: "owner")
        environment.section = .entries
        environment.kind = .variable
        environment.update(using: model)
        let entries = try #require(environment.entries)
        try await waitUntil { requests.withLock { $0.lists == 1 } }
        #expect(entries.isLoading)
        environment.stop()
        #expect(!entries.isLoading)
        environment.update(using: model)
        #expect(entries.isLoading)
        requests.withLock { $0.held = false }
        try await waitUntil { entries.loaded }
        #expect(!entries.isLoading)
        #expect(entries.entries.first?.value == "listed")
        #expect(entries.canEditEntries)
        environment.stop()
        #expect(!entries.canEditEntries)
        environment.update(using: model)
        #expect(!entries.canEditEntries && !entries.isLoading)
        try await waitUntil { entries.canEditEntries }

        requests.withLock { $0.held = true }
        let save = Task { try await entries.change(.set("REGION", "saved", replacing: true), using: model) }
        try await waitUntil { requests.withLock { $0.saving } }
        environment.stop()
        environment.update(using: model)
        requests.withLock { $0.held = false }
        try await save.value
        #expect(entries.entries.first?.value == "saved")
        #expect(requests.withLock { $0.lists == 3 })

        // An editor opened before the list stopped can still send its save.
        environment.stop()
        try await entries.change(.set("REGION", "updated", replacing: true), using: model)
        #expect(entries.entries.first?.value == "updated")
    }

    @Test func unresolvedCoordinatorPairingCannotSaveAReleaseKeyLocally() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pairings = MemorySecretStore()
        try pairings.write(Data("unreadable".utf8))
        let host = managedMac(store: pairings, at: root)
        defer { await closeAuditLogs(host) }
        let store = MemorySecretStore()
        host.releaseKeys = ReleaseKeychain(store: store)
        let request = ReleaseKeyRequest.add(name: "Notary", material: .notarization(
            keyID: "TESTKEY", issuerID: UUID(), pem: Data(P256.Signing.PrivateKey().pemRepresentation.utf8)
        ))
        await #expect(throws: DecodingError.self) { try await CoordinatorSource.local(host).releaseKeys(request) }
        #expect(store.writeCount == 0)
    }

    @Test func signingAuditRetainsNotarizationAfterReceiptFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let signing = ReleaseSigning(repository: 101, runner: 24, publicVM: false)
        let audit = SigningAudit(signing, on: host, mac: host.management.hostID, paired: false)
        let notary = UUID()
        audit.allowed(key: UUID())
        audit.progress(.identity("certificate"))
        audit.progress(.signed)
        audit.progress(.notarization(notary, accepted: true))
        audit.record("product")
        audit.stage = "receipt"
        audit.failed(NWError.posix(.ECONNRESET))
        guard case .audit(let page) = await host.answerAudit(.list(.init(category: "signing"))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(Set(page.events.map(\.operationID)).count == 1)
        #expect(AuditTrace(events: page.events.dropFirst().reversed(), gaps: []).summary.outcome == "pending")
        #expect(AuditTrace(events: page.events.reversed(), gaps: []).summary.outcome == "unknown")
        let receipt = try #require(page.events.first)
        #expect(receipt.event == "signing.receipt" && receipt.outcome == "unknown")
        #expect(receipt.details["notarizationID"] == notary.uuidString && receipt.details["submissionID"] == nil)
        #expect(receipt.details["certificateSHA1"] == "certificate")
        #expect(page.events.contains { $0.event == "signing.notarize" && $0.outcome == "succeeded" })
        let failure = SigningAudit(signing, on: host, mac: host.management.hostID, paired: false)
        failure.stage = "input"
        failure.failed(HostLinkError.unreachable("private-path"))
        guard case .audit(let failures) = await host.answerAudit(.list(.init(event: "signing.input"))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(failures.events.first?.reason == "connectionLost")
        #expect(!String(decoding: try JSONEncoder().encode(failures), as: UTF8.self).contains("private-path"))
    }

    @Test func restoringReleaseKeysRequiresFreshClientApproval() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, _, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        defer { await host.management.shutDown() }
        let cloud = MemoryReleaseCloud()
        let previous = ReleaseKeychain(store: MemorySecretStore(), cloud: cloud)
        let report = try await previous.configureCloud(.enable, coordinator: "Old") { nil }
        let recovery = try #require(report.sync)
        host.releaseKeys = ReleaseKeychain(store: MemorySecretStore(), cloud: cloud)
        try host.management.setAdmin(true, for: shown.id)
        _ = try await host.manageReleaseKeys(.list, from: shown.id)
        let unavailable = MemorySecretStore()
        unavailable.failWrites(with: CocoaError(.fileWriteNoPermission))
        host.releaseKeys = ReleaseKeychain(store: unavailable, cloud: cloud)
        await #expect(throws: CocoaError.self) { try await host.configureReleaseCloud(.restore(recovery)) }
        _ = try await host.manageReleaseKeys(.list, from: shown.id)
        host.releaseKeys = ReleaseKeychain(store: MemorySecretStore(), cloud: cloud)
        _ = try await host.configureReleaseCloud(.restore(recovery))
        await #expect(throws: HostSettingsError.self) { try await host.manageReleaseKeys(.list, from: shown.id) }
        try host.management.setAdmin(true, for: shown.id)
        let current = try await host.manageReleaseKeys(.list, from: shown.id)
        #expect(current.sync?.id == recovery.id)
        guard case .audit(let page) = await host.answerAudit(.list(.init(category: "keys")), from: shown.id) else {
            throw HostLinkError.unexpectedReply
        }
        let failed = try #require(page.events.first { $0.event == "keys.restore" && $0.outcome == "failed" })
        let steps = page.events.filter { $0.operationID == failed.operationID }
        #expect(steps.contains { $0.event == "keys.cloudRollback" && $0.outcome == "succeeded" })
        #expect(steps.contains { $0.event == "keys.approvalRollback" && $0.outcome == "succeeded" })
        #expect(steps.contains { $0.event == "keys.revokeAdministrator" && $0.details["clientID"] == shown.id.uuidString })
        #expect(page.events.contains { $0.event == "keys.restore" && $0.outcome == "succeeded" })
    }

    @Test func adminPairingCanDelegateAccessUntilRevoked() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, developer, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.releaseKeys = ReleaseKeychain(store: MemorySecretStore())
        let laptop = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let admin = try await pair(laptop, with: host.management, access: .admin)
        defer { await laptop.shutDown(); await host.management.shutDown() }
        try await waitForObservation { host.management.ports[admin.id] != nil }
        await laptop.checkStatus(of: admin.id, at: try local(host.management.ports[admin.id]))
        let source = CoordinatorSource.remote(laptop, admin)
        let owner = CoordinatorSource.local(host)
        let initial = try await source.access(.list)
        #expect(initial.access == .admin)
        #expect(initial.macs.first { $0.id == developer.id }?.access == .developer)
        let other = try pairedClient(host: developer)
        defer { await other.shutDown() }
        await other.checkStatus(of: developer.id, at: endpoint)
        let second = CoordinatorSource.remote(other, developer)
        #expect(source.canAdminister && !second.canAdminister)
        let overview = OverviewModel(coordinator: second, pane: .environments)
        overview.updateEnvironment(visible: true)
        #expect(second.accessReport?.access == .developer)
        #expect(!overview.keychain.canEdit)
        await #expect(throws: HostSettingsError.self) {
            try await other.clientReply(.settings(.saveRunnerLabels(["unauthorized"])), from: developer)
        }
        let target = UUID()
        await #expect(throws: HostSettingsError.self) {
            try await other.clientReply(.macs(.restart(mac: target)), from: developer)
        }
        await #expect(throws: (any Error).self) { try await second.access(.set(developer.id, .admin)) }
        await #expect(throws: (any Error).self) { try await second.access(.set(admin.id, .developer)) }
        await #expect(throws: (any Error).self) { try await second.releaseKeys(.list) }
        _ = try await source.access(.set(developer.id, .admin))
        #expect(owner.accessReport?.macs.first { $0.id == developer.id }?.access == .admin)
        await other.checkStatus(of: developer.id, at: endpoint)
        overview.updateEnvironment(visible: true)
        try await waitUntil { overview.keychain.canEdit }
        _ = try await second.releaseKeys(.list)
        overview.keychain.editor = ReleaseKeyEditorDraft()
        _ = try await source.access(.set(developer.id, .developer))
        #expect(owner.accessReport?.macs.first { $0.id == developer.id }?.access == .developer)
        await other.checkStatus(of: developer.id, at: endpoint)
        overview.updateEnvironment(visible: true)
        #expect(!overview.keychain.canEdit && overview.keychain.editor == nil)
        #expect(second.accessReport?.access == .developer)
        await #expect(throws: (any Error).self) { try await second.releaseKeys(.list) }
        guard case .audit(let page) = await host.answerAudit(.list(.init(category: "keys")), from: admin.id) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(page.events.contains { $0.event == "keys.grantAdministrator" && $0.actor == admin.id.uuidString && $0.details["clientID"] == developer.id.uuidString })
        guard case .audit(let changes) = await host.answerAudit(.list(.init(category: "configuration")), from: admin.id) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(changes.events.contains { $0.event == "configuration.restartRequested" && $0.mac == target.uuidString && $0.outcome == "refused" })
        #expect(changes.events.contains { $0.event == "configuration.labels" && $0.actor == developer.id.uuidString
            && $0.outcome == "refused" && $0.reason == "adminRequired" })
    }

    @Test func clientRegistersAReleaseKeyWithoutReceivingPrivateMaterial() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        let store = MemorySecretStore()
        host.releaseKeys = ReleaseKeychain(store: store)
        let pairing = try pairedClient(host: shown)
        defer { await pairing.shutDown(); await host.management.shutDown() }
        await pairing.checkStatus(of: shown.id, at: endpoint)
        let model = OverviewModel(coordinator: .remote(pairing, shown), pane: .environments)
        let key = P256.Signing.PrivateKey()
        var draft = ReleaseKeyEditorDraft()
        draft.source = .notarization
        draft.name = "Release"
        draft.keyID = "TESTKEY"
        draft.issuer = UUID().uuidString
        draft.apiKey = Data(key.pemRepresentation.utf8)
        await #expect(throws: (any Error).self) { try await model.keychain.save(draft.request(), using: model) }
        #expect(store.writeCount == 0)
        try host.management.setAdmin(true, for: shown.id)
        let different = HostPairing(id: shown.id, name: shown.name, key: Data(repeating: 9, count: 32))
        #expect(!host.management.isAdmin(different))
        try await model.keychain.save(draft.request(), using: model)
        let reply = try await model.coordinator.releaseKeys(.list)
        let entry = try #require(reply.keys.first)
        #expect(model.selectedEnvironment == .releaseKey(entry.id))
        #expect(model.environmentTitle == "Release")
        #expect(entry.repositories.isEmpty)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let json = String(decoding: try encoder.encode(reply), as: UTF8.self)
        #expect(!json.contains(key.rawRepresentation.base64EncodedString()))
        #expect(!json.contains(Data(key.pemRepresentation.utf8).base64EncodedString()))
        #expect(store.writeCount == 1)
        await #expect(throws: HostSettingsError.self) {
            try await host.manageReleaseKeys(.remove(id: entry.id, revision: entry.revision), from: UUID())
        }
        let local = try await CoordinatorSource.local(host).releaseKeys(.list)
        #expect(local.keys == reply.keys)
        model.keychain.change(.remove(id: entry.id, revision: UUID()), using: model)
        try await waitUntil { model.keychain.changeError != nil }
        let coordinator = CoordinatorSource.local(host)
        _ = try await coordinator.releaseKeys(.edit(id: entry.id, revision: entry.revision, name: "Updated", replacement: nil))
        model.keychain.update(model.coordinator, visible: true, refresh: true)
        try await waitUntil { model.environmentTitle == "Updated" }
        guard case .audit(let page) = await host.answerAudit(.list(.init(category: "keys")), from: shown.id) else {
            throw HostLinkError.unexpectedReply
        }
        let added = try #require(page.events.first { $0.event == "keys.add" && $0.outcome == "succeeded" })
        #expect(added.actor == shown.id.uuidString && added.details["keyID"] == entry.id.uuidString)
        #expect(page.events.contains { $0.event == "keys.add" && $0.outcome == "refused" })
        let history = String(decoding: try encoder.encode(page), as: UTF8.self)
        #expect(!history.contains("TESTKEY") && !history.contains(key.pemRepresentation))
        #expect(!history.contains(Data(key.pemRepresentation.utf8).base64EncodedString()))
        try host.management.setAdmin(false, for: shown.id)
        guard case .audit(let hidden) = await host.answerAudit(.list(.init(operationID: added.operationID)), from: shown.id) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(hidden.events.isEmpty)
        await host.audit.flush()
        await #expect(throws: (any Error).self) { try await model.coordinator.releaseKeys(.list) }
        await #expect(throws: (any Error).self) { try await model.coordinator.releaseKeys(.identities) }
        #expect(model.keychain.changeError != nil)
    }

    @Test func repositoryEnvironmentStaysOnTheCoordinatorUntilAnOptedInRun() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 101, fullName: "Owner/Project", isPrivate: true, visibility: "private")
        let record = #"{"id":101,"full_name":"Owner/Project","owner":{"id":42},"private":true,"visibility":"private"}"#
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: "{\"repositories\":[\(record)]}"),
            .init(path: "/user", body: #"{"id":1,"login":"RenamedOwner"}"#),
            .init(path: "/user", body: #"{"id":1,"login":"RenamedOwner"}"#),
            .init(path: "/repositories/101", body: #"{"default_branch":"develop"}"#),
            .init(path: "/repositories/101", body: #"{"default_branch":"develop"}"#),
            .init(path: "/repositories/101", body: record),
            .init(path: "/repositories/101", body: record),
            .init(path: "/repositories/101", body: record),
            .init(path: "/repositories/101", body: #"{"id":101,"full_name":"Owner/Project","private":false,"visibility":"public"}"#),
        ])
        let client = await transport.client
        let credentials = MemorySecretStore()
        try credentials.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "Owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let store = MemorySecretStore()
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(
            at: root, githubRepository: repository, github: { installation in
                GitHubHostSettings(detectEnvironment: { _ in .init(labels: []) }, installation: installation,
                    pool: HostExecutionPool(directory: installation.poolDirectory), client: client,
                    authentication: GitHubAuthentication(clientID: "app", client: client, store: credentials))
            }, repositoryStore: { id in
                #expect(id == repository.id)
                return store
            })
        defer { await closeAuditLogs(host) }
        await host.github.restore()
        host.releaseKeys = ReleaseKeychain(store: MemorySecretStore(), localStore: MemorySecretStore())
        let connected = try await host.manageReleaseKeys(.connectedAccount)
        #expect(connected.account?.login == "RenamedOwner" && connected.account?.id == 1)
        let info = try await host.manageReleaseKeys(.workflowBranch(repository, includeAccount: true))
        #expect(info.account?.login == "RenamedOwner" && info.account?.id == 1)
        #expect(info.workflowBranch == "develop")
        let staleGrant = KeyGrant(.test, repository: repository)
        let branchFailure = await #expect(throws: HostSettingsError.self) {
            try await host.manageReleaseKeys(.grant(UUID(), UUID(), staleGrant, login: "Owner"))
        }
        #expect(branchFailure?.message == "The default branch is develop. Reload this permission and try again.")
        let worker = managedMac(named: "Runner", at: root.appending(path: "Runner"), operationTool: try operationTool(at: root))
        defer { await closeAuditLogs(worker) }
        let workerStorage = try worker.installation.initializeStorage()
        worker.storageDidBecomeAvailable(workerStorage)
        // This fixture has no advertised package or compiler service.
        worker.operations.sharedCompilerCache = nil
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))

        host.management.start()
        let granted = try #require(worker.management.grantedHost)
        try await waitForObservation { host.management.ports[granted.id] != nil }
        try host.management.setAdmin(true, for: granted.id)
        let grantEndpoint = try local(host.management.ports[granted.id])

        func edit(_ kind: RepositoryKeyKind, _ action: RepositoryEnvironmentRequest.Action) async throws -> [RepositoryEntry] {
            let reply = try await HostLink.send(.repositoryEntries(.init(repository: repository, kind: kind, action: action)),
                to: grantEndpoint, key: granted.pairing.symmetricKey, identity: granted.id.uuidString)
            if case .refused(let reason) = reply { throw HostSettingsError(reason) }
            guard case .repositoryEntries(let entries) = reply else { throw HostLinkError.unexpectedReply }
            return entries
        }
        let initial = try await edit(.secret, .set("api_key", "old", replacing: false))
        #expect(initial.first?.name == "API_KEY")
        #expect(initial.first?.value == nil)
        let updated = try await edit(.secret, .set("API_KEY", "test-marker-451", replacing: true))
        #expect(updated.first?.value == nil)
        let request = try HostControl.Secrets.request(for: "owner/project", in: host.github.report)
        let listed = try await host.repositoryEntries(request)
        #expect(listed.map(\.name) == ["API_KEY"])
        #expect(listed.first?.value == nil)
        #expect(throws: HostSettingsError.self) {
            _ = try HostControl.Secrets.request(for: "other/Project", in: host.github.report)
        }
        let variables = try await edit(.variable, .set("REGION", "test-region", replacing: false))
        #expect(variables.first?.value == "test-region")
        let closed = serviceWindow(host)
        let closedPanes = try #require(closed.panes)
        closedPanes.environments.selectedEnvironment = .repository(repository.id)
        closed.start()
        closed.pane = .settings(.environments)
        closed.stop()

        let window = serviceWindow(host, pane: .environments)
        let environments = try #require(window.panes?.environments)
        environments.selectedEnvironment = .repository(repository.id)
        window.start()
        try await waitUntil { environments.repositoryEnvironment != nil }
        #expect(closedPanes.environments.repositoryEnvironment == nil)
        #expect(window.title == repository.fullName)
        let detail = try #require(environments.repositoryEnvironment)
        #expect(detail.section == .distribution)
        #expect(detail.entries == nil)
        let chosen = UUID()
        detail.preferredKey = chosen
        #expect(detail.takePreferredKey() == chosen)
        #expect(detail.takePreferredKey() == nil)
        detail.section = .entries
        try await waitUntil { detail.entries?.loaded == true }
        detail.kind = .variable
        try await waitUntil { detail.entries?.entries.first?.value == "test-region" }
        detail.entries?.selection = "REGION"
        _ = try await edit(.variable, .set("REGION", "changed", replacing: true))
        window.refresh()
        try await waitUntil { detail.entries?.entries.first?.value == "changed" }
        _ = try await edit(.variable, .set("REGION", "test-region", replacing: true))
        window.becameActive()
        try await waitUntil { detail.entries?.entries.first?.value == "test-region" }
        window.pane = .settings(.general)
        window.pane = .settings(.environments)
        #expect(window.panes?.environments.selectedEnvironment == .repository(repository.id))
        #expect(window.panes?.environments.repositoryEnvironment?.entries?.selection == "REGION")
        window.stop()
        await #expect(throws: HostSettingsError.self) { try await edit(.variable, .set("API_KEY", "shadow", replacing: false)) }

        let checkout = try await Checkout.containing(directory.appending(path: "App/Empty"))
        func run(_ name: RepositoryEnvironmentSelection?) async throws -> String {
            let log = Output()
            let output = root.appending(path: UUID().uuidString)
            _ = try await RemoteOperationClient.run(
                ["build", "--scheme=App"], in: checkout, host: granted, outputDirectory: output, repositoryEnvironment: name,
                endpoint: { _ in grantEndpoint }
            ) { log.append($0) }
            #expect(FileManager.default.fileExists(atPath: output.appending(path: "Job/Results.xcresult").path) == (name == nil))
            return log.text
        }
        await #expect(throws: RemoteOperationFailure.self) { try await run(.init(commandLine: "other/Project")) }
        let command = RemoteOperation(repository: checkout.repository, name: checkout.name, directory: checkout.directory,
                                      command: .xcode(.init(.build)), githubRepository: checkout.githubRepository,
                                      repositoryEnvironment: .init(commandLine: "owner/project"))
        #expect(try host.preparingEnvironment(command).repositoryEnvironment?.id == repository.id)
        let stale = GitHubRepository(id: 202, fullName: repository.fullName, isPrivate: true, visibility: "private")
        let plan = try JSONDecoder().decode(RunPlan.self, from: JSONEncoder().encode(RunPlan(repositoryEnvironment: .init(stale))))
        do {
            _ = try await run(plan.repositoryEnvironment)
            Issue.record("The previous repository’s name was reused.")
        } catch {
            #expect(error.localizedDescription.contains("selection changed"))
        }
        for (selection, expected) in [(RepositoryEnvironmentSelection(repository), storage), (.init(commandLine: "owner/project"), workerStorage)] {
            let text = try await run(selection)
            #expect(text.contains("runner storage: \(expected.directory.path(percentEncoded: false))"))
            #expect(text.contains("test-region ***"))
            #expect(!text.contains("test-marker-451"))
        }
        let ordinary = try await run(nil)
        #expect(!ordinary.contains("test-region"))
        #expect(await host.operations.history.report().runs.first?.id.client == granted.id)
        _ = try await edit(.secret, .set("API_KEY", "first-id ", replacing: true))
        _ = try await edit(.secret, .set("OTHER_KEY", "last-id", replacing: false))
        _ = try await edit(.variable, .set("RUNNER_LABEL", "xcode-runnerkit-checks", replacing: false))
        _ = try await edit(.variable, .set("SIMULATOR_LABEL", "xcode-runnerkit-simulator", replacing: false))
        try Data("""
        on: workflow_dispatch
        jobs:
          skipped:
            if: false
            runs-on: ${{ vars.SIMULATOR_LABEL }}
            steps:
              - run: exit 1
          check:
            runs-on: ${{ vars['RUNNER_LABEL'] }}
            steps:
              - run: echo check
        """.utf8).write(to: directory.appending(path: "ci.yml"))
        for mac in [host, worker] {
            try await mac.pool.configureHosted(.init(maximumConcurrentJobs: 0, macOSJobs: 1, checkJobs: 1))
            let engine = mac.installation.hostRoot.appending(path: "WorkflowEngine/act-0.2.98-xrk9/xrk-act")
            try FileManager.default.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("""
            #!/usr/bin/python3
            import os, sys, json
            with open(sys.argv[sys.argv.index('--eventpath') + 1]) as file:
                repository = json.load(file)['repository']
            assert repository['id'] == 101 and repository['owner']['id'] == 42 and repository['private'] is True
            with open(sys.argv[sys.argv.index('--var-file') + 1]) as file:
                assert json.load(file)['RUNNER_LABEL'] == 'xcode-runnerkit-checks'
            assert 'API_KEY' not in os.environ and 'first-id ' not in sys.argv
            source = sys.argv[sys.argv.index('--secret-file') + 1]
            if 'XCODE_RUNNER_PLAN' in os.environ:
                assert source == '/dev/null'
                sys.exit(0)
            assert 'XCODE_RUNNER_PRIVATE_WORKFLOW=1' in sys.argv
            with open(source) as file:
                secrets = json.load(file)
            for key in ('API_KEY', 'OTHER_KEY'):
                value = secrets[key]
                print(json.dumps({'jobID': value, 'job': value, 'jobResult': 'success', 'msg': value}))
            """.utf8).write(to: engine)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        }
        let workflowCheckout = try await Checkout.containing(directory)
        let report = Output()
        let code = try await RemoteOperationClient.run(
            ["workflow", "ci.yml", "workflow_dispatch", "", "json"], in: workflowCheckout, host: shown,
            outputDirectory: root.appending(path: "Workflow"), repositoryEnvironment: .init(repository),
            endpoint: { _ in endpoint }, output: { report.append($0) })
        #expect(code == 0)
        let summary = try JSONDecoder().decode(WorkflowSummary.self, from: Data(report.text.utf8))
        #expect(summary.runner == "Runner")
        #expect(summary.jobs.map(\.name) == ["***", "***"])
        let log = try String(contentsOfFile: #require(summary.log), encoding: .utf8)
        #expect(!log.contains("first-id") && !log.contains("last-id"))
        _ = try await edit(.secret, .remove("OTHER_KEY"))
        _ = try await edit(.variable, .remove("RUNNER_LABEL"))
        _ = try await edit(.variable, .remove("SIMULATOR_LABEL"))
        do {
            _ = try await run(.init(repository))
            Issue.record("A public repository received private values.")
        } catch {
            #expect(error.localizedDescription.contains("no longer private"))
        }
        #expect(try await edit(.secret, .remove("API_KEY")).isEmpty)
        #expect(try await edit(.variable, .remove("REGION")).isEmpty)
        #expect(store.read() == nil)
        guard case .audit(let audit) = await host.answerAudit(.list(.init(category: "secrets"))) else {
            throw HostLinkError.unexpectedReply
        }
        let changes = audit.events.filter { $0.details["item"] == "API_KEY" }
        #expect(Set(changes.compactMap { $0.details["action"] }) == ["create", "replace", "remove"])
        #expect(changes.allSatisfy { $0.actor == granted.id.uuidString && $0.details["store"] == "coordinator" })
        #expect(audit.events.contains { $0.event == "secrets.planningVariables" && $0.mac == paired.id.uuidString })
        let access = audit.events.filter { $0.event == "secrets.values" }
        let rejected = try #require(access.first { $0.outcome == "refused" })
        let rejectedID = try #require(rejected.details["submissionID"])
        guard case .audit(let refusal) = await host.answerAudit(.list(.init(category: "submission", submissionID: rejectedID))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(refusal.events.first?.outcome == "failed")
        #expect(access.contains { $0.outcome == "refused" })
        let sent = access.filter { $0.outcome == "delivered" }
        #expect(Set(sent.map(\.mac)) == ["coordinator", paired.id.uuidString])
        for delivery in sent {
            #expect(delivery.details["submissionID"] != nil)
            #expect(access.contains { $0.operationID == delivery.operationID && $0.outcome == "requested" })
        }
        let events = String(decoding: try JSONEncoder().encode(audit), as: UTF8.self)
        for marker in ["first-id", "last-id", "test-marker-451", "test-region", "shadow"] { #expect(!events.contains(marker)) }
        await host.audit.flush()
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func repositoryValuesUseTheBuildAndTestEnvironmentWithoutCommandLineSecrets() throws {
        var values = RepositoryValues()
        values.secrets["API_KEY"] = "abc123\n第二行"
        values.variables["REGION"] = "test"
        var request = XcodeBuildRequest(source: .package(.temporaryDirectory), scheme: "App",
                                        outputDirectory: .temporaryDirectory)
        values.apply(to: &request)
        #expect(request.secretEnvironment["TEST_RUNNER_API_KEY"] == values.secrets["API_KEY"])
        #expect(request.environment["REGION"] == "test")
        #expect(request.arguments == ["-hideShellScriptEnvironment"])
        var mask = SecretMask(Array(request.secretEnvironment.values) + ["é", "e\u{301}", "prefix-A", "A1234567890"])
        var result = Data()
        for byte in "key abc123\n第二行 abc123 é e\u{301} prefix-A1234567890 done".utf8 { result.append(mask.consume(Data([byte]))) }
        result.append(mask.consume(Data(), finishing: true))
        #expect(String(decoding: result, as: UTF8.self) == "key ***\n*** *** *** *** *** done")
    }

    @Test func actionsEntriesUseTheSelectedScopeAndStandardInput() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tool = directory.appending(path: "gh")
        try Data(#"""
        #!/usr/bin/python3
        import json, sys
        from pathlib import Path
        args = sys.argv[1:]
        if args == ['api', 'repos/Owner/App']:
            print('{"id":101,"full_name":"Owner/App","private":true,"visibility":"private"}')
        elif args == ['secret', 'list', '--json', 'name', '--repo', 'github.com/Owner/App', '--env', 'Staging']:
            print('[{"name":"TOKEN"}]')
        elif args == ['secret', 'set', 'TOKEN', '--repo', 'github.com/Owner/App', '--env', 'Staging']:
            assert sys.stdin.read() == "fake $token\nsecond line"
        elif args == ['variable', 'list', '--json', 'name,value', '--repo', 'github.com/Owner/App']:
            if Path(__file__).with_name("fail-list").exists():
                sys.exit(1)
            print('[{"name":"REGION","value":"test"}]')
        elif args == ['variable', 'delete', 'REGION', '--repo', 'github.com/Owner/App']:
            if Path(__file__).with_name("fail-delete").exists():
                sys.exit(1)
        else:
            sys.exit(1)
        """#.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let repository = GitHubRepository(id: 101, fullName: "Owner/App", isPrivate: true, visibility: "private")
        var api = GitHubActionsEnvironment(repository: repository, environment: "Staging", executable: tool.path)
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: directory)
        defer { await closeAuditLogs(host) }
        let pairing = try pairedClient(host: shown)
        let queue = HostInstallation(homeDirectory: directory.appending(path: "Client")).clientAuditQueue
        pairing.clientAudit = queue
        defer { await pairing.shutDown(); await host.management.shutDown() }
        let model = OverviewModel(coordinator: .remote(pairing, shown), pane: .environments)
        let secrets = RepositoryEntriesModel(repository: repository, kind: .secret, github: api)
        secrets.refresh(using: model)
        try await waitUntil { secrets.loaded || secrets.error != nil }
        secrets.selection = try #require(secrets.entries.first?.name)
        try await secrets.change(.set("TOKEN", "fake $token\nsecond line", replacing: true), using: model)
        #expect(secrets.entries.first?.name == "TOKEN" && secrets.selection == nil)
        let pending = try queue.delivery(for: shown.id)
        #expect(pending.reports.count == 1)
        #expect(!String(decoding: try JSONEncoder().encode(pending), as: UTF8.self).contains("fake $token"))
        await pairing.checkStatus(of: shown.id, at: endpoint)
        await pairing.sendingAudit[shown.id]?.value
        #expect(try queue.delivery(for: shown.id).pending == 0)
        try await host.receiveActionsAudit(pending, from: try #require(host.management.client(shown.id)))

        api.environment = nil
        let entries = RepositoryEntriesModel(repository: repository, kind: .variable, github: api)
        entries.refresh(using: model)
        try await waitUntil { entries.loaded || entries.error != nil }
        #expect(entries.entries.first?.value == "test")
        entries.selection = "REGION"

        try Data().write(to: directory.appending(path: "fail-list"))
        entries.refresh(using: model)
        try await waitUntil { entries.error != nil }
        #expect(entries.entries.first?.value == "test" && entries.selection == "REGION")
        #expect(!entries.canEditEntries)

        try FileManager.default.removeItem(at: directory.appending(path: "fail-list"))
        entries.refresh(using: model)
        try await waitUntil { entries.canEditEntries }
        #expect(entries.selection == "REGION")

        let failure = directory.appending(path: "fail-delete")
        try Data().write(to: failure)
        do {
            try await entries.change(.remove("REGION"), using: model)
            Issue.record("GitHub CLI accepted the delete despite the simulated failure.")
        } catch { entries.error = error.localizedDescription }
        #expect(entries.canEditEntries && entries.selection == "REGION")
        try FileManager.default.removeItem(at: failure)

        try Data().write(to: directory.appending(path: "fail-list"))
        try await entries.change(.remove("REGION"), using: model)
        #expect(entries.error?.hasPrefix("Saved. Refresh failed. ") == true)
        #expect(entries.entries.isEmpty && entries.selection == nil)
        #expect(!entries.canEditEntries)

        let stale = GitHubActionsEnvironment(repository: GitHubRepository(id: 202, fullName: "Owner/App",
            isPrivate: true, visibility: "private"), executable: tool.path)
        await #expect(throws: HostSettingsError.self) { try await stale.list(.variable) }
        await pairing.sendingAudit[shown.id]?.value
        let client = try #require(host.management.client(shown.id))
        let first = UUID()
        for id in [first, first, UUID()] {
            try await host.receiveActionsAudit(.init(reports: [], pending: 1, unreadableIDs: [id]), from: client)
        }
        guard case .audit(let losses) = await host.answerAudit(.list(.init(event: "audit.missing"))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(losses.events.count == 2)
        guard case .audit(let page) = await host.answerAudit(.list(.init(category: "secrets"))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(page.coverage.gaps.contains("writeFailed/" + shown.id.uuidString))
        guard case .audit(let hidden) = await host.answerAudit(.list(.init()), from: shown.id) else { throw HostLinkError.unexpectedReply }
        #expect(!hidden.coverage.gaps.contains("writeFailed/" + shown.id.uuidString))
        #expect(page.events.filter { $0.details["environment"] == "Staging" && $0.details["item"] == "TOKEN" }.count == 1)
        #expect(page.events.allSatisfy { $0.actor == shown.id.uuidString && $0.source == "client" })
        let refresh = try #require(page.events.first { $0.event == "secrets.refresh" && $0.outcome == "failed" })
        #expect(page.events.contains { $0.operationID == refresh.operationID && $0.outcome == "succeeded" })
        #expect(!String(decoding: try JSONEncoder().encode(page), as: UTF8.self).contains("fake $token"))
    }

    @Test func clientJobsRunFromTheSelectedCheckoutAndKeepTheirLocalFiles() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let installation = HostInstallation(homeDirectory: root.appending(path: "Client"))
        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let plan = RunPlan(source: source, scheme: "App")
        let ignore = source.deletingLastPathComponent().appending(path: ".gitignore")
        try Data("Package.swift\n".utf8).write(to: ignore)
        let checkout = try await Checkout.containing(source.deletingLastPathComponent())
        await #expect(throws: RemoteOperationFailure.self) { try await checkout.requireBuildSource(source) }
        let store = MemorySecretStore()
        let client = try pairedClient(host: shown, store: store)
        let jobs = client.clientJobs
        let browser = RunBrowser()
        let rejected = jobs.submit(plan, to: shown, installation: installation) { _ in
            Issue.record("Checkout validation should fail before connecting to the coordinator.")
            return endpoint
        }
        browser.selection = .submitted(.mac(rejected.id))
        rejected.isDetailVisible = true
        await rejected.task?.value
        #expect(rejected.issue?.contains("Package.swift") == true)
        #expect(!rejected.isUnopenedFailure && client.runMenu.icon == .idle)
        browser.show(RunReport(runs: []), selectionAtRequest: browser.selection, jobs: jobs.jobs)
        #expect(browser.selection == .submitted(.mac(rejected.id)))
        let failed = browser.history(in: [], jobs: jobs.jobs, submitter: shown.id)
        #expect(failed.visibleID == .mac(rejected.id))
        #expect(failed.current?.row.status == "Could not complete run")
        #expect(browser.history(in: [], jobs: jobs.jobs, submitter: UUID()).rows.isEmpty)

        try FileManager.default.removeItem(at: ignore)
        let connect = AsyncStream<Void>.makeStream()
        let job = jobs.submit(plan, to: shown, installation: installation) { _ in
            for await _ in connect.stream {}
            return endpoint
        }
        #expect(job.title == "Build · App" && job.projectName == "Package.swift")
        browser.selection = .submitted(.mac(job.id))
        #expect(jobs.quitConfirmation?.message.hasPrefix("1 run you started will stop.") == true)
        #expect(client.runMenu.inProgress.first?.status == "Preparing checkout…")
        try await waitUntil { job.status.hasPrefix("Connecting to ") }
        #expect(client.runMenu.inProgress.first?.status == job.status)
        connect.continuation.finish()
        await job.task?.value
        #expect(jobs.quitConfirmation == nil)
        #expect(job.exitCode == 3)
        #expect(job.isUnopenedFailure && client.runMenu.icon == .failure)
        #expect(client.runMenu.failures.first?.status == "Failed (exit 3)")
        #expect(job.output.contains("--package=. --scheme=App --destination=platform=macOS"))
        let pending = browser.history(in: [], jobs: jobs.jobs, submitter: shown.id)
        #expect(pending.selection == .submitted(.mac(job.id)))
        #expect(pending.rows.first?.id == .mac(job.id))
        #expect(pending.visibleID == .mac(job.id))
        browser.filter = .active
        let hidden = browser.history(in: [], jobs: jobs.jobs, submitter: shown.id)
        #expect(hidden.visibleID == nil && hidden.current?.id == .mac(job.id))
        browser.filter = .all
        let report = await host.operations.history.report()
        #expect(report.runs.first?.id == job.id)
        var previous = try #require(report.runs.first)
        previous.finishedAt = nil
        previous.exitCode = nil
        previous.state = .running
        browser.show(RunReport(runs: [previous]), selectionAtRequest: pending.selection)
        browser.failure = "Offline"
        #expect(browser.history(in: [], jobs: jobs.jobs, submitter: shown.id).inProgress.isEmpty)
        browser.show(report, selectionAtRequest: pending.selection)
        let arrived = browser.history(in: [], jobs: jobs.jobs, submitter: shown.id)
        #expect(arrived.rows.count { $0.id == .mac(job.id) } == 1)
        #expect(arrived.current?.id == .mac(job.id))
        #expect(arrived.submissionMessage == nil)
        job.isDetailVisible = true
        #expect(!job.isUnopenedFailure && client.runMenu.icon == .idle)
        #expect(browser.history(in: [], jobs: jobs.jobs).current?.row.status == "Failure")
        let file = LocalRun.file(for: job.id, in: installation)
        let local = try JSONDecoder().decode(LocalRun.self, from: Data(contentsOf: file))
        #expect(!local.usedCommandLine)
        let folder = try #require(local.folders?.first)
        try Data("error: Missing package dependency\n".utf8).write(to: folder.appending(path: "xcodebuild.log"))
        let result = try await ResultFolderView.contents(of: folder, failed: true)
        #expect(result.issues == ["error: Missing package dependency"])
        #expect(result.files.map(\.lastPathComponent).sorted() == ["Results.xcresult", "xcodebuild.log"])
        var again = try #require(local.plan)
        #expect(again.source == source)
        again.action = .test
        again.onlyTesting = "AppTests"
        let pane = MacPaneModel(macs: client, id: shown.id, removed: {})
        let disconnect = "This Mac will disconnect from \(shown.name). To show it again, pair the Macs again."
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(await pane.removalConsequence() == disconnect)
        let test = jobs.submit(again, to: shown, installation: installation, endpoint: { _ in endpoint })
        defer { test.stop() }
        try await waitUntil { test.output.contains("started") }
        #expect(test.output.contains("-only-testing:AppTests"))
        #expect(await pane.removalConsequence() == "1 run you started on \(shown.name) will stop. " + disconnect)
        let second = jobs.submit(again, to: shown, installation: installation, endpoint: { _ in endpoint })
        #expect(await pane.removalConsequence() == "2 runs you started on \(shown.name) will stop. " + disconnect)
        second.stop()
        #expect(await pane.removalConsequence() == "1 run you started on \(shown.name) will stop. " + disconnect)
        store.remove()
        client.reload()
        await client.shutDown()
        #expect(jobs.jobs.isEmpty)
        #expect(test.task == nil)
        try await waitUntil { try await host.pool.status()?.activeJobCount == 0 }
        #expect(test.status == "Stopped")
        #expect(!test.isUnopenedFailure)
        let stopped = try Data(contentsOf: LocalRun.file(for: test.id, in: installation))
        #expect(try JSONDecoder().decode(LocalRun.self, from: stopped).plan?.onlyTesting == "AppTests")
        await host.management.shutDown()
    }

    @Test(arguments: [false, true])
    func coordinatorSubmitsWithoutPairingWithItself(forward: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root)
        let tool = try operationTool(at: root)
        let store = MemorySecretStore()
        let host = managedMac(named: "Coordinator", store: store, at: root, operationTool: tool)
        let runner = managedMac(named: "Mini", at: root.appending(path: "Runner"), operationTool: tool)
        defer { await closeAuditLogs(host, runner) }
        let window = serviceWindow(host)
        let coordinator = try #require(window.coordinator)
        let jobs = window.pairing.clientJobs
        defer {
            await jobs.shutDown()
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
        }
        let worker = forward ? runner : host
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        if forward {
            host.setPaused(true)
            let mac = try await pair(host.managedMacs, with: runner.management)
            try await waitForObservation { runner.management.managementPort != nil }
            await host.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        }
        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let job = try coordinator.submit(RunPlan(source: source, scheme: "App"), jobs: jobs)
        await job.task?.value
        #expect(job.exitCode == 3)
        let record = try JSONDecoder().decode(HostManagement.Record.self, from: #require(store.read()))
        #expect(record.coordinator == nil && record.clients.isEmpty)
        #expect(record.hostID == job.id.client)
        window.browser.showSubmission(.mac(job.id))
        window.start()
        defer { window.stop() }
        try await waitUntil { window.browser.results[job.id]?.local?.folders != nil && window.browser.report != nil }
        let run = try #require(window.browser.report?.runs.first)
        #expect(run.id == job.id && run.runner == worker.management.name)
        #expect(run.runnerID == runner.management.coordinator?.id)
        let index = try #require(window.browser.results[job.id]?.local)
        let folder = try #require(index.folders?.first)
        let result = try await ResultFolderView.contents(of: folder, failed: true)
        #expect(result.files.map(\.lastPathComponent).sorted() == ["Results.xcresult", "xcodebuild.log"])

        let test = try coordinator.submit(RunPlan(action: .test, source: source, scheme: "App"), jobs: jobs)
        try await waitUntil { test.output.contains("started") || test.task == nil }
        try #require(test.output.contains("started"))
        if forward {
            let running = try #require(try await CoordinatorSource.local(runner).history().runs.first)
            #expect(running.id.submission == test.id.submission && running.state == .running)
            #expect(await runner.operations.history.report().runs.isEmpty)
        }
        #expect(host.quitConsequence(githubJobs: 0, clientJobs: jobs) == """
            1 run you started will stop.

            Quitting stops runner services and public VMs on this Mac.
            """)
        test.stop()
        await test.task?.value
        #expect(test.status == "Stopped")
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
        #expect(store.writeCount == 1)
    }

    @Test func localSubmissionPreservesAnUnreadablePairing() throws {
        let store = MemorySecretStore()
        let bytes = Data("unreadable".utf8)
        try store.write(bytes)
        let management = HostManagement(store: store, name: "Coordinator", advertises: false)
        #expect(throws: DecodingError.self) { try management.prepareLocalSubmission() }
        #expect(store.read() == bytes)
    }

    @Test(arguments: [true, false])
    func managementConfirmationsCountEachGrantedSubmissionOnce(runsOnSubmitter: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        let worker = managedMac(named: "Mini", at: root.appending(path: "Runner"), operationTool: try operationTool(at: root))
        defer { await closeAuditLogs(host, worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        try await host.pool.configure(maximumConcurrentJobs: 1)
        host.setPaused(runsOnSubmitter)
        worker.setPaused(!runsOnSubmitter)
        let runner = try await pair(host.managedMacs, with: worker.management)
        let client = PairedMacs(store: MemorySecretStore(), name: "Mini", role: .client, browses: false)
        worker.management.attachClient(client)
        host.management.start()
        let observer = try pairedClient(host: shown)
        defer {
            await observer.shutDown()
            await client.shutDown()
            await host.management.shutDown()
            await host.managedMacs.shutDown()
            await worker.management.shutDown()
        }
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: runner.id, at: try local(worker.management.managementPort))
        let granted = try #require(client.grantedHost)
        try await waitForObservation { host.management.ports[granted.id] != nil }
        let address = try local(host.management.ports[granted.id])
        await client.checkStatus(of: granted.id, at: address)
        await observer.checkStatus(of: shown.id, at: endpoint)
        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let job = client.clientJobs.submit(RunPlan(action: .test, source: source, scheme: "App"), to: granted,
                                              installation: worker.installation, endpoint: { _ in address })
        defer { job.stop() }
        try await waitUntil { job.output.contains("started") || job.task == nil }
        try #require(job.output.contains("started"))
        #expect(worker.runsFromCoordinator.count == (runsOnSubmitter ? 1 : 0))
        #expect(worker.management.stopManagementConsequence.hasPrefix("1 run will stop. This Mac will become a coordinator."))
        let expected = runsOnSubmitter ? "1 run on Mini may stop." : "1 run may stop."
        #expect(await host.managedMacs.removalImpact(of: runner.listed) == expected)
        #expect(await observer.macsManaged(by: shown.id).removalImpact(of: runner.listed) == expected)
        await worker.management.stopManagement()
        await job.task?.value
        #expect(job.task == nil && !host.authorizesClient(granted.id))
    }

    @Test func quittingAManagedRunnerCountsItsOwnForwardedRunOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        let worker = managedMac(named: "Mini", at: root.appending(path: "Runner"), operationTool: try operationTool(at: root))
        defer { await closeAuditLogs(worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let runner = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: runner.id, at: try local(worker.management.managementPort))

        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let jobs = ClientJobs()
        let job = jobs.submit(RunPlan(action: .test, source: source, scheme: "App"), to: shown,
                              installation: worker.installation, endpoint: { _ in endpoint })
        defer { job.stop() }
        try await waitUntil { job.output.contains("started") || job.task == nil }
        try #require(job.output.contains("started"))
        #expect(worker.management.stopManagementConsequence.hasPrefix("1 run will stop."))
        #expect(worker.quitConsequence(githubJobs: 0, clientJobs: ClientJobs()) ==
            "1 run will stop. Quitting stops runner services and public VMs on this Mac.")
        #expect(worker.quitConsequence(githubJobs: 0, clientJobs: jobs) == """
            1 run you started will stop.

            Quitting stops runner services and public VMs on this Mac.
            """)
        #expect(worker.quitConsequence(githubJobs: 1, clientJobs: jobs) == """
            1 GitHub Actions job on this Mac will stop.

            1 run you started will stop.

            Quitting stops runner services and public VMs on this Mac.
            """)
        await jobs.shutDown()
        await host.management.shutDown()
        await host.managedMacs.shutDown()
        await worker.management.shutDown()
        #expect(worker.quitConsequence(githubJobs: 0, clientJobs: jobs) == nil)
    }

    @Test func removingACoordinatorWhileReceivingResultsCountsTheTransferOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        let worker = managedMac(named: "Mini", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(worker) }
        let runner = try await pair(host.managedMacs, with: worker.management)
        // Hold back the final message so the paired Mac is still receiving results when it disconnects.
        let (server, address) = try await listener(key: runner.pairing.symmetricKey, identity: runner.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read): try await reply(await worker.answer(.read))
            case .operation(.monitorSubmission):
                try await reply(.completed)
                while case .operation(.keepalive) = try await next() {}
            case .operation(.startIfAvailable):
                try await reply(.operation(.accepted(checkoutDirectory: "/Checkout", outputDirectory: "/Output", runner: "Mini")))
                upload: while true {
                    switch try await next() {
                    case .operation(.files), .operation(.keepalive): continue
                    case .operation(.filesEnd): break upload
                    default: throw HostLinkError.unexpectedReply
                    }
                }
                try await reply(.operation(.exited(0)))
                try await reply(.operation(.results(Data([1]))))
                while case .operation(.keepalive) = try await next() {}
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.cancel() }
        await host.managedMacs.checkStatus(of: runner.id, at: address)
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([shown]))
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        await client.checkStatus(of: shown.id, at: endpoint)
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        await notifications.select(.all)
        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let installation = HostInstallation(homeDirectory: root.appending(path: "Client"))
        let job = client.clientJobs.submit(RunPlan(source: source, scheme: "App"), to: shown,
                                                 installation: installation, endpoint: { _ in endpoint })
        defer { job.task?.cancel() }
        try await waitUntil { job.stage == .receiving || job.task == nil }
        try #require(job.stage == .receiving)
        #expect(worker.quitConsequence(githubJobs: 0, clientJobs: client.clientJobs) == """
            Results for 1 run are still downloading. Incomplete downloads are discarded after \(RemoteOperation.keepaliveTimeout.components.seconds) seconds.

            Quitting stops runner services and public VMs on this Mac.
            """)
        #expect(await client.removalImpact(of: shown.listed) == "1 result transfer may stop.")
        let transfer = job.task
        await client.remove(shown.id)
        #expect(host.management.clients.isEmpty)
        await transfer?.value
        #expect(job.task == nil)
        #expect(job.issue != nil)
        #expect(center.posted.isEmpty)
        await client.shutDown()
        await host.management.shutDown()
        await host.managedMacs.shutDown()
        await worker.management.shutDown()
    }

    @Test func quittingDistinguishesActiveRunsFromResultsBeingDownloadedOrSaved() throws {
        let confirmation = try #require(ClientJobs.QuitConfirmation(stages: [nil, .receiving, nil, .unpacking]))
        #expect(confirmation.message == """
            2 runs you started will stop.

            Results for 1 run are still downloading. Incomplete downloads are discarded after \(RemoteOperation.keepaliveTimeout.components.seconds) seconds.

            XcodeHomeRunner will finish saving results for 1 run before quitting.

            Runs started from the command line, GitHub Actions jobs and archives the coordinator has accepted keep going.
            """)

        let transfer = try #require(ClientJobs.QuitConfirmation(stages: [.receiving, .receiving, .unpacking, .unpacking]))
        #expect(transfer.message.contains("Results for 2 runs are still downloading."))
        #expect(transfer.message.contains("finish saving results for 2 runs"))
        #expect(!transfer.message.contains("will stop"))
        #expect(ClientJobs.QuitConfirmation(stages: []) == nil)
    }

    @Test func onlyCommandLineResultsHaveFoldersWithoutARunPlan() {
        #expect(LocalRun(folders: [], plan: nil).usedCommandLine)
        #expect(!LocalRun(folders: nil, plan: nil).usedCommandLine)
        #expect(!LocalRun(folders: nil, plan: RunPlan()).usedCommandLine)
    }

    @Test func stopInstructionsIdentifyWhereTheRunStarted() {
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        var run = HostRun(operation: operation, client: client)
        run.runner = "Mini"
        run.state = .running
        let other = UUID()
        #expect(run.stopInstructions(for: client.id, hasClientJob: true, local: nil) == nil)
        #expect(run.stopInstructions(for: client.id, hasClientJob: false, local: nil) ==
            "This run started outside the app on this Mac. To stop it, cancel the original command or task.")
        #expect(run.stopInstructions(for: other, hasClientJob: false, local: nil) ==
            "This run started from Laptop. To stop it, use that Mac.")

        for local in [LocalRun(folders: nil, plan: RunPlan()), LocalRun(folders: [], plan: nil), LocalRun(folders: nil, plan: nil)] {
            #expect(run.stopInstructions(for: client.id, hasClientJob: false, local: local) == nil)
        }
        run.state = .collecting
        #expect(run.stopInstructions(for: other, hasClientJob: false, local: nil) == nil)
        run.state = .succeeded
        run.finishedAt = .now
        #expect(run.stopInstructions(for: client.id, hasClientJob: false, local: nil) == nil)
        #expect(run.stopInstructions(for: other, hasClientJob: false, local: nil) == nil)
    }

    @Test(arguments: ["", "This Mac"])
    func stopInstructionsDoNotMistakeAnUnnamedClientForThisMac(_ name: String) {
        let client = HostPairing(id: UUID(), name: name, key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let run = HostRun(operation: operation, client: client)
        #expect(run.stopInstructions(for: UUID(), hasClientJob: false, local: nil) ==
            "This run started from another Mac. To stop it, use that Mac.")
    }

    @Test func anUnreadableRunIndexDropsItsFoldersAndPlanUntilItRecovers() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let id = HostRun.ID(client: UUID(), submission: UUID())
        let index = LocalRun.file(for: id, in: installation)
        let local = LocalRun(folders: [root], plan: RunPlan(scheme: "App"))
        try local.save(to: index)
        let log = root.appending(path: "xcodebuild.log")
        try Data("error: Build failed\n".utf8).write(to: log)
        let results = RunResults(id: id, installation: installation)
        results.update(failed: true, finished: true, running: false, revision: 0)
        let folder = try #require(results.folders.first)
        try await waitUntil { folder.result != nil }
        let contents = try #require(try folder.result?.get())
        #expect(contents.files.map(\.lastPathComponent) == ["xcodebuild.log"])
        #expect(contents.issues == ["error: Build failed"])
        #expect(results.local?.plan?.scheme == "App")

        try FileManager.default.removeItem(at: log)
        try Data("invalid".utf8).write(to: index)
        results.refresh()
        #expect(results.error != nil)
        #expect(results.folders.isEmpty && results.local == nil)

        try local.save(to: index)
        results.refresh()
        #expect(results.error == nil && results.local?.plan?.scheme == "App")
        let restored = try #require(results.folders.first)
        try await waitUntil { restored.result != nil }
        let updated = try #require(try restored.result?.get())
        #expect(updated.files.isEmpty && updated.issues.isEmpty)
    }

    @Test func missingResultFoldersCanBeReadAgainAfterRestoringThem() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let model = ResultFolder(folder: folder, failed: true)
        model.refresh()
        #expect(model.isLoading)
        model.stop()
        #expect(!model.isLoading)
        model.refresh()
        try await waitUntil { model.result != nil }
        #expect(throws: ResultFolderView.ReadFailure.missing) { try model.result?.get() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appending(path: "xcodebuild.log")
        try Data(String(repeating: "error: Build failed\n", count: 6).utf8).write(to: log)
        model.refresh()
        try await waitUntil { if case .success = model.result { true } else { false } }
        let restored = try #require(try model.result?.get())
        #expect(restored.files.map(\.lastPathComponent) == ["xcodebuild.log"])
        #expect(restored.issues == Array(repeating: "error: Build failed", count: 5))

        model.open(log) { _ in false }
        #expect(model.openFailure == "Could not open xcodebuild.log.")
        model.refresh()
        try await waitUntil { model.openFailure == nil }

        try FileManager.default.removeItem(at: folder)
        model.refresh()
        try await waitUntil { if case .failure = model.result { true } else { false } }
        #expect(throws: ResultFolderView.ReadFailure.missing) { try model.result?.get() }
    }

    @Test func unreadableResultFoldersKeepTheReason() {
        #expect(ResultFolderView.ReadFailure(CocoaError(.fileReadNoPermission)) ==
            .unreadable("You don’t have permission to view its contents."))
        #expect(ResultFolderView.ReadFailure(RemoteOperationFailure("Read failed.")) == .unreadable("Read failed."))
    }

    @Test func aRepeatedRunSendsSourceButLeavesDownloadedResultsOnTheClient() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let output = root.appending(path: "XcodeRunnerOutput")
        let job = output.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", in: root)
        let nested = root.appending(path: "App/XcodeRunnerOutput/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: nested.appending(path: "xcodebuild.log"))
        let manifest = nested.appending(path: "Package.swift")
        try Data().write(to: manifest)
        for name in ["workflow.log", "tracked.txt"] { try Data().write(to: job.appending(path: name)) }
        try await git("add", "*.txt", in: root)
        let link = root.appending(path: UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: job)
        let sources = root.appending(path: ".results-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: false)
        try Data().write(to: sources.appending(path: "new.swift"))
        let checkout = try await Checkout.containing(root)
        let files = try await checkout.files(excludingResultsIn: output)
        let insideResults = try await Checkout.containing(nested)
        await #expect(throws: RemoteOperationFailure.self) { try await insideResults.requireBuildSource(manifest) }
        #expect(Set(files) == [link.lastPathComponent, sources.lastPathComponent + "/new.swift", "XcodeRunnerOutput/" + job.lastPathComponent + "/tracked.txt"])
    }

    @Test func checkoutDistinguishesDeletedFilesFromUnreadableInputs() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let sources = root.appending(path: "Sources")
        let file = sources.appending(path: "Input.swift")
        let coordinator = FileManager.default
        try coordinator.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? coordinator.removeItem(at: root) }
        try await git("init", "--quiet", in: root)
        try Data().write(to: file)
        try await git("add", "Sources/Input.swift", in: root)
        let checkout = try await Checkout.containing(root)

        do {
            try coordinator.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sources.path)
            defer { try? coordinator.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sources.path) }
            let failure = await #expect(throws: CocoaError.self) { _ = try await checkout.files() }
            #expect(failure?.code == .fileReadNoPermission)
        }

        try coordinator.removeItem(at: file)
        #expect(try await checkout.files().isEmpty)
        try coordinator.removeItem(at: sources)
        try Data().write(to: sources)
        #expect(try await checkout.files() == ["Sources"])

        try coordinator.removeItem(at: sources)
        let replacement = root.appending(path: "New")
        try coordinator.createDirectory(at: replacement, withIntermediateDirectories: false)
        try Data().write(to: replacement.appending(path: "Input.swift"))
        try coordinator.createSymbolicLink(atPath: sources.path, withDestinationPath: "New")
        #expect(try await checkout.files().sorted() == ["New/Input.swift", "Sources"])
    }

    @Test func checkoutAddsOnlyTheSelectedIgnoredPaths() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let package = root.appending(path: "Generated/Local Package")
        try FileManager.default.createDirectory(at: package.appending(path: "Empty"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", in: root)
        try Data("Generated/\nVersion.txt\n".utf8).write(to: root.appending(path: ".gitignore"))
        for path in ["Generated/Unselected", "Generated/Local Package/Package.swift", "Generated/Local Package/.git", "Version.txt"] {
            try Data().write(to: root.appending(path: path))
        }
        let tracked = "Generated/Local Package/tracked.swift"
        let renamed = "Generated/Local Package/Tracked.swift"
        try Data().write(to: root.appending(path: tracked))
        try await git("add", "-f", tracked, in: root)
        let intermediate = root.appending(path: "rename-in-progress")
        try FileManager.default.moveItem(at: root.appending(path: tracked), to: intermediate)
        try FileManager.default.moveItem(at: intermediate, to: root.appending(path: renamed))
        let trackedEntry = FileManager.default.fileExists(atPath: root.appending(path: tracked).path) ? tracked : renamed

        let generated = package.deletingLastPathComponent()
        let originalDirectory = "Generated/PackageFolder"
        let renamedDirectory = "Generated/packageFolder"
        try FileManager.default.createDirectory(at: root.appending(path: originalDirectory), withIntermediateDirectories: false)
        try Data().write(to: root.appending(path: originalDirectory + "/Manifest"))
        try await git("add", "-f", originalDirectory + "/Manifest", in: root)
        try FileManager.default.moveItem(at: root.appending(path: originalDirectory), to: intermediate)
        try FileManager.default.moveItem(at: intermediate, to: root.appending(path: renamedDirectory))
        try Data().write(to: root.appending(path: renamedDirectory + "/Input"))
        let trackedDirectory = FileManager.default.fileExists(atPath: root.appending(path: originalDirectory).path)
            ? originalDirectory : renamedDirectory

        try FileManager.default.createSymbolicLink(
            atPath: generated.appending(path: "Package Alias").path, withDestinationPath: "Local Package"
        )
        try FileManager.default.createSymbolicLink(
            atPath: generated.appending(path: "Checkout Alias").path, withDestinationPath: ".."
        )
        let alias = FileManager.default.fileExists(atPath: generated.appending(path: "package alias").path)
            ? "package alias/" : "Package Alias/"
        let checkout = try await Checkout.containing(generated)
        let output = root.appending(path: "XcodeRunnerOutput")
        let files = try await checkout.files(
            including: ["Local Package", "Local Package/Package.swift", "packageFolder", alias, "Checkout Alias", "../Version.txt"],
            excludingResultsIn: output
        )
        #expect(files.sorted() == ([
            ".gitignore", "Generated/Checkout Alias", "Generated/Local Package/Empty", "Generated/Local Package/Package.swift",
            "Generated/Package Alias", "Version.txt", trackedEntry, trackedDirectory + "/Manifest", trackedDirectory + "/Input",
        ]).sorted())
    }

    @Test func checkoutRejectsInvalidPathsBeforeTransfer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let directory = root.appending(path: "Checkout")
        let generated = directory.appending(path: "Generated")
        let outside = root.appending(path: "Outside")
        for folder in [generated, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", in: directory)
        try Data().write(to: outside.appending(path: "Input"))
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "External"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "Alias"), withDestinationURL: generated)
        let checkout = try await Checkout.containing(directory)
        let output = directory.appending(path: "Alias/Results")
        for (path, diagnostic) in [
            ("Missing", "does not exist"),
            ("Missing/../Generated", "does not exist"),
            ("../Outside/Input", "inside the checkout"),
            ("External/Input", "symlinked parent"),
            ("External/../Generated", "symlinked parent"),
            ("External", "outside the checkout"),
            (".git/config", "cannot include Git metadata"),
            ("Generated", "overlaps --output-directory"),
        ] {
            let failure = await #expect(throws: RemoteOperationFailure.self) {
                try await checkout.files(including: [path], excludingResultsIn: output)
            }
            #expect(failure?.localizedDescription.contains(diagnostic) == true)
        }

        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        let host = PairedMac(pairing: pairing, hostID: UUID())
        let failure = await #expect(throws: RemoteOperationFailure.self) {
            try await RemoteOperationClient.run(
                ["test"], in: checkout, host: host, outputDirectory: output, includePaths: ["Missing"],
                endpoint: { _ in throw HostLinkError.unexpectedReply }, output: { _ in }
            )
        }
        #expect(failure?.localizedDescription.contains("--include-path does not exist") == true)
    }

    @Test func concurrentCompilerLookupsReceiveTheirOwnReplies() async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 4, count: 32))
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: false)
        let server = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { first, reply, next in
            // Withhold the first reply until both keys have arrived on this connection.
            guard case .compilerCache(.read(_, let a, nil)) = first,
                  case .compilerCache(.read(_, let b, nil)) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(.compilerCache(.data(a.digest)))
            try await reply(.compilerCache(.data(b.digest)))
        }
        defer { server.task.cancel() }
        let reader = CompilerReader(coordinator: pairing, at: server.endpoint, scope: scope)
        let action = CacheKey(.action, hashing: Data([1]))
        let object = CacheKey(.object, hashing: Data([2]))
        async let first = reader.read(action)
        async let second = reader.read(object)
        let values = try await (first, second)
        #expect(values.0 == action.digest)
        #expect(values.1 == object.digest)
    }

    @Test func publicWarmUpConfirmsObjectsWithoutDownloadingThemAgain() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try HostInstallation(homeDirectory: root).initializeStorage(at: root.appending(path: "Jobs"))
        let store = CompilerStore(storage: storage) { _ in CacheVolume(available: 30_000_000_000, total: 100_000_000_000) }
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: true)
        var object = CompilerObject()
        object.blob.data = Data("compiled".utf8)
        let bytes = try object.serializedData()
        let key = CacheKey(.object, hashing: bytes)
        try await store.commit([key: bytes], expecting: [key], in: scope)

        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 4, count: 32))
        let transfers = Mutex<[Int]>([])
        let server = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { first, reply, next in
            var request = first
            while case .compilerCache(.read(scope, let key, let hasObject)) = request {
                let result = try await store.readForRunner(key, in: scope, hasObject: hasObject)
                switch result {
                case .data(let data): transfers.withLock { $0.append(data?.count ?? 0) }
                case .objectPresent: break
                default: throw HostLinkError.unexpectedReply
                }
                try await reply(.compilerCache(result))
                request = try await next()
            }
        }
        defer { server.task.cancel() }
        let reader = CompilerReader(coordinator: pairing, at: server.endpoint, scope: scope)
        let warm = store.publicReader(in: scope, from: pairing.id, canContribute: true) { key, copy in
            try await reader.read(key, localObject: copy)
        }
        #expect(try await warm(key) == bytes)
        #expect(try await warm(key) == bytes)
        // Another output survives on this runner only. The warm-up must rebuild it.
        object.blob.data = Data("evicted".utf8)
        let previous = try object.serializedData()
        let evicted = CacheKey(.object, hashing: previous)
        let seed = store.publicReader(in: scope, from: pairing.id) { _, _ in previous }
        #expect(try await seed(evicted) == previous)
        #expect(try await warm(evicted) == nil)
        #expect(transfers.withLock { $0 } == [bytes.count, 0])
    }

    @Test func aLateCompilerReplyDoesNotDisconnectTheNextLookup() async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 4, count: 32))
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: false)
        let sent = AsyncStream<CacheKey>.makeStream()
        let responses = AsyncStream<Data>.makeStream()
        let server = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { first, reply, next in
            defer { sent.continuation.finish() }
            var request = first
            var values = responses.stream.makeAsyncIterator()
            while case .compilerCache(.read(_, let key, nil)) = request {
                sent.continuation.yield(key)
                guard let data = await values.next() else { return }
                try await reply(.compilerCache(.data(data)))
                request = try await next()
            }
        }
        defer {
            responses.continuation.finish()
            server.task.cancel()
        }
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            var keys = sent.stream.makeAsyncIterator()
            let reader = CompilerReader(coordinator: pairing, at: server.endpoint, scope: scope)
            let first = CacheKey(.action, hashing: Data([1]))
            let second = CacheKey(.action, hashing: Data([2]))
            let third = CacheKey(.action, hashing: Data([3]))
            // A fast reply must not hide the following slowdown.
            responses.continuation.yield(Data([0]))
            #expect(try await reader.read(first) == Data([0]))
            try #require(await keys.next() == first)

            let active = Task { try await reader.read(first) }
            try #require(await keys.next() == first)
            clock.advance(by: .seconds(1))
            let waiting = Task { try await reader.read(second) }
            try await clock.waitForTimer(after: CompilerStore.coordinatorTimeout)
            clock.advance(by: .seconds(2))
            responses.continuation.yield(Data([1]))
            #expect(try await active.value == Data([1]))
            try #require(await keys.next() == second)

            // The first reply took most of a lookup budget. Leave further requests
            // in the queue so the coordinator won't have to serve them after expiry.
            let queued = Task { try await reader.read(CacheKey(.object, hashing: Data([4]))) }
            try await clock.waitForTimer(after: CompilerStore.coordinatorTimeout)
            clock.advance(by: .seconds(2))
            #expect(try await waiting.value == nil)
            clock.advance(by: .seconds(3))
            #expect(try await queued.value == nil)
            let following = Task { try await reader.read(third) }
            responses.continuation.yield(Data([2]))
            try #require(await keys.next() == third)
            responses.continuation.yield(Data([3]))
            #expect(try await following.value == Data([3]))
        }
    }

    @Test func aStalledCompilerConnectionKeepsTheRestOfTheJob() async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 4, count: 32))
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: true)
        let hit = CacheKey(.action, hashing: Data([1]))
        let slow = CacheKey(.object, hashing: Data([2]))
        let queued = CacheKey(.object, hashing: Data([3]))
        let nextKey = CacheKey(.action, hashing: Data([4]))
        let sent = AsyncStream<CacheKey>.makeStream()
        let server = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { first, reply, next in
            guard case .compilerCache(.read(scope, let key, nil)) = first else { throw HostLinkError.unexpectedReply }
            if key == slow {
                sent.continuation.yield(key)
                // Read the next request but hold both replies until the client closes this stream.
                guard case .compilerCache(.read(scope, let second, nil)) = try await next() else { throw HostLinkError.unexpectedReply }
                sent.continuation.yield(second)
                _ = try await next()
            } else {
                try await reply(.compilerCache(.data(key.digest)))
            }
        }
        defer { server.task.cancel() }
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            var keys = sent.stream.makeAsyncIterator()
            let reader = CompilerReader(coordinator: pairing, at: server.endpoint, scope: scope)
            let submitted = Mutex<[CacheKey: Data]>([:])
            let job = CompilerSession(read: { try await reader.read($0) }) { entries in
                submitted.withLock { $0 = entries.mapValues(\.data) }
            }
            #expect(await job.handle(.read(hit)) == hit.digest)
            var result = CompilerActionResult()
            result.primary.embedded = Data("output".utf8)
            var action = CompilerActionValue()
            action.entries = ["value": try result.serializedData()]
            let bytes = try action.serializedData()
            let staged = CacheKey(.action, hashing: Data("inputs".utf8))
            _ = await job.handle(.stage(staged, bytes))
            let first = Task { await job.handle(.read(slow)) }
            try #require(await keys.next() == slow)
            try await clock.waitForTimer(after: HostLink.requestTimeout)
            clock.advance(by: HostLink.requestTimeout - .seconds(1))
            #expect(await first.value == nil)
            let second = Task { await job.handle(.read(queued)) }
            try #require(await keys.next() == queued)
            clock.advance(by: .seconds(1))
            #expect(await second.value == queued.digest)
            #expect(await job.handle(.read(nextKey)) == nextKey.digest)
            #expect(await job.acceptsWrites)
            await job.finish()
            #expect(submitted.withLock { $0 } == [staged: bytes])
        }
    }

    @Test(arguments: [false, true])
    func aBlockedTeardownPreservesRefusalsAndLookupDeadlines(refused: Bool) async throws {
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: false)
        let clock = ManualClock()
        let (closing, started) = AsyncStream<Void>.makeStream()
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        try await HostLink.$clock.withValue(clock) {
            let reader = CompilerReader(scope: scope) { serve in
                do {
                    try await serve(.init(send: { _ in }, receive: {
                        if refused { return .refused("Compiler cache unavailable.") }
                        throw HostLinkError.timedOut
                    }))
                } catch {
                    started.finish()
                    for await _ in pending {}
                    throw error
                }
            }
            let job = CompilerSession(read: { try await reader.read($0) }, submit: { _ in })
            let read = Task { await job.handle(.read(CacheKey(.action, hashing: Data([1])))) }
            for await _ in closing {}
            if !refused {
                try await clock.waitForTimer(after: CompilerStore.coordinatorTimeout)
                clock.advance(by: CompilerStore.coordinatorTimeout)
            }
            #expect(await read.value == nil)
            #expect(await job.available == !refused)
            #expect(await job.acceptsWrites == !refused)
            await job.finish()
        }
    }

    @Test func cacheNotesCountOnlyCompleteXcodeSummaries() {
        var notes = CompilationCacheNotes()
        notes.append(Data("Cache hit\nremark: replay cache miss\nnote: 0 hits / 0 cacheable tasks (0%)\n".utf8))
        #expect(notes.finish() == nil)
        notes.append(Data("note: 0 hits / 8 cacheable tasks (0%)\r\n".utf8))
        #expect(notes.finish() == .init(hits: 0, cacheableTasks: 8))
        notes.append(Data("note: 1 hit / 1 cache".utf8))
        notes.append(Data("able task (100%)".utf8))
        #expect(notes.finish() == .init(hits: 1, cacheableTasks: 9))
    }

    @Test func compactWorkflowOutputKeepsTheFailedStepInALargeMatrix() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let successes = (1...20).map { WorkflowSummary.Job(name: "Build \($0)", status: "success") }
        let failure = WorkflowSummary.Job(name: "Test", status: "failure", step: "Run tests", logLine: 50, message: "Test failed")
        let allowed = WorkflowSummary.Job(name: "Experiment", status: "failure", allowedFailure: true)
        var jobs = successes + [failure, allowed]
        jobs[0].compilationCache = .init(hits: 1, cacheableTasks: 1)
        jobs[19].compilationCache = .init(hits: 0, cacheableTasks: 9)
        let full = WorkflowSummary(status: "failed", runner: "Runner", jobs: jobs)
        try JSONEncoder().encode(full).write(to: folder.appending(path: "summary.json"))
        let json = try WorkflowSummary.report(in: folder, format: .json, exitCode: 1)
        let report = try JSONDecoder().decode(WorkflowSummary.self, from: json)
        let result = try await ResultFolderView.contents(of: folder, failed: true)
        #expect(result.issues.isEmpty)
        let displayed = try #require(result.workflow?.jobs)
        try #require(displayed.count == 22)
        #expect(displayed[20].step == "Run tests")
        #expect(displayed[20].message == "Test failed")
        #expect(displayed.suffix(2).map { ResultFolderView.jobStatus($0).title } == ["Failed", "Allowed failure"])
        #expect(ResultFolderView.jobStatus(displayed[0]).title == "Succeeded")
        #expect(ResultFolderView.jobStatus(.init(name: "Lint", status: "incomplete")).title == "Incomplete")
        let skipped = WorkflowSummary(status: "skipped", runner: "Runner", jobs: [.init(name: "Test", status: "skipped")])
        try JSONEncoder().encode(skipped).write(to: folder.appending(path: "summary.json"))
        let workflow = try #require(try await ResultFolderView.contents(of: folder, failed: false).workflow)
        #expect(workflow.status == "skipped")
        #expect(workflow.jobs.map { ResultFolderView.jobStatus($0).title } == ["Skipped"])
        #expect(report.compilationCache == .init(hits: 1, cacheableTasks: 10))
        #expect(report.jobCount == 22)
        #expect(report.jobs.count == 12)
        #expect(report.jobs.first?.step == "Run tests")
        #expect(report.jobs.first?.logLine == 50)
    }

    @Test(arguments: [("passed", false), ("passed", true), ("skipped", false)])
    func remoteWorkflowProgressLeavesStdoutAsJSON(workflowStatus: String, connectionClosesAfterResults: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let directory = root.appending(path: "Checkout")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await git("init", "--quiet", "-b", "main", in: directory)
        try await git("commit", "--quiet", "--allow-empty", "-m", "Initial", in: directory)
        try await git("remote", "add", "origin", "https://github.com/owner/project.git", in: directory)
        try Data("jobs: {test: {runs-on: macOS, steps: []}}\n".utf8).write(to: directory.appending(path: "ci.yml"))
        let checkout = try await Checkout.containing(directory)

        let job = root.appending(path: "Job")
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false)
        let skipped = workflowStatus == "skipped"
        let summary = WorkflowSummary(status: workflowStatus, runner: "Runner",
                                      jobs: [.init(name: "Test", status: skipped ? "skipped" : "success")])
        try JSONEncoder().encode(summary).write(to: job.appending(path: "summary.json"))
        let archive = root.appending(path: "results.tar")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-cf", archive.path, "-C", root.path, "Job"]
        try tar.run()
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)
        let results = try Data(contentsOf: archive)

        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        let mac = PairedMac(pairing: pairing, hostID: UUID())
        let expectedMode = Mutex(WorkflowOutput.json)
        let activities = RunActivityCounter()
        let acknowledgedResults = DispatchSemaphore(value: 0)
        let hold = Mutex<UUID?>(nil)
        let (server, endpoint) = try await listener(key: pairing.symmetricKey, identity: pairing.id.uuidString) { request, reply, next in
            if case .operation(.monitorSubmission(_, let token)) = request {
                hold.withLock { $0 = token }
                try await reply(.completed)
                while case .operation(.keepalive) = try await next() {}
                throw HostLinkError.unexpectedReply
            }
            guard case .operation(.workflow(let operation, dispatch: true)) = request, operation.workflow?.output == expectedMode.withLock({ $0 }) else {
                throw HostLinkError.unexpectedReply
            }
            if operation.workflow?.output == .json { #expect(activities.active == 1) }
            let token = try #require(hold.withLock { $0 })
            #expect(operation.submissionHold == token)
            try await reply(.operation(.dispatching))
            try await reply(.operation(.accepted(checkoutDirectory: "/Checkout", outputDirectory: "/Output", runner: "Runner")))
            upload: while true {
                switch try await next() {
                case .operation(.files): continue
                case .operation(.filesEnd): break upload
                default: throw HostLinkError.unexpectedReply
                }
            }
            try await reply(.operation(.output(Data(), startedOn: "Runner")))
            try await reply(.operation(.output(Data("Workflow log line\n".utf8))))
            try await reply(.operation(.exited(0, workflowSkipped: skipped)))
            try await reply(.operation(.results(results)))
            try await reply(.operation(.finished()))
            if connectionClosesAfterResults { throw CancellationError() }
            guard case .operation(.received) = try await next() else { throw HostLinkError.unexpectedReply }
            acknowledgedResults.signal()
        }
        defer { server.cancel() }

        let output = Output()
        let progress = Output()
        let status = try await RemoteOperationClient.run(
            ["workflow", "ci.yml", "push", "main", "json"], in: checkout, host: mac, outputDirectory: root.appending(path: "Output"),
            endpoint: { _ in
                #expect(activities.active == 1)
                return endpoint
            }, beginActivity: activities.begin, resultStage: { _ in
                #expect(activities.active == 1)
            }, received: { folders in
                #expect(activities.active == 1)
                #expect(folders.count == 1)
            }, progress: { progress.append(Data("\($0)\n".utf8)) }, output: {
                // A blocked stdout must not delay the runner's acknowledgement and release of the slot.
                if !connectionClosesAfterResults {
                    #expect(acknowledgedResults.wait(timeout: .now() + 5) == .success)
                }
                output.append($0)
            }
        )
        #expect(status == 0)
        #expect(activities.started == 1 && activities.active == 0)
        #expect(progress.text.contains("Running on Runner\n"))
        let report = try JSONDecoder().decode(WorkflowSummary.self, from: Data(output.text.utf8))
        #expect(report.status == workflowStatus)
        #expect(report.jobs.map(\.name) == ["Test"])
        if !connectionClosesAfterResults {
            expectedMode.withLock { $0 = .concise }
            let plan = RunPlan(action: .workflow, source: directory.appending(path: "ci.yml"), event: "push")
            let client = try pairedClient(host: mac)
            let center = NotificationRecorder()
            let notifications = try center.install(on: client)
            await notifications.select(.all)
            let run = client.clientJobs.submit(plan, to: mac, installation: .init(homeDirectory: root), endpoint: { _ in endpoint })
            #expect(run.projectName == nil)
            #expect(client.runMenu.inProgress.first?.title == "Workflow · ci.yml")
            await run.task?.value
            #expect(run.exitCode == 0)
            #expect(center.posted.map(\.id) == [run.id])
            #expect(center.posted.first?.body == (skipped ? "Skipped." : "Succeeded."))
            let pending = RunBrowser.Item.pending(run)
            #expect(pending.row.status == (skipped ? "Skipped" : "Success"))
            #expect(RunBrowser.Filter.succeeded.includes(pending) == !skipped)
            #expect(!RunBrowser.Filter.failed.includes(pending))
            #expect(client.runMenu.icon == .idle && !run.isUnopenedFailure)
            #expect(run.output.contains("Workflow \(workflowStatus) on Runner"))
        }
    }

    @Test(arguments: [true, false])
    func aClientRunsAJobRestrictedToSameRepositoryPullRequests(listed: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: listed
                ? #"{"repositories":[{"id":101,"full_name":"Owner/Project","owner":{"id":42},"private":false}]}"#
                : #"{"repositories":[]}"#)
        ])
        let client = await transport.client
        let credentials = MemorySecretStore()
        try credentials.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "Developer"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        // The saved selection still names the compiler cache when the app loses access.
        let saved = GitHubRepository(id: 202, fullName: "Owner/Project")
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root, githubRepository: saved, github: { installation in
            GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                               client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: credentials))
        })
        defer { await closeAuditLogs(host) }
        await host.github.restore()
        host.hostState = .running
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, checkJobs: 1))
        try await git("switch", "-c", "feature", in: directory)
        try Data("""
        name: CI
        on: pull_request
        jobs:
          check:
            if: >-
              github.repository == 'owner/project' &&
              github.repository_id == '101' && github.repository_owner_id == '42' &&
              (github.event_name != 'pull_request' ||
               github.event.pull_request.head.repo.full_name == github.repository)
            runs-on: [self-hosted, xcode-runnerkit-checks]
            steps:
              - run: echo verified
        """.utf8).write(to: directory.appending(path: "ci.yml"))

        let engine = host.installation.hostRoot.appending(path: "WorkflowEngine/act-0.2.98-xrk9/xrk-act")
        try FileManager.default.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Verify what the workflow helper actually passes to the engine in both planning and execution.
        try Data("""
        #!/usr/bin/python3
        import json
        import os
        from pathlib import Path
        import sys
        event = json.loads(Path(sys.argv[sys.argv.index('--eventpath') + 1]).read_text())
        repository = {'full_name': 'owner/project', 'name': 'project', 'owner': {'login': 'owner'}}
        listed = \(listed ? "True" : "False")
        if listed:
            repository.update(id=101, private=False)
            repository['owner']['id'] = 42
        assert event['repository'] == dict(repository, default_branch='main'), event
        assert 'GITHUB_REPOSITORY_ID=' + ('101' if listed else '') in sys.argv
        assert 'GITHUB_REPOSITORY_OWNER_ID=' + ('42' if listed else '') in sys.argv
        if 'XCODE_RUNNER_PLAN' not in os.environ:
            assert 'XCODE_RUNNER_CLIENT_CACHE_NAMESPACE=' + ('101' if listed else '202') in sys.argv
        pull_request = event['pull_request']
        for side, branch in [('head', 'feature'), ('base', 'main')]:
            assert pull_request[side].get('repo') == repository, pull_request
            assert pull_request[side].get('label') == 'owner:' + branch, pull_request
        print(json.dumps({'jobID': 'check', 'job': 'Same repository', 'jobResult': 'success' if listed else 'skipped'}))
        """.utf8).write(to: engine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)

        let checkout = try await Checkout.containing(directory)
        let output = Output()
        let status = try await RemoteOperationClient.run(
            ["workflow", "ci.yml", "pull_request", "main", "json"], in: checkout, host: shown,
            outputDirectory: root.appending(path: "Output"), endpoint: { _ in endpoint }, output: { output.append($0) }
        )
        #expect(status == 0)
        let report = try JSONDecoder().decode(WorkflowSummary.self, from: Data(output.text.utf8))
        #expect(report.jobs.first?.id == "check")
        #expect(report.status == (listed ? "passed" : "skipped"))
        if listed {
            #expect(report.message == nil)
        } else {
            #expect(report.message?.contains("github.repository_id") == true)
            #expect(report.message?.contains("github.repository_owner_id") == true)
        }
        await host.management.shutDown()
    }

    @Test func workflowDisablesVersionChecksAndOmitsOnlyDockerStartupWarnings() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.saveJobOptions(.init(swiftBatching: .fixed(12)))
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await git("remote", "add", "origin", "https://github.com/owner/project.git", in: directory)
        try Data("""
        on: push
        jobs:
          check:
            runs-on: self-hosted
            steps:
              - uses: docker://alpine
        """.utf8).write(to: directory.appending(path: "ci.yml"))

        let engine = host.installation.hostRoot.appending(path: "WorkflowEngine/act-0.2.98-xrk9/xrk-act")
        try FileManager.default.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
        let warning = "Couldn't get a valid docker connection: DOCKER_HOST was not set, couldn't be found "
            + "in the usual locations, and the container daemon socket ('-') is invalid"
        try Data("""
        #!/usr/bin/python3
        import json, os, sys
        assert os.environ.get('ACT_DISABLE_VERSION_CHECK') == '1'
        print(json.dumps({'level': 'warning', 'msg': "\(warning)"}))
        print("level=warning msg= ⚠ You are using Apple M-series chip and you have not specified container architecture, "
              "you might encounter issues while running act. If so, try running it with '--container-architecture linux/amd64'. ⚠ \\n")
        if 'XCODE_RUNNER_PLAN' in os.environ:
            sys.exit(0)
        assert not any(arg.startswith('XCODE_XCCONFIG_FILE=') for arg in sys.argv)
        config = os.environ['XCODE_XCCONFIG_FILE']
        assert open(config).read() == 'OTHER_SWIFT_FLAGS = -driver-batch-count 12 $(inherited)'
        print(json.dumps({'level': 'warning', 'msg': 'Another warning'}))
        print(json.dumps({'level': 'info', 'msg': 'Start server on http://127.0.0.1:1234'}))
        print(json.dumps({'job': 'check', 'raw_output': True, 'msg': "\(warning)"}))
        print(json.dumps({'job': 'check', 'step': 'docker://alpine', 'stepResult': 'failure', 'msg': 'Failure'}))
        print(json.dumps({'job': 'check', 'level': 'error', 'msg': 'failed to connect to the docker API'}))
        print(json.dumps({'job': 'check', 'jobResult': 'failure', 'msg': 'Job failed'}))
        sys.exit(1)
        """.utf8).write(to: engine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)

        let checkout = try await Checkout.containing(directory)
        let output = Output()
        let transcript = """
        Another warning
        Start server on http://127.0.0.1:1234
        [check] \(warning)
        [check] Failure
        [check] failed to connect to the docker API
        [check] Job failed
        """
        let status = try await RemoteOperationClient.run(
            ["workflow", "ci.yml", "push", "main", "verbose"], in: checkout, host: shown,
            outputDirectory: root.appending(path: "Output"), endpoint: { _ in endpoint }, received: { folders in
                let folder = try #require(folders.first)
                let log = try String(contentsOf: folder.appending(path: "workflow.log"), encoding: .utf8)
                #expect(log == transcript + "\n")
                let data = try Data(contentsOf: folder.appending(path: "summary.json"))
                let summary = try JSONDecoder().decode(WorkflowSummary.self, from: data)
                #expect(summary.jobs.first?.logLine == 4)
            }, output: { output.append($0) }
        )
        #expect(status == 1)
        #expect(output.text.hasPrefix(transcript))
        await host.management.shutDown()
    }

    @Test func clientWorkflowNamesFollowTheReservedSlot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await git("remote", "add", "origin", "https://github.com/owner/project.git", in: directory)
        try Data("""
        on: [pull_request, push]
        jobs:
          check:
            runs-on: [self-hosted, xcode-runnerkit-checks]
            steps:
              - run: |
                  set -u
                  echo "$RUNNER_NAME"
        """.utf8).write(to: directory.appending(path: "ci.yml"))

        let name = "client-xcode-runnerkit-checks-slot-0"
        let registration = try host.installation.runnersRoot().appending(path: "legacy")
        try FileManager.default.createDirectory(at: registration, withIntermediateDirectories: true)
        try JSONEncoder().encode(["agentName": name.uppercased()]).write(to: registration.appending(path: ".runner"))

        let engine = host.installation.hostRoot.appending(path: "WorkflowEngine/act-0.2.98-xrk9/xrk-act")
        try FileManager.default.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        #!/usr/bin/python3
        import json
        import os
        key = 'XCODE_RUNNER_WORKFLOW_RUNNER_NAME'
        if 'XCODE_RUNNER_PLAN' in os.environ:
            assert key not in os.environ
        else:
            for note in ['note: 0 hits / 3 cacheable tasks (0%)', 'note: 2 hits / 2 cacheable tasks (100%)']:
                print(json.dumps({'jobID': 'check', 'job': os.environ[key], 'raw_output': True, 'msg': note}))
            print(json.dumps({'jobID': 'check', 'job': os.environ[key], 'jobResult': 'success'}))
        """.utf8).write(to: engine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)

        let checkout = try await Checkout.containing(directory)
        @Sendable func run(_ event: String) async throws -> String {
            let output = Output()
            let status = try await RemoteOperationClient.run(
                ["workflow", "ci.yml", event, "main", "json"], in: checkout, host: shown,
                outputDirectory: root.appending(path: "Output"), endpoint: { _ in endpoint }, output: { output.append($0) }
            )
            try #require(status == 0)
            let report = try JSONDecoder().decode(WorkflowSummary.self, from: Data(output.text.utf8))
            #expect(report.runner == shown.name)
            #expect(report.jobs.first?.compilationCache == .init(hits: 2, cacheableTasks: 5))
            #expect(await host.operations.history.report().runs.first?.compilationCache == report.compilationCache)
            return try #require(report.jobs.first).name
        }

        // Without a separate checks pool, the workflow uses the main pool's slot.
        #expect(try await run("pull_request") == "client-xcode-runnerkit-simulator-slot-0")
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, checkJobs: 2))
        let checks = RunnerWorkload.checks.pool(in: host.pool)
        let occupied = try #require(try await checks.reserveAvailableSlot())
        try await occupied.withDescriptor { _ in
            let concurrentName = try await run("push")
            #expect(concurrentName == "client-xcode-runnerkit-checks-slot-1")
        }
        #expect(try await run("push") == name + "-1")
        #expect(try await run("pull_request") == name + "-1")
        await host.management.shutDown()
    }

    @Test func workflowPreservesColonsInFlowCollections() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let workflows = root.appending(path: ".github/workflows")
        try FileManager.default.createDirectory(at: workflows, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", "-b", "main", in: root)
        try await git("commit", "--quiet", "--allow-empty", "-m", "Initial", in: root)
        try await git("remote", "add", "origin", "https://github.com/owner/project.git", in: root)
        let caller = """
        on: [push, workflow_dispatch]
        env: {URL: https://example.com}
        jobs:
          check:
            uses: ./.github/workflows/shared.yml
            with: {image: ghcr.io/owner/app:1.2}
          database:
            if: github.event_name == 'push'
            runs-on: ubuntu-latest
            services: {db: {image: postgres:16}}
            steps:
              - uses: actions/checkout@v4
                with: {persist-credentials: false}
        """
        let shared = """
        on:
          workflow_call:
            inputs:
              image: {"type":"string", "required" :true}
        jobs:
          test:
            runs-on: ${{ matrix.a }}
            env: {URL: "https://example.com"}
            strategy:
              matrix:
                a: [refs/heads/main, x:y]
                include:
                  - a: '{image: postgres:16}'
                  - a: "[x:y]"
                  - a: |-
                      {URL: https://example.com}
            steps:
              - run: echo "$URL"
              - {run: echo 'tag':latest}
        """
        try Data(caller.utf8).write(to: workflows.appending(path: "ci.yml"))
        try Data(shared.utf8).write(to: workflows.appending(path: "shared.yml"))
        let checkout = try await Checkout.containing(root)
        let workflow = try await checkout.workflow(file: ".github/workflows/ci.yml", event: "workflow_dispatch")
        #expect(workflow.definition == caller)
        #expect(workflow.localWorkflows == ["shared.yml": shared])
        let labels = ["refs/heads/main", "x:y", "{image: postgres:16}", "[x:y]", "{URL: https://example.com}"]
        #expect(workflow.routingLabels.contains(.init(axes: [labels], deferred: false)))

        let query = caller.replacingOccurrences(of: "https://example.com", with: "https://example.com?q=1")
        try Data(query.utf8).write(to: workflows.appending(path: "ci.yml"))
        let error = await #expect(throws: RemoteOperationFailure.self) {
            try await checkout.workflow(file: ".github/workflows/ci.yml", event: "workflow_dispatch")
        }
        #expect(error?.message.contains("ci.yml") == true)
        #expect(error?.message.contains("in quotes") == true)

        try Data("on: [push,, workflow_dispatch]".utf8).write(to: workflows.appending(path: "ci.yml"))
        let malformed = await #expect(throws: RemoteOperationFailure.self) {
            try await checkout.workflow(file: ".github/workflows/ci.yml", event: "workflow_dispatch")
        }
        #expect(malformed?.message.contains("in quotes") == false)
    }

    @Test func workflowUsesTheClientRefAndRepositoryFromASubdirectory() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let directory = root.appending(path: "Sources")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", "-b", "feature", in: root)
        try await git("commit", "--quiet", "--allow-empty", "-m", "Initial", in: root)
        try await git("remote", "add", "origin", "git@github.com:owner/project.git", in: root)
        let workflows = root.appending(path: ".github/workflows")
        try FileManager.default.createDirectory(at: workflows, withIntermediateDirectories: true)
        let shared = "jobs: {test: {runs-on: [macOS, xcode-runnerkit-checks], steps: []}}"
        try Data(shared.utf8).write(to: workflows.appending(path: "shared.yml"))
        try Data().write(to: workflows.appending(path: "unrelated.yml"))
        let caller = #"""
        env:
          RELEASE_DATE: 2026-11-21
          PATH_SUFFIX: :/opt/bin
          LIMIT: !!float .inf
        jobs: {test: {uses: "\x2e/.github/workflows/shared.yml"}}
        """#
        try Data(caller.utf8).write(to: root.appending(path: "ci.yml"))
        let checkout = try await Checkout.containing(directory)
        let result = directory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: false)
        try Data().write(to: result.appending(path: "workflow.log"))
        try Data(shared.utf8).write(to: result.appending(path: "ci.yml"))
        await #expect(throws: RemoteOperationFailure.self) {
            try await checkout.workflow(file: result.lastPathComponent + "/ci.yml", event: "push")
        }
        let workflow = try await checkout.workflow(file: "../ci.yml", event: "push")
        #expect(workflow.file == "ci.yml")
        #expect(workflow.repository == "owner/project")
        #expect(workflow.ref == "refs/heads/feature")
        #expect(workflow.localWorkflows == ["shared.yml": shared])
        #expect(workflow.minimumWorkload == .checks)
        try Data("""
        jobs:
          build: {runs-on: xcode-runnerkit-checks, steps: []}
          recovery:
            needs: build
            if: ${{ !(true && success()) }}
            runs-on: ${{ vars.RECOVERY }}
            steps: []
          mainOnly:
            needs: build
            if: (github.ref == 'refs/heads/main' && (success()))
            runs-on: xcode-runnerkit-simulator
            steps: []
          other:
            needs: build
            if: failure()
            strategy:
              matrix:
                runner: [xcode-runnerkit-checks]
                runtime: [macOS]
            runs-on: ['${{ matrix.runner }}', '${{ matrix.runtime }}']
            steps: []
        """.utf8).write(to: workflows.appending(path: "shared.yml"))
        var recovery = try await checkout.workflow(file: "../ci.yml", event: "push")
        recovery.planningVariables = ["RECOVERY": "xcode-runnerkit-simulator"]
        #expect(recovery.minimumWorkload == .simulator)
        recovery.planningVariables = ["RECOVERY": "xcode-runnerkit-checks"]
        #expect(recovery.minimumWorkload == .checks)
        let expanded = try #require(recovery.localWorkflows["shared.yml"])
            .replacingOccurrences(of: "runtime: [macOS]", with: "runtime: [macOS, ios-simulator-18.0]")
        try Data(expanded.utf8).write(to: workflows.appending(path: "shared.yml"))
        var simulator = try await checkout.workflow(file: "../ci.yml", event: "push")
        simulator.planningVariables = recovery.planningVariables
        #expect(simulator.minimumWorkload == .simulator)
        try Data("""
        jobs:
          filtered:
            strategy:
              matrix:
                runner: [xcode-runnerkit-checks, xcode-runnerkit-public]
                exclude:
                  - runner: xcode-runnerkit-public
            runs-on: ${{ matrix.runner }}
            steps: []
        """.utf8).write(to: workflows.appending(path: "shared.yml"))
        _ = try await checkout.workflow(file: "../ci.yml", event: "push")
        try Data("shared.yml\n".utf8).write(to: root.appending(path: ".gitignore"))
        await #expect(throws: RemoteOperationFailure.self) {
            try await checkout.workflow(file: "../ci.yml", event: "push")
        }
    }

    @Test(arguments: [false, true])
    func aClientRunsABuildOfItsCheckoutOnARunner(knownRepository: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 101, fullName: "Owner/Project", isPrivate: false)
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root,
            githubRepository: knownRepository ? repository : nil)
        defer { await closeAuditLogs(host) }
        try await host.saveJobOptions(.init(swiftBatching: .fixed(9)))
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 3)
        await host.refreshPoolStatus()
        guard case .macs(let inventory) = try await HostLink.send(.macs(.listRunners), to: endpoint,
            key: shown.pairing.symmetricKey, identity: shown.id.uuidString) else {
            Issue.record("The coordinator did not return its runners.")
            return
        }
        #expect(inventory.macs.isEmpty)
        #expect(inventory.runnerMacs == [
            RunnerMacStatus(name: shown.name, slots: RunnerSlots(state: "available", available: 3, limit: 3, active: 0, waiting: 0)),
        ])
        let checkout = try await Checkout.containing(directory.appending(path: "App/Empty"))
        #expect(checkout.directory == "App/Empty")
        #expect(checkout.name == "Project")
        let outputDirectory = root.appending(path: "Output")

        let received = Output()
        let status = try await RemoteOperationClient.run(
            .xcode(.init(.build, arguments: ["--scheme=App", "--", "-quiet"])), in: checkout, on: shown, at: endpoint,
            outputDirectory: outputDirectory
        ) { received.append($0) }
        let lines = received.text.split(separator: "\n").map(String.init)

        #expect(status == 3)
        #expect(await host.operations.history.report().runs.first?.startedAt != nil)
        // The working tree is sent as it is, without what Git ignores.
        #expect(lines.contains("files: ../changed ../committed ../link ../untracked "))
        #expect(lines.contains("link: committed"))
        // The runner's folders are shown as this Mac's.
        let local = checkout.root.path(percentEncoded: false)
        #expect(lines.contains("directory: \(local)/App/Empty"))
        #expect(lines.contains("Log: \(outputDirectory.path(percentEncoded: false))/Job/xcodebuild.log"))
        #expect(lines.contains("arguments: build --output-directory=\(outputDirectory.path(percentEncoded: false)) --scheme=App -- -quiet"))
        #expect(lines.contains("checkout root: \(local)"))
        if let inherited = ProcessInfo.processInfo.environment["XCODE_XCCONFIG_FILE"] {
            #expect(lines.contains("xcconfig: \(inherited)"))
        } else {
            #expect(lines.contains("OTHER_SWIFT_FLAGS = -driver-batch-count 9 $(inherited)"))
        }
        if knownRepository {
            #expect(lines.contains("cache namespace: 101"))
        } else {
            #expect(lines.contains { $0.hasPrefix("cache namespace: remote-") })
        }
        #expect(try String(contentsOf: outputDirectory.appending(path: "Job/xcodebuild.log"), encoding: .utf8) == "the log of \(local)/App/Empty\n")
        #expect(try String(contentsOf: outputDirectory.appending(path: "Job/Results.xcresult/Info.plist"), encoding: .utf8) == "the results\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: outputDirectory.path(percentEncoded: false)).sorted() == ["Job"])
        // The runner keeps the compiler cache and nothing else.
        try await waitUntil { remoteFolders(in: storage).isEmpty }

        await host.management.shutDown()
    }

    @Test(arguments: [("https://github.com/Owner/Project.git", "Owner/Project"),
                      ("ssh://git@github.com/owner/project", "owner/project"),
                      ("git+ssh://git@github.com/owner/project.git", "owner/project"),
                      ("ssh+git://git@ssh.github.com:443/owner/project.git", "owner/project"),
                      ("https://example.com/owner/project", nil),
                      ("https://github.com/parent/owner/project", nil)] as [(String, String?)])
    func cacheRepositoryComesFromGitHubOrigin(_ origin: String, expected: String?) {
        #expect(Checkout.githubRepository(from: origin) == expected)
    }

    @Test func aClientKeepsResultsWhenRunnerCleanupFails() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        // A freely chosen storage path can end with the same components as a mounted job disk.
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        _ = try installation.initializeStorage(at: root.appending(path: "Library/XcodeRunnerKit/JobVolume/Jobs"))
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        let build = storage.buildDirectory.appending(path: "Remote")
        let files = FileManager.default
        defer {
            for name in (try? files.contentsOfDirectory(atPath: build.path)) ?? [] {
                chflags(build.appending(path: "\(name)/Job/CleanupBlocked").path, 0)
            }
            await closeAuditLogs(host)
            try? files.removeItem(at: root)
        }
        let externalWork = root.appending(path: "External Work")
        try files.moveItem(at: storage.workDirectory, to: externalWork)
        try files.createSymbolicLink(at: storage.workDirectory, withDestinationURL: externalWork)
        try Data().write(to: directory.appending(path: "block-cleanup"))
        let checkout = try await Checkout.containing(directory)
        let output = root.appending(path: "Output")
        let warnings = Output()

        let status = try await RemoteOperationClient.run(
            .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: output,
            warning: { warnings.append(Data($0.utf8)) }
        ) { _ in }
        #expect(status == 3)
        #expect(warnings.text.contains("could not remove"))
        #expect(try String(contentsOf: output.appending(path: "Job/xcodebuild.log"), encoding: .utf8).hasPrefix("the log of "))
        #expect(try String(contentsOf: output.appending(path: "Job/Results.xcresult/Info.plist"), encoding: .utf8) == "the results\n")
        let names = try files.contentsOfDirectory(atPath: build.path)
        let leftover = build.appending(path: try #require(names.first))
        let blocker = leftover.appending(path: "Job/CleanupBlocked")
        try #require(files.fileExists(atPath: blocker.path))
        await host.management.shutDown()

        let restarted = managedMac(at: root)
        defer { await closeAuditLogs(restarted) }
        restarted.storageDidBecomeAvailable(storage)
        await restarted.operations.recoverLeftovers()
        #expect(files.fileExists(atPath: blocker.path))
        try #require(chflags(blocker.path, 0) == 0)

        let moved = root.appending(path: "MovedRemote")
        try files.moveItem(at: build, to: moved)
        try files.createSymbolicLink(at: build, withDestinationURL: moved)
        await restarted.operations.recoverLeftovers()
        #expect(files.fileExists(atPath: moved.appending(path: "\(leftover.lastPathComponent)/Job/CleanupBlocked").path))
        try files.removeItem(at: build)
        try files.moveItem(at: moved, to: build)

        // A local build can also create a UUID directory at this output destination.
        let unrelated = build.appending(path: UUID().uuidString)
        try files.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try Data().write(to: unrelated.appending(path: "xcodebuild.log"))
        await restarted.operations.recoverLeftovers()
        #expect(!files.fileExists(atPath: leftover.path))
        #expect(files.fileExists(atPath: unrelated.appending(path: "xcodebuild.log").path))
        #expect(files.fileExists(atPath: output.appending(path: "Job/Results.xcresult/Info.plist").path))
    }

    @Test func clientWaiterSurvivesUntilDispatchCanReturnBusy() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let activities = RunActivityCounter()
        let clock = ManualClock()
        let host = HostLink.$clock.withValue(clock) { managedMac(at: root, activities: activities) }
        defer { await closeAuditLogs(host) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage())
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let job = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                  submission: .init(id: UUID(), requestedAt: Date()))
        try await host.pool.withSlot {
            try await host.dispatch(job, from: UUID(), includingManagedMacs: false, allowRuntimeDownload: false,
                next: { throw HostLinkError.unexpectedReply }, reply: { response in
                    guard case .operation(.busy) = response else { Issue.record("Expected a busy pool"); return }
                    clock.advance(by: .seconds(6))
                    let status = try await host.pool.status()
                    #expect(status?.waitingJobCount == 1)
                    #expect(activities.active == 1)
                })
        }
        #expect(activities.active == 1)
        clock.advance(by: .seconds(5))
        try await waitUntil { activities.active == 0 }
        #expect(try await host.pool.status()?.waitingJobCount == 0)
    }

    @Test(arguments: [false, true])
    func clientWaitersReleaseAcrossMacsWhenTheHoldEnds(silent: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let timeout = Duration.seconds(8)
        let coordinatorActivity = RunActivityCounter()
        let workerActivity = RunActivityCounter()
        let coordinatorClock = ManualClock()
        let workerClock = ManualClock()
        let (host, _, shown, endpoint, _) = try await HostLink.$clock.withValue(coordinatorClock) {
            try await hostAndCheckout(at: root, operationKeepaliveTimeout: timeout, activities: coordinatorActivity)
        }
        defer { await closeAuditLogs(host) }
        let logs = host.installation.logsDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let worker = HostLink.$clock.withValue(workerClock) {
            managedMac(at: root.appending(path: "Worker"), operationKeepaliveTimeout: timeout, activities: workerActivity)
        }
        defer { await closeAuditLogs(worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))

        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = UUID()
        let job = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                  submission: submission, submissionHold: token)
        let identity = shown.id.uuidString
        let key = try shown.pairing.symmetricKey
        let pools = [host.pool, worker.pool]
        let after = Date().addingTimeInterval(1)
        let successors = Mutex<[HostExecutionPool.WaitingJob]>([])
        let dispatch: @Sendable (RemoteOperation) async throws -> HostLinkReply = { operation in
            try await HostLink.exchange(with: endpoint, key: key, identity: identity) { link in
                try await link.send(.operation(.dispatch(operation, allowRuntimeDownload: false)))
                guard case .operation(.dispatching) = try await link.receive() else { throw HostLinkError.unexpectedReply }
                return try await link.receive()
            }
        }

        try await HostLink.exchange(with: endpoint, key: key, identity: identity) { link in
            try await link.send(.operation(.monitorSubmission(submission.id, hold: token)))
            guard case .completed = try await link.receive() else { throw HostLinkError.unexpectedReply }
            #expect(coordinatorActivity.active == 1 && workerActivity.started == 0)
            try await host.pool.withSlot {
                try await worker.pool.withSlot {
                    guard case .operation(.busy) = try await dispatch(job) else { throw HostLinkError.unexpectedReply }
                    #expect(coordinatorActivity.active == 1 && workerActivity.active == 1)
                    let successorsOnPools = try await [pools[0].enqueue(requestedAt: after), pools[1].enqueue(requestedAt: after)]
                    successors.withLock { $0 = successorsOnPools }
                }
            }
            let younger = successors.withLock { $0 }
            for (pool, next) in zip(pools, younger) {
                #expect(try await pool.status()?.waitingJobCount == 2)
                #expect(try await pool.reserve(next) == nil)
            }
            if silent {
                try await coordinatorClock.waitForTimer(after: timeout)
                try await workerClock.waitForTimer(after: timeout)
                coordinatorClock.advance(by: .seconds(4))
                workerClock.advance(by: .seconds(4))
                try await link.send(.operation(.keepalive))
                // The worker reads its clock when the coordinator relays this renewal.
                try await workerClock.waitForCurrentTimeRead()
                coordinatorClock.advance(by: .seconds(5))
                workerClock.advance(by: .seconds(5))
                try await coordinatorClock.waitForTimer(after: .seconds(3))
                try await workerClock.waitForTimer(after: .seconds(3))
                for (pool, next) in zip(pools, younger) {
                    #expect(try await pool.status()?.waitingJobCount == 2)
                    #expect(try await pool.reserve(next) == nil)
                }
                coordinatorClock.advance(by: .seconds(3))
                guard case .refused("Lost contact while waiting for an execution slot.") =
                    try await HostLink.within(.seconds(8), link.receive) else { throw HostLinkError.unexpectedReply }
            }
        }

        let younger = successors.withLock { $0 }
        try await HostLink.within(.seconds(2)) {
            try await waitUntil { coordinatorActivity.active == 0 && workerActivity.active == 0 }
            for (pool, next) in zip(pools, younger) {
                try await waitUntil { try await pool.status()?.waitingJobCount == 1 }
                let entries = try FileManager.default.contentsOfDirectory(atPath: pool.directory.path)
                #expect(entries.filter { $0.hasPrefix("waiter-") } == [next.identifier])
                let slot = try #require(try await pool.reserve(next))
                try await slot.withDescriptor { _ in }
            }
        }
        guard case .refused("Lost contact while waiting for an execution slot.") = try await dispatch(job)
        else { throw HostLinkError.unexpectedReply }
        try await HostLink.exchange(with: endpoint, key: key, identity: identity) { replacement in
            try await replacement.send(.operation(.monitorSubmission(submission.id, hold: UUID())))
            guard case .completed = try await replacement.receive(), case .refused = try await dispatch(job)
            else { throw HostLinkError.unexpectedReply }
        }
        var missingID = job
        missingID.submission = nil
        guard case .refused = try await dispatch(missingID) else { throw HostLinkError.unexpectedReply }
        await host.operations.timeline.flush()
        let timeline = logs.appending(path: "github-job-timeline.jsonl")
        let entries = try String(contentsOf: timeline, encoding: .utf8)
        #expect(entries.split(separator: "\n").contains { entry in
            entry.contains(submission.id.uuidString) && entry.contains("\"event\":\"admissionEnded\"")
                && entry.contains(silent ? "\"reason\":\"keepaliveExpired\"" : "\"reason\":\"connectionLost\"")
        })
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func aSupersededConnectionDoesNotKeepTheRunnerAwake() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let activities = RunActivityCounter()
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root, activities: activities)
        defer { await closeAuditLogs(host) }
        let key = try shown.pairing.symmetricKey
        let identity = shown.id.uuidString
        let submission = UUID()
        try await HostLink.exchange(with: endpoint, key: key, identity: identity) { original in
            try await original.send(.operation(.monitorSubmission(submission, hold: UUID())))
            guard case .completed = try await original.receive() else { throw HostLinkError.unexpectedReply }
            try await HostLink.exchange(with: endpoint, key: key, identity: identity) { replacement in
                try await replacement.send(.operation(.monitorSubmission(submission, hold: UUID())))
                guard case .completed = try await replacement.receive() else { throw HostLinkError.unexpectedReply }
                #expect(activities.active == 1)
            }
            try await HostLink.within(.seconds(2)) { try await waitUntil { activities.active == 0 } }
        }
        await host.management.shutDown()
    }

    @Test func directRunKeysKeepSelectorsAndOmitPrivateArguments() throws {
        func key(_ arguments: [String]) -> JobDurations.Job {
            RemoteOperation(repository: "checkout", name: "folder", directory: "Apps",
                            command: .xcode(.init(.test, arguments: arguments)), githubRepository: "Org/Project").durationKey
        }
        let options = ["--package=.", "--scheme=App", "--destination=platform=macOS"]
        let forwarded = ["-configuration", "Debug", "-testPlan", "Unit", "-destination", "platform=iOS Simulator"]
        let selected = key(options + ["--environment=TOKEN=secret", "--only-testing=Tests", "--"] + forwarded)
        #expect(selected == key(options + ["--"] + forwarded + ["-only-testing:Tests", "PASSWORD=secret"]))
        #expect(selected != key(options + ["--"] + forwarded + ["-skip-testing:Tests"]))
        #expect(selected != key(options + ["--only-testing=Tests", "--", "-testPlan", "Other"]))
        #expect(!String(decoding: try JSONEncoder().encode(selected), as: UTF8.self).contains("secret"))

        func workflow(_ path: String, event: String, sha: String, ref: String = "refs/heads/main") -> JobDurations.Job {
            let invocation = WorkflowInvocation(file: path, event: event, repository: "org/project", sha: sha,
                                                ref: ref, base: "main", definition: "", localWorkflows: [:], routingLabels: [])
            return RemoteOperation(repository: "checkout", name: "folder", directory: "", command: .workflow(invocation)).durationKey
        }
        let build = workflow("ci.yml", event: "push", sha: "a")
        #expect(build == workflow("ci.yml", event: "push", sha: "b", ref: "refs/pull/1/merge"))
        #expect(build != workflow("other/ci.yml", event: "push", sha: "a"))
        #expect(build != workflow("ci.yml", event: "pull_request", sha: "a"))
    }

    @Test func onlyCompletedSuccessfulExecutionsContributeToJobDurations() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = RunHistory(root: root)
        let client = HostPairing(id: UUID(), name: "Client", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        let key = operation.durationKey
        let coordinator = UUID(), peer = UUID()
        let start = Date.now.addingTimeInterval(-600)
        func run(_ index: Int, seconds: Double, runner: UUID? = nil, code: Int32 = 0, skipped: Bool = false, finished: Bool = true) {
            var run = HostRun(operation: operation, client: client)
            let end = start.addingTimeInterval(Double(index))
            run.startedAt = end.addingTimeInterval(-seconds)
            run.runnerID = runner
            history.begin(run)
            history.record(.operation(.exited(code, workflowSkipped: skipped)), for: run.id, measuring: (key, coordinator), at: end)
            if finished { history.record(.operation(.finished()), for: run.id) }
            else { history.interrupt(run.id) }
        }
        run(0, seconds: 100)
        run(1, seconds: 20)
        #expect(history.durations.estimates(for: key).seconds[coordinator] == 60)
        run(2, seconds: 10)
        run(3, seconds: 50)
        run(4, seconds: 30)
        run(5, seconds: 40)
        run(6, seconds: 200, code: 1)
        run(7, seconds: 200, skipped: true)
        run(8, seconds: 200, finished: false)
        run(9, seconds: 90, runner: peer)
        await history.flush()
        let file = root.appending(path: "JobDurations.json")
        let samples = try JSONDecoder().decode([JobDurations.Sample].self, from: Data(contentsOf: file))
        #expect(samples.count == 6)
        let restored = RunHistory(root: root).durations
        #expect(restored.estimates(for: key).seconds == [coordinator: 30, peer: 90])
        #expect(restored.estimates(at: Date.now.addingTimeInterval(30 * 86400)).ratios.isEmpty)
    }

    @Test func jobEstimatesUseSharedJobsAndKeepNewMacsInTheRotation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let coordinator = host.management.hostID
        let peer = PairedMac(pairing: HostPairing(id: UUID(), name: "Fast", key: Data()), hostID: UUID())
        let other = UUID()
        let durations = host.operations.history.durations
        let now = Date.now
        func job(_ name: String) -> JobDurations.Job {
            .direct(repository: name, directory: "", action: "test", options: [])
        }
        func add(_ name: String, _ mac: UUID, _ seconds: Double) {
            durations.record(.init(job: job(name), mac: mac, startedAt: now.addingTimeInterval(-seconds), exitedAt: now))
        }
        add("A", coordinator, 20)
        add("A", peer.id, 10)
        add("B", coordinator, 40)
        #expect(durations.estimates(for: job("B")).seconds[peer.id] == 20)
        add("B", peer.id, 5)
        add("C", coordinator, 30)
        add("C", peer.id, 30)
        add("D", coordinator, 60)
        add("D", other, 90)
        let old = now.addingTimeInterval(-31 * 86400)
        durations.record(.init(job: job("A"), mac: other, startedAt: old.addingTimeInterval(-500), exitedAt: old))
        let estimates = durations.estimates(for: job("B"))
        #expect(estimates.ratios == [coordinator: 1, peer.id: 0.5, other: 1.5])
        #expect(estimates.seconds == [coordinator: 40, peer.id: 5, other: 37.5])
        let unknown = durations.estimates(for: job("New"))
        #expect(unknown.seconds.isEmpty)
        #expect(unknown.ordered([nil, peer], coordinator: coordinator)[0]?.id == peer.id)
        let newMac = UUID()
        #expect(unknown.ordered([nil, peer], coordinator: newMac)[0] == nil)
        #expect(unknown.ordered([peer, nil], coordinator: newMac)[0]?.id == peer.id)
        #expect(host.operations.archiveOrder(peers: [peer], coordinator: coordinator)[0]?.id == peer.id)
        await host.operations.history.flush()
    }

    @Test func directMeasurementsSurviveAddingGitHubJobsAndReadingThemAgain() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "JobDurations.json")
        let mac = UUID()
        let now = Int(Date.now.timeIntervalSinceReferenceDate)
        let legacy = """
        [{"job":{"direct":{"repository":"App","directory":"","action":"build","options":[]}},
          "mac":"\(mac)","startedAt":\(now - 70),"exitedAt":\(now)}]
        """
        try Data(legacy.utf8).write(to: file)
        let durations = JobDurations(root: root)
        let direct = JobDurations.Job.direct(repository: "App", directory: "", action: "build", options: [])
        #expect(durations.estimates(for: direct).seconds == [mac: 70])
        let job = JobDurations.Job.github(route: .runner, repository: 1, workflow: ".github/workflows/ci.yml", name: "Build")
        let vm = JobDurations.Job.github(route: .publicVM, repository: 1, workflow: ".github/workflows/ci.yml", name: "Build")
        let end = Date(timeIntervalSinceReferenceDate: Double(now))
        let sample = JobDurations.Sample(job: job, mac: mac, startedAt: end.addingTimeInterval(-10), exitedAt: end)
        durations.record(sample)
        #expect(await durations.warning() == nil)
        let restored = JobDurations(root: root)
        restored.record(sample)
        restored.record(.init(job: vm, mac: mac, startedAt: end.addingTimeInterval(-20), exitedAt: end))
        #expect(await restored.warning() == nil)
        #expect(restored.estimates(for: direct).seconds == [mac: 70])
        #expect(restored.estimates(for: job).seconds == [mac: 10])
        #expect(restored.estimates(for: vm).seconds == [mac: 20])
        #expect(try JSONDecoder().decode([JobDurations.Sample].self, from: Data(contentsOf: file)).count == 3)
    }

    @Test func unreadableDurationsRemainIntactWhileNewRunsInformDispatch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "JobDurations.json")
        let unreadable = Data([0xff])
        try unreadable.write(to: file)
        let history = RunHistory(root: root)
        let job = JobDurations.Job.direct(repository: "App", directory: "", action: "build", options: [])
        let now = Date.now
        let mac = UUID()
        history.durations.record(.init(job: job, mac: mac, startedAt: now.addingTimeInterval(-70), exitedAt: now))
        #expect(await history.report().warning != nil)
        #expect(try Data(contentsOf: file) == unreadable)
        #expect(history.durations.estimates(for: job).seconds[mac] == 70)
    }

    @Test func aDurationWriteFailurePreservesTheRunAndItsMeasurement() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = RunHistory(root: root)
        try FileManager.default.createDirectory(at: root.appending(path: "JobDurations.json"), withIntermediateDirectories: true)
        let client = HostPairing(id: UUID(), name: "Client", key: Data())
        let coordinator = UUID(), runner = UUID()
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        var run = HostRun(operation: operation, client: client)
        run.startedAt = Date.now.addingTimeInterval(-60)
        let send = history.trackingDispatch(run, tracksQueue: true, measuring: (operation.durationKey, coordinator)) { _ in }
        try await send(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: "Peer")), runner)
        try await send(.operation(.exited(0)), nil)
        #expect(history.durations.estimates(for: operation.durationKey).seconds.isEmpty)
        try await send(.operation(.finished()), nil)
        let report = await history.report()
        #expect(report.warning != nil)
        #expect(report.runs.first?.state == .succeeded)
        #expect(history.durations.estimates(for: operation.durationKey).seconds[runner] != nil)
    }

    @Test func recoveryRetainsAnOlderSubmissionThatWasStillActive() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let now = Date.now
        var records = (0...200).map { index in
            HostRun(operation: operation, client: client, requestedAt: now.addingTimeInterval(-Double(index + 1)))
        }
        for index in 0..<200 {
            records[index].finishedAt = records[index].requestedAt
            records[index].state = .succeeded
        }
        let data = try JSONEncoder().encode(records)
        #expect(!String(decoding: data, as: UTF8.self).contains("\"runnerID\""))
        try data.write(to: root.appending(path: "RunHistory.json"))
        let report = await RunHistory(root: root).report()
        #expect(report.runs.count == 200)
        #expect(report.runs.last?.id == records.last?.id)
        #expect(report.runs.last?.state == .interrupted)
    }

    @Test func aLostFinalMessageLeavesTheTransferInterrupted() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let run = HostRun(operation: operation, client: client)
        let coordinator = managedMac(at: root)
        defer { await closeAuditLogs(coordinator) }
        let history = RunHistory(root: root, audit: SubmissionAudit(host: coordinator))
        let send = history.tracking(run) { reply in
            if case .operation(.finished) = reply { throw HostLinkError.timedOut }
        }
        try await send(.operation(.exited(0)))
        await #expect(throws: HostLinkError.timedOut) { try await send(.operation(.finished())) }
        history.interrupt(run.id)
        let recorded = try #require(await history.report().runs.first)
        #expect(recorded.state == .interrupted && recorded.exitCode == 0)
        guard case .audit(let page) = await coordinator.answerAudit(.list(.init(submissionID: run.id.submission.uuidString))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(page.events.first?.outcome == "interrupted")
        #expect(page.events.first?.details["stage"] == "results")
        #expect(page.events.contains { $0.event == "submission.exit" && $0.details["exitCode"] == "0" })
    }

    @Test func aRetriedSubmissionReplacesTheInterruptedTransferInHistory() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let submitted = Date.now.addingTimeInterval(-60)
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.test)),
                                        submission: .init(id: UUID(), requestedAt: submitted))
        let run = HostRun(operation: operation, client: client)
        let coordinator = managedMac(at: root)
        defer { await closeAuditLogs(coordinator) }
        let history = RunHistory(root: root, audit: SubmissionAudit(host: coordinator))
        let probe = history.trackingDispatch(run, tracksQueue: false) { _ in }
        try await probe(.operation(.busy), nil)
        #expect(await history.report().runs.isEmpty)
        history.begin(run)
        history.record(.operation(.unavailable("Unavailable")), for: run.id)
        let runnerID = UUID()
        let send = history.trackingDispatch(run, tracksQueue: true) { _ in }
        try await send(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: "A")), runnerID)
        #expect(await history.report().runs.first?.runnerID == runnerID)
        history.interrupt(run.id)
        history.begin(HostRun(operation: operation, client: client))
        history.record(.operation(.accepted(checkoutDirectory: "", outputDirectory: "", runner: "B")), for: run.id)
        history.record(.operation(.exited(0)), for: run.id)
        history.record(.operation(.finished()), for: run.id)
        var earlier = operation
        earlier.submission = .init(id: UUID(), requestedAt: submitted.addingTimeInterval(-30))
        history.begin(HostRun(operation: earlier, client: client))
        await history.flush()
        let report = await RunHistory(root: root).report()
        #expect(report.runs.map(\.state) == [.succeeded, .interrupted])
        #expect(report.runs.first?.runner == "B")
        #expect(report.runs.first?.runnerID == nil)
        #expect(report.runs.first?.requestedAt == submitted)
        let query = AuditQuery(actor: client.id.uuidString, submissionID: run.id.submission.uuidString)
        guard case .audit(let page) = await coordinator.answerAudit(.list(query)) else { throw HostLinkError.unexpectedReply }
        let trace = AuditTrace(events: page.events.reversed(), gaps: page.coverage.gaps)
        #expect(trace.attempts.count == 3 && trace.summary.outcome == "succeeded")
        var tied = trace.events
        for index in tied.indices { tied[index].occurredAt = submitted }
        #expect(AuditTrace(events: tied.reversed(), gaps: []).summary.outcome == "succeeded")
        var reused = trace.events
        for index in reused.indices { reused[index].details["attempt"] = "1" }
        let interruption = try #require(reused.firstIndex { $0.outcome == "interrupted" })
        reused[interruption].details["sequence"] = nil
        #expect(AuditTrace(events: reused, gaps: []).summary.outcome == "succeeded")
        var reset = trace.events.filter { $0.details["attempt"] != "1" }
        for index in reset.indices where reset[index].details["attempt"] == "3" {
            reset[index].details["attempt"] = "1"
            reset[index].details["historyStartedAt"] = String(Date.now.addingTimeInterval(10).timeIntervalSince1970)
        }
        #expect(AuditTrace(events: reset.reversed(), gaps: []).summary.outcome == "succeeded")
        #expect(trace.events.filter { $0.event == "submission.finished" }.map(\.outcome) == ["failed", "interrupted", "succeeded"])
    }

    @Test func aFailedAcceptanceReplyLeavesTheHeldSubmissionRetryable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))
        let occupied = Task { try await worker.pool.withSlot { try await Task.sleep(for: .seconds(60)) } }
        defer { occupied.cancel() }
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 1 }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = UUID()
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                        submission: submission, submissionHold: token)
        let failedSend = HostLinkError.unreachable("Could not send acceptance.")
        try await HostLink.exchange(with: endpoint, key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { link in
            try await link.send(.operation(.monitorSubmission(submission.id, hold: token)))
            guard case .completed = try await link.receive() else { throw HostLinkError.unexpectedReply }
            try await host.pool.withSlot {
                try await host.dispatch(operation, from: shown.id, includingManagedMacs: true, allowRuntimeDownload: false,
                    next: { throw HostLinkError.unexpectedReply }, reply: { answer in
                        guard case .operation(.busy) = answer else { throw HostLinkError.unexpectedReply }
                    })
                let directory = await host.pool.directory
                let waiters = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("waiter-") }
                try #require(waiters.count == 1)
                occupied.cancel()
                _ = await occupied.result
                for attempt in 0..<2 {
                    try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
                    await #expect(throws: failedSend) {
                        try await host.dispatch(operation, from: shown.id, includingManagedMacs: true, allowRuntimeDownload: false,
                        next: { throw HostLinkError.unexpectedReply }, reply: { answer in
                            guard case .operation(.accepted) = answer else { throw HostLinkError.unexpectedReply }
                            if attempt == 0 {
                                try await host.dispatch(operation, from: shown.id, includingManagedMacs: false, allowRuntimeDownload: false,
                                    next: { throw HostLinkError.unexpectedReply }, reply: { answer in
                                        guard case .operation(.dispatchInProgress) = answer else { throw HostLinkError.unexpectedReply }
                                    })
                            }
                            throw failedSend
                        })
                    }
                    let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("waiter-") }
                    #expect(remaining == waiters)
                    let queued = await host.operations.history.report().runs
                    #expect(queued.map(\.state) == [.queued])
                    #expect(queued.first?.runnerID == nil)
                }
            }
        }
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func aClientReleasesItsWaiterWhenDiscoveryKeepsFailing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clientActivity = RunActivityCounter()
        let coordinatorActivity = RunActivityCounter()
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root, activities: coordinatorActivity)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let checkout = try await Checkout.containing(directory)
        let attempts = Mutex(0)
        @Sendable func submit(failingWith failure: HostLinkError) async throws -> Int32 {
            try await RemoteOperationClient.run(
                ["build"], in: checkout, host: shown, outputDirectory: root.appending(path: "Output"),
                endpoint: { _ in
                    #expect(clientActivity.active == 1)
                    if try await host.pool.status()?.waitingJobCount == 1 {
                        #expect(coordinatorActivity.active == 1)
                        attempts.withLock { $0 += 1 }
                        throw failure
                    }
                    return endpoint
                }, dispatchRetryTimeout: .milliseconds(1500), beginActivity: clientActivity.begin
            ) { _ in }
        }
        try await host.pool.withSlot {
            try await HostLink.within(.seconds(10)) {
                let error = await #expect(throws: RemoteOperationFailure.self) {
                    try await submit(failingWith: .unreachable("The endpoint is unavailable."))
                }
                #expect(error?.localizedDescription == "Could not reach a runner to continue waiting for an execution slot.")
                #expect(attempts.withLock { $0 } >= 2)
                #expect(clientActivity.started == 1 && clientActivity.active == 0)
                try await waitUntil { try await host.pool.status()?.waitingJobCount == 0 }
                try await waitUntil { coordinatorActivity.active == 0 }

                await #expect(throws: HostLinkError.localNetworkDenied) { try await submit(failingWith: .localNetworkDenied) }
                try await waitUntil { try await host.pool.status()?.waitingJobCount == 0 }
            }
        }
        await host.management.shutDown()
    }

    enum SelectionResult: Equatable, Sendable { case busy, dispatchLost, holdLost, dispatchInProgress }

    @Test(arguments: [SelectionResult.busy, .dispatchLost, .holdLost, .dispatchInProgress])
    func dispatchAndHoldFailuresDuringRunnerSelection(result expected: SelectionResult) async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        let mac = PairedMac(pairing: pairing, hostID: UUID())
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let selecting = AsyncStream<Void>.makeStream()
        let handshakes = Mutex(0)
        let clock = ManualClock()
        let retryWindow = Duration.seconds(2)
        let deadline = clock.now + retryWindow
        let (server, endpoint) = try await listener(key: pairing.symmetricKey, identity: pairing.id.uuidString) { request, reply, next in
            switch request {
            case .operation(.monitorSubmission):
                if expected == .busy {
                    let count = handshakes.withLock { count in
                        count += 1
                        return count
                    }
                    if count == 1 { throw CancellationError() }
                }
                try await reply(.completed)
                if expected == .holdLost {
                    for await _ in selecting.stream { break }
                    try await reply(.refused("The hold expired."))
                } else {
                    // Like a coordinator, keep the hold for as long as the test takes.
                    while case .operation(.keepalive) = try await next() {}
                }
            case .operation(.dispatch):
                try await reply(.operation(.dispatching))
                selecting.continuation.yield()
                switch expected {
                case .holdLost: _ = try await next()
                case .busy, .dispatchLost, .dispatchInProgress:
                    // The client must process .dispatching before the retry window expires.
                    for await cancelled in clock.cancellations.stream where cancelled == deadline { break }
                    try Task.checkCancellation()
                    clock.advance(by: retryWindow + .seconds(1))
                    if expected == .dispatchLost { throw CancellationError() }
                    try await reply(.operation(expected == .dispatchInProgress ? .dispatchInProgress : .busy))
                }
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.cancel() }
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let token = try #require(try await hold.connect(submission.id, to: mac, at: endpoint))
        let job = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                  submission: submission, submissionHold: token)
        try await HostLink.$clock.withValue(clock) {
            try #require(hold.canRetryDispatch(for: retryWindow))
            let result = await #expect(throws: HostAvailability.self) {
                try await RemoteOperationClient.exchange(.dispatch(job, allowRuntimeDownload: false), with: mac, at: endpoint, hold: hold) { _, _ in }
            }
            switch expected {
            case .holdLost:
                guard case .unavailable("The hold expired.")? = result else { throw HostLinkError.unexpectedReply }
            case .dispatchLost, .dispatchInProgress:
                try hold.check()
                guard case .retryDispatch? = result else { throw HostLinkError.unexpectedReply }
                #expect(!hold.canRetryDispatch(for: retryWindow))
            case .busy:
                try hold.check()
                guard case .busy? = result else { throw HostLinkError.unexpectedReply }
                #expect(handshakes.withLock { $0 } == 2)
                #expect(hold.canRetryDispatch(for: retryWindow))
            }
        }
    }

    private func admission(_ operation: RemoteOperation, on coordinator: PairedMac, at endpoint: NWEndpoint) async throws -> RemoteOperationEvent {
        try await HostLink.exchange(with: endpoint, key: coordinator.pairing.symmetricKey, identity: coordinator.id.uuidString) { link in
            try await link.send(.operation(.dispatch(operation, allowRuntimeDownload: false)))
            guard case .operation(.dispatching) = try await link.receive(),
                  case .operation(let event) = try await link.receive() else { throw HostLinkError.unexpectedReply }
            return event
        }
    }

    private func recordBuilds(_ operation: RemoteOperation, on host: HostSettingsModel, fasterRunner: UUID) {
        let now = Date.now
        for (mac, seconds) in [(host.management.hostID, 190.0), (fasterRunner, 72.0)] {
            host.operations.history.durations.record(.init(job: operation.durationKey, mac: mac,
                                                           startedAt: now.addingTimeInterval(-seconds), exitedAt: now))
        }
    }

    enum FastRunner: Sendable {
        case disconnected, missingRuntime, unavailable, dispatchInProgress, full
    }

    private func pairedRunner(_ worker: HostSettingsModel, for host: HostSettingsModel, state: FastRunner,
                              didRequest: @escaping @Sendable () -> Void = {}) async throws -> (PairedMac, Task<Void, any Error>) {
        worker.hostState = .running
        let mac = try await pair(host.managedMacs, with: worker.management)
        let runner = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read): try await reply(await worker.answer(.read))
            case .operation(.monitorSubmission):
                try await reply(.completed)
                while case .operation(.keepalive) = try await next() {}
            case .operation(.startIfAvailable):
                didRequest()
                switch state {
                case .disconnected: throw CancellationError()
                case .missingRuntime: try await reply(.operation(.needsRuntimeDownload))
                case .unavailable: try await reply(.operation(.unavailable("Xcode unavailable")))
                case .dispatchInProgress: try await reply(.operation(.dispatchInProgress))
                case .full: try await reply(.operation(.busy))
                }
            default: throw HostLinkError.unexpectedReply
            }
        }
        await host.managedMacs.checkStatus(of: mac.id, at: runner.endpoint)
        return (mac, runner.task)
    }

    @Test(arguments: [FastRunner.disconnected, .missingRuntime, .unavailable, .dispatchInProgress])
    func dispatchTriesTheNextMacWhenTheFirstCannotStart(_ state: FastRunner) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(worker) }
        let requested = Mutex(false)
        let (mac, runner) = try await pairedRunner(worker, for: host, state: state) { requested.withLock { $0 = true } }
        defer { runner.cancel() }
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                        submission: .init(id: UUID(), requestedAt: .now))
        recordBuilds(operation, on: host, fasterRunner: mac.id)
        let result = try await admission(operation, on: shown, at: endpoint)
        #expect(requested.withLock { $0 })
        guard case .accepted(_, _, "Managed") = result else {
            Issue.record("Expected immediate admission, got \(result)")
            return
        }
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func dispatchRequestsARuntimeDownloadEvenWhenAnotherRunnerIsBusy() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        let missing = managedMac(named: "Missing", at: root.appending(path: "Missing"))
        let full = managedMac(named: "Full", at: root.appending(path: "Full"))
        defer { await closeAuditLogs(missing, full) }
        let (first, download) = try await pairedRunner(missing, for: host, state: .missingRuntime)
        defer { download.cancel() }
        let requested = Mutex(false)
        let (second, busy) = try await pairedRunner(full, for: host, state: .full) { requested.withLock { $0 = true } }
        defer { busy.cancel() }
        let now = Date.now
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: now)
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let arguments = ["--simulator-runtime=com.apple.CoreSimulator.SimRuntime.iOS-27-0",
                         "--simulator-device-type=com.apple.CoreSimulator.SimDeviceType.iPhone-17"]
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "",
                                        command: .xcode(.init(.test, arguments: arguments)), submission: submission, submissionHold: token)
        recordBuilds(operation, on: host, fasterRunner: second.id)
        host.operations.history.durations.record(.init(job: operation.durationKey, mac: first.id,
                                                       startedAt: now.addingTimeInterval(-50), exitedAt: now))
        let result = try await admission(operation, on: shown, at: endpoint)
        #expect(requested.withLock { $0 })
        guard case .needsRuntimeDownload = result else {
            Issue.record("Expected a runtime download, got \(result)")
            return
        }
        await missing.management.shutDown()
        await full.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test(arguments: [false, true])
    func directRunsPreferTheFastestAvailableRunner(full: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        let worker = managedMac(named: "Fast", at: root.appending(path: "Fast"))
        defer { await closeAuditLogs(host, worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        host.hostState = .running
        worker.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))

        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: .now)
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                        submission: submission, submissionHold: token)
        recordBuilds(operation, on: host, fasterRunner: paired.id)
        if full {
            try await worker.pool.withSlot {
                let result = try await admission(operation, on: shown, at: endpoint)
                guard case .accepted(_, _, "Managed") = result else {
                    Issue.record("Expected immediate admission on the slower Mac, got \(result)")
                    return
                }
                try await waitUntil { try await worker.pool.status()?.waitingJobCount == 0 }
            }
        } else {
            let result = try await admission(operation, on: shown, at: endpoint)
            guard case .accepted(_, _, "Fast") = result else {
                Issue.record("Expected the faster runner first, got \(result)")
                return
            }
        }
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
        let query = AuditQuery(event: "submission.candidate", submissionID: submission.id.uuidString)
        guard case .audit(let page) = await host.answerAudit(.list(query)) else { throw HostLinkError.unexpectedReply }
        let fast = try #require(page.events.first { $0.mac == paired.id.uuidString })
        #expect(fast.details["rank"] == "0" && fast.details["basis"] == "measured")
        #expect(fast.reason == (full ? "busy" : "selected"))
        #expect(page.events.contains { $0.reason == "selected" && $0.mac == (full ? "coordinator" : paired.id.uuidString) })
    }

    @Test func aCoordinatorDispatchesAnUncommittedCheckoutToItsNextAvailableRunner() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 101, fullName: "Owner/Project", isPrivate: false)
        let coordinatorActivity = RunActivityCounter()
        let workerActivity = RunActivityCounter()
        let clientActivity = RunActivityCounter()
        let coordinatorClock = ManualClock()
        let (host, storage, shown, endpoint, directory) = try await HostLink.$clock.withValue(coordinatorClock) {
            try await hostAndCheckout(at: root, githubRepository: repository, activities: coordinatorActivity)
        }
        defer { await closeAuditLogs(host) }
        let logs = host.installation.logsDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let workerClock = ManualClock()
        let timeout = Duration.seconds(9)
        let worker = try HostLink.$clock.withValue(workerClock) {
            managedMac(named: "Runner", at: root.appending(path: "Runner"), operationTool: try operationTool(at: root),
                       operationKeepaliveTimeout: timeout, activities: workerActivity)
        }
        defer { await closeAuditLogs(worker) }
        let workerStorage = try worker.installation.initializeStorage()
        worker.storageDidBecomeAvailable(workerStorage)
        // This fixture has no advertised package or compiler service.
        worker.operations.sharedCompilerCache = nil
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))

        let checkout = try await Checkout.containing(directory.appending(path: "App/Empty"))
        let output = root.appending(path: "Output")
        #expect(coordinatorActivity.started == 0 && workerActivity.started == 0)
        // Rotate through both idle Macs and back to the coordinator.
        for (index, expected) in [storage, workerStorage, storage].enumerated() {
            let log = Output()
            _ = try await RemoteOperationClient.run(
                ["build", "--scheme=App"], in: checkout, host: shown,
                outputDirectory: root.appending(path: "Build-\(index)"), endpoint: { _ in endpoint }
            ) { log.append($0) }
            #expect(log.text.contains("runner storage: \(expected.directory.path(percentEncoded: false))"))
            try await waitUntil { try await host.pool.status()?.activeJobCount == 0 }
            try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
            try await waitUntil { coordinatorActivity.active == 0 && workerActivity.active == 0 }
        }

        let received = Output()
        let progress = Output()
        let discoveryInterrupted = Mutex(false)
        let occupied = Task { try await worker.pool.withSlot { try await Task.sleep(for: .seconds(60)) } }
        defer { occupied.cancel() }
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 1 }
        try await host.pool.withSlot {
            let result = try await RemoteOperationClient.run(
                ["build", "--scheme=App"], in: checkout, host: shown, outputDirectory: output,
                endpoint: { _ in
                    if !occupied.isCancelled, progress.text.contains("Waiting for an eligible slot (") {
                        let interrupted = discoveryInterrupted.withLock { interrupted in
                            defer { interrupted = true }
                            return interrupted
                        }
                        if !interrupted { throw NWError.posix(.ENETDOWN) }
                        // Endpoint lookup can outlast an ordinary retry on both execution Macs.
                        coordinatorClock.advance(by: .seconds(6))
                        workerClock.advance(by: .seconds(6))
                        #expect(try await host.pool.status()?.waitingJobCount == 1)
                        #expect(try await worker.pool.status()?.waitingJobCount == 1)
                        #expect(clientActivity.active == 1 && coordinatorActivity.active == 1 && workerActivity.active == 1)
                        occupied.cancel()
                        _ = await occupied.result
                    }
                    return endpoint
                }, beginActivity: clientActivity.begin, resultStage: { _ in
                    #expect(clientActivity.active == 1 && coordinatorActivity.active == 1 && workerActivity.active == 1)
                }, progress: { progress.append(Data("\($0)\n".utf8)) }, output: { received.append($0) }
            )
            #expect(result == 3)
            #expect(clientActivity.started == 1 && clientActivity.active == 0)
            #expect(discoveryInterrupted.withLock { $0 })
            #expect(try await host.pool.status()?.waitingJobCount == 0)
            #expect(try await worker.pool.status()?.waitingJobCount == 0)
        }
        try await waitUntil { coordinatorActivity.active == 0 && workerActivity.active == 0 }
        let submissions = coordinatorActivity.started
        let viewer = PairedMacs(store: MemorySecretStore(), name: "Viewer", role: .client, browses: false)
        let shared = try await pair(viewer, with: host.management)
        try await waitForObservation { host.management.ports[shared.id] != nil }
        await viewer.checkStatus(of: shared.id, at: try local(host.management.ports[shared.id]))
        guard case .runs(let report) = try await viewer.clientReply(.runs, from: shared) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(coordinatorActivity.started == submissions)
        #expect(report.runs.map(\.runner) == ["Runner", "Managed", "Runner", "Managed"])
        #expect(report.runs.map(\.runnerID) == [paired.id, nil, paired.id, nil])
        #expect(report.runs.allSatisfy {
            $0.client == "Client" && $0.state == .failed && $0.exitCode == 3 && $0.startedAt != nil && $0.finishedAt != nil
        })
        #expect(report.runs.first?.target == "App")
        #expect(report.runs.allSatisfy { $0.compilationCache == .init(hits: 243, cacheableTasks: 268) })
        #expect(await worker.operations.history.report().runs.isEmpty)
        let restored = await RunHistory(root: host.installation.hostRoot).report()
        #expect(restored.runs.map(\.id) == report.runs.map(\.id))
        #expect(restored.runs.map(\.runnerID) == report.runs.map(\.runnerID))
        #expect(restored.runs.first?.compilationCache?.hits == 243)
        #expect(!String(decoding: try JSONEncoder().encode(report), as: UTF8.self).contains("runner storage:"))
        await host.operations.timeline.flush()
        let timeline = try String(contentsOf: logs.appending(path: "github-job-timeline.jsonl"), encoding: .utf8)
        #expect(timeline.split(separator: "\n").contains {
            $0.contains("\"event\":\"admissionEnded\"") && $0.contains("\"reason\":\"dispatchedElsewhere\"")
        })
        let stages = progress.text.split(separator: "\n").filter { !$0.hasSuffix("s elapsed)") }
        #expect(stages == ["Connecting to Managed", "Looking for an eligible runner", "Waiting for an eligible slot", "Transferring checkout to Runner",
                           "Checkout sent. Waiting for Runner to start", "Running on Runner"])
        #expect(progress.text.contains("Waiting for an eligible slot ("))
        #expect(!received.text.contains("Running on Runner"))
        #expect(received.text.contains("runner storage: \(workerStorage.directory.path(percentEncoded: false))"))
        #expect(received.text.contains("files: ../changed ../committed ../link ../untracked "))
        #expect(received.text.contains("contents: changed"))
        #expect(received.text.contains("cache namespace: 101"))
        #expect(try String(contentsOf: output.appending(path: "Job/Results.xcresult/Info.plist"), encoding: .utf8) == "the results\n")
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }

        // The coordinator can reserve a slot, but its runner volume is no longer mounted.
        try FileManager.default.removeItem(at: storage.directory)
        let rerouted = Output()
        let nextStatus = try await RemoteOperationClient.run(
            .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: root.appending(path: "Rerouted"),
            automatic: true
        ) { rerouted.append($0) }
        #expect(nextStatus == 3)
        #expect(rerouted.text.contains("runner storage: \(workerStorage.directory.path(percentEncoded: false))"))

        host.setPaused(true)
        let testing = Output()
        let clientClock = ManualClock()
        let test = Task {
            try await HostLink.$clock.withValue(clientClock) {
                try await RemoteOperationClient.run(
                    ["test"], in: checkout, host: shown, outputDirectory: output, endpoint: { _ in endpoint },
                    beginActivity: clientActivity.begin
                ) { testing.append($0) }
            }
        }
        defer { test.cancel() }
        try await waitUntil { testing.text.contains("started\n") }
        guard case .runs(let live) = try await viewer.clientReply(.runs, from: shared) else {
            throw HostLinkError.unexpectedReply
        }
        let running = try #require(live.runs.first { $0.state == .running })
        #expect(running.runnerID == paired.id)
        // The CLI keeps a quiet job alive beyond the connection's silence deadline.
        try await clientClock.waitForTimer(after: RemoteOperation.keepaliveInterval)
        workerClock.advance(by: RemoteOperation.keepaliveInterval)
        clientClock.advance(by: RemoteOperation.keepaliveInterval)
        try await workerClock.waitForTimer(after: timeout)
        workerClock.advance(by: .seconds(6))
        #expect(try await worker.pool.status()?.activeJobCount == 1)
        #expect(clientActivity.active == 1 && coordinatorActivity.active == 1 && workerActivity.active == 1)
        test.cancel()
        await #expect(throws: (any Error).self) { try await test.value }
        #expect(clientActivity.started == 2 && clientActivity.active == 0)
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
        try await waitUntil { coordinatorActivity.active == 0 && workerActivity.active == 0 }
        #expect(remoteFolders(in: workerStorage).isEmpty)

        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test func aClientReportsAnInvalidResultBundle() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try Data().write(to: directory.appending(path: "bundle-with-alias"))
        let checkout = try await Checkout.containing(directory)
        let failure = await #expect(throws: RemoteOperationFailure.self) {
            try await RemoteOperationClient.run(
                .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: root.appending(path: "Output")
            ) { _ in }
        }
        let output = root.appending(path: "Output")
        let saved = try #require(FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil).first)
        let message = try #require(failure?.message)
        #expect(message.contains("Unexpected file type in the result bundle: InfoAlias."))
        #expect(message.contains("\(saved.lastPathComponent)/results.tar"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: saved.path(percentEncoded: false)) == ["results.tar"])

        try await host.pool.configure(maximumConcurrentJobs: 1)
        let source = directory.appending(path: "Package.swift")
        try Data().write(to: source)
        let client = try pairedClient(host: shown)
        let jobs = client.clientJobs
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        await notifications.select(.failures)
        let job = jobs.submit(RunPlan(source: source, scheme: "App"), to: shown,
                              installation: .init(homeDirectory: root), endpoint: { _ in endpoint })
        await job.task?.value
        let report = await host.operations.history.report()
        var previous = try #require(report.runs.first { $0.id == job.id })
        #expect(previous.state == .succeeded)
        let measurements = host.installation.hostRoot.appending(path: "JobDurations.json")
        let records = try JSONDecoder().decode([JobDurations.Sample].self, from: Data(contentsOf: measurements))
        // The first run used .start. Only the coordinator-selected build contributes a measurement.
        #expect(records.count == 1)
        #expect(records.first?.mac == host.management.hostID)
        #expect(records.first?.startedAt == previous.startedAt)
        previous.finishedAt = nil
        previous.state = .running
        previous.exitCode = nil
        let stale = RunBrowser.Item.mac(previous, job: job)
        #expect(stale.row.status == "Could not complete run")
        #expect(!RunBrowser.Filter.succeeded.includes(stale))
        #expect(RunBrowser.Filter.failed.includes(stale))
        #expect(RunBrowser.Item.pending(job).row.status == "Could not complete run")
        jobs.trimCompleted(for: shown.id, report: report)
        let issue = try #require(job.issue)
        #expect(issue.contains("InfoAlias"))
        #expect(center.posted.map(\.id) == [job.id])
        #expect(center.posted.first?.body == "Succeeded, but there was a problem with its results.")
        #expect(job.isUnopenedFailure && client.runMenu.icon == .failure)
        #expect(client.runMenu.failures.first?.status == "Could not complete run")
        let browser = RunBrowser()
        browser.showSubmission(.mac(job.id))
        browser.show(report, selectionAtRequest: browser.selection)
        browser.filter = .failed
        #expect(browser.history(in: [], jobs: jobs.jobs).visibleID == nil)
        browser.filter = .succeeded
        let history = browser.history(in: [], jobs: jobs.jobs)
        #expect(history.visibleID == .mac(job.id))
        let item = try #require(history.current)
        #expect(item.row.status == "Success")
        #expect(item.row.issue == issue && item.row.isUnopenedFailure)
        job.isDetailVisible = true
        #expect(client.runMenu.icon == .idle)
        #expect(item.row.status == "Success")
        #expect(item.row.issue == issue && !item.row.isUnopenedFailure)
        await host.management.shutDown()
    }

    @Test func aCheckoutRelativeXcodeDefersTheDestinationCheckUntilTransfer() async throws {
        func operation(_ selection: String...) -> XcodeInvocation {
            XcodeInvocation(.test, arguments: selection + ["--destination=id=\(UUID().uuidString)"])
        }
        let multiple = XcodeInvocation(.test, arguments: ["--destination=platform=macOS", "--", "-destination", "id=\(UUID().uuidString)"])
        await #expect(throws: RemoteOperationFailure.self) {
            try await multiple.checkDestination(savedXcode: nil, allowRuntimeDownload: false)
        }
        try await operation("--developer-directory", "").checkDestination(savedXcode: nil, allowRuntimeDownload: false)
        await #expect(throws: RemoteOperationFailure.self) {
            try await operation("--environment=DEVELOPER_DIR=").checkDestination(savedXcode: nil, allowRuntimeDownload: false)
        }
    }

    @Test func aRunnerWithoutXcodeAccessDeclinesMacOSTestsBeforeTransfer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, storage, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        defer { await host.management.shutDown() }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1))
        await host.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        let test = XcodeInvocation(.test, arguments: ["--destination=platform=macOS,arch=arm64"])
        func request(_ build: XcodeInvocation) -> RemoteOperation {
            RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(build))
        }
        let reason = try #require(host.macOSTestUnavailableReason(for: test))
        guard case .unavailable(reason) = try await admission(request(test), on: shown, at: endpoint) else {
            throw HostLinkError.unexpectedReply
        }
        guard case .refused(reason) = try await HostLink.send(.operation(.start(request(test))), to: endpoint,
            key: shown.pairing.symmetricKey, identity: shown.id.uuidString) else { throw HostLinkError.unexpectedReply }
        #expect(host.macOSTestUnavailableReason(for: .init(.test)) == reason)
        #expect(host.macOSTestUnavailableReason(for: .init(.test, arguments: ["--simulator-runtime=iOS"])) == nil)
        let simulator = "--destination=platform=iOS Simulator"
        #expect(host.macOSTestUnavailableReason(for: .init(.test, arguments: [simulator])) == nil)
        #expect(host.macOSTestUnavailableReason(for: .init(.test, arguments: [simulator, "--", "-destination", "platform=macOS"])) == reason)
        #expect(host.macOSTestUnavailableReason(for: .init(.buildForTesting)) == nil)
        guard case .accepted = try await admission(request(.init(.build)), on: shown, at: endpoint) else {
            throw HostLinkError.unexpectedReply
        }
        await host.refreshXcodeStorageAccess(in: storage) { _, _, _ in .exited(0) }
        #expect(host.macOSTestUnavailableReason(for: test) == nil)

        let worker = managedMac(named: "Fast", at: root.appending(path: "Fast"))
        defer { await closeAuditLogs(worker) }
        defer {
            await worker.management.shutDown()
            await host.managedMacs.shutDown()
        }
        let workerStorage = try worker.installation.initializeStorage()
        worker.storageDidBecomeAvailable(workerStorage)
        worker.hostState = .running
        try await worker.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1))
        await worker.refreshXcodeStorageAccess(in: workerStorage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))
        recordBuilds(request(test), on: host, fasterRunner: paired.id)
        for expected in ["Managed", "Fast"] {
            var operation = request(test)
            operation.submission = .init(id: UUID(), requestedAt: .now)
            guard case .accepted(_, _, expected) = try await admission(operation, on: shown, at: endpoint) else {
                throw HostLinkError.unexpectedReply
            }
            await worker.refreshXcodeStorageAccess(in: workerStorage) { _, _, _ in .exited(0) }
        }
    }

    @Test func aRunnerRefusesAnOperationWhileItIsPausedOrItsStorageIsMissing() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        let checkout = try await Checkout.containing(directory)
        host.setPaused(true)
        await #expect(throws: HostLinkError.refused("Managed is paused and takes no new jobs.")) {
            try await RemoteOperationClient.run(
                .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: root.appending(path: "Output")
            ) { _ in }
        }
        host.setPaused(false)
        // As when the volume that holds the storage is not mounted.
        try FileManager.default.removeItem(at: storage.directory)

        await #expect(throws: HostLinkError.refused("\(HostPane.macName)'s storage is not available at \(storage.directory.path(percentEncoded: false)).")) {
            try await RemoteOperationClient.run(
                .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: root.appending(path: "Output")
            ) { _ in }
        }
        host.hostState = .running
        let slots = await host.readRunnerSlots()
        #expect(slots.state == "unavailable")
        #expect(slots.reason?.contains(storage.directory.path(percentEncoded: false)) == true)
        #expect(HostSettingsReport(host).runnerSlots == slots)
        #expect(HostSettingsReport(host).runnerUnavailableReason == slots.reason)
        #expect(serviceWindow(host).sidebarGroups.last?.rows.last?.status?.warning == slots.reason)
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await host.pool.withSlot {
            let failure = await #expect(throws: HostAvailability.self) {
                try await RemoteOperationClient.run(.xcode(.init(.test)), in: checkout, on: shown, at: endpoint,
                                                    outputDirectory: root.appending(path: "Output"), automatic: true) { _ in }
            }
            guard case .unavailable(let message) = failure else { Issue.record("Missing storage reported as busy"); return }
            #expect(message.contains(storage.directory.path(percentEncoded: false)))
        }
        #expect(!FileManager.default.fileExists(atPath: storage.directory.path(percentEncoded: false)))

        try FileManager.default.createDirectory(at: storage.directory, withIntermediateDirectories: true)
        _ = try host.installation.initializeStorage()
        let pool = host.pool
        try await pool.configureHosted(.init(maximumConcurrentJobs: 2, macOSJobs: 3, checkJobs: 1))
        try await pool.withSlot {
            var waiters: [HostExecutionPool.WaitingJob] = []
            for _ in 0..<12 { waiters.append(try await pool.enqueue(requestedAt: Date())) }
            defer { withExtendedLifetime(waiters) {} }

            let coordinator = try FileHandle(forUpdating: pool.directory.appending(path: "pool.lock"))
            defer { try? coordinator.close() }
            // A process that another test starts holds a copy of the lock that `enqueue` released until it runs its program.
            try await waitUntil { flock(coordinator.fileDescriptor, LOCK_EX | LOCK_NB) == 0 }

            await host.refreshPoolStatus()
            guard case .macs(let inventory) = try await HostLink.send(.macs(.listRunners), to: endpoint,
                key: shown.pairing.symmetricKey, identity: shown.id.uuidString) else {
                Issue.record("The coordinator did not return its runners.")
                return
            }
            let runner = try #require(inventory.runnerMacs.first)
            let slots = runner.slots
            #expect(slots.state == "available" && slots.available == 4 && slots.limit == 6)
            #expect(slots.active == 1 && slots.waiting == 12)
            #expect(slots.workloads?.map(\.limit) == [2, 3, 1])
            #expect(HostControl.Runners.summary(runner).contains("Simulator  1 of 2 in use · 12 waiting"))
            #expect(await MainActor.run { HostSettingsReport(host).runnerSlots } == slots)
        }
        await host.management.shutDown()
    }

    @Test func aRunnerStopsAnOperationWhenTheClientLeaves() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let activities = RunActivityCounter()
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root, activities: activities)
        defer { await closeAuditLogs(host) }
        let checkout = try await Checkout.containing(directory)
        let outputDirectory = root.appending(path: "Output")

        let received = Output()
        let test = Task {
            try await RemoteOperationClient.run(
                .xcode(.init(.test)), in: checkout, on: shown, at: endpoint, outputDirectory: outputDirectory
            ) { received.append($0) }
        }
        try await waitUntil { received.text.contains("started\n") }
        #expect(activities.active == 1)
        #expect(received.text.contains("folder: 0\n"))
        let runningFolders = remoteFolders(in: storage)
        let recovering = managedMac(at: root)
        defer { await closeAuditLogs(recovering) }
        recovering.storageDidBecomeAvailable(storage)
        await recovering.operations.recoverLeftovers()
        #expect(remoteFolders(in: storage) == runningFolders)

        // A second operation on the repository gets a folder of its own while the first one runs.
        let overlapping = Output()
        _ = try await RemoteOperationClient.run(
            .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: outputDirectory
        ) {
            #expect(activities.active == 2)
            overlapping.append($0)
        }
        #expect(overlapping.text.contains("folder: 1\n"))
        try await waitUntil { activities.active == 1 }
        #expect(activities.started == 2)

        test.cancel()
        await #expect(throws: (any Error).self) { try await test.value }
        let stopped = root.appending(path: "Home/Library/Application Support/XcodeRunnerKit/stopped")
        try await waitUntil { FileManager.default.fileExists(atPath: stopped.path(percentEncoded: false)) }
        try await waitUntil { activities.active == 0 }
        #expect(remoteFolders(in: storage).isEmpty)

        await host.management.shutDown()
    }

    @Test func aForwardedOperationSurvivesBriefSilenceAndStopsWhenKeepalivesExpire() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinatorActivity = RunActivityCounter()
        let workerActivity = RunActivityCounter()
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root, activities: coordinatorActivity)
        defer { await closeAuditLogs(host) }
        let clock = ManualClock()
        let timeout = Duration.seconds(8)
        let worker = try HostLink.$clock.withValue(clock) {
            managedMac(named: "Runner", at: root.appending(path: "Runner"), operationTool: try operationTool(at: root),
                       operationKeepaliveTimeout: timeout, activities: workerActivity)
        }
        defer { await closeAuditLogs(worker) }
        let storage = try worker.installation.initializeStorage()
        worker.storageDidBecomeAvailable(storage)
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        host.setPaused(true)
        let paired = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: paired.id, at: try local(worker.management.managementPort))
        try Data().write(to: worker.installation.hostRoot.appending(path: "spawn-detached"))
        let logs = worker.installation.logsDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)

        let operation = RemoteOperation(repository: "test", name: "Project", directory: "", command: .xcode(.init(.test)))
        let started = Output()
        let detachedPID = worker.installation.hostRoot.appending(path: "detached-pid")
        try await RemoteOperationClient.exchange(.dispatch(operation, allowRuntimeDownload: false), with: shown, at: endpoint) { accepted, link in
            guard case .operation(.accepted(_, _, "Runner")) = accepted else { throw HostLinkError.unexpectedReply }
            #expect(coordinatorActivity.active == 1 && workerActivity.active == 1)
            // An empty tar archive is enough for the fixture tool.
            try await link.send(.operation(.files(Data(repeating: 0, count: 1024))))
            try await link.send(.operation(.filesEnd))
            while !started.text.contains("started\n") {
                guard case .operation(.output(let data, _)) = try await link.receive() else { throw HostLinkError.unexpectedReply }
                started.append(data)
            }
            try await waitUntil { FileManager.default.fileExists(atPath: detachedPID.path) }
            let consequence = await worker.management.stopManagementConsequence
            #expect(consequence.hasPrefix("1 run will stop."))
            let pid = try #require(Int32(String(contentsOf: detachedPID, encoding: .utf8)))
            #expect(getpgid(pid) == pid)
            try await clock.waitForTimer(after: timeout)
            clock.advance(by: .seconds(4))
            try await link.send(.operation(.keepalive))
            try await clock.waitForTimer(after: timeout)
            // Past the original deadline, but still within the interval renewed by the message.
            clock.advance(by: .seconds(5))
            #expect(try await worker.pool.status()?.activeJobCount == 1)

            // Leave the socket open but stop sending keepalives.
            clock.advance(by: .seconds(3))
            let failure = try await HostLink.within(.seconds(12), link.receive)
            guard case .refused("Lost contact with the paired Mac.") = failure else {
                throw HostLinkError.unexpectedReply
            }
            try await HostLink.within(.seconds(5)) {
                try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
                try await waitUntil { kill(pid, 0) == -1 && errno == ESRCH }
            }
        }
        try await waitUntil { coordinatorActivity.active == 0 && workerActivity.active == 0 }
        #expect(remoteFolders(in: storage).isEmpty)
        #expect(!worker.management.stopManagementConsequence.contains("will stop"))
        await worker.operations.timeline.flush()
        let timeline = try String(contentsOf: logs.appending(path: "github-job-timeline.jsonl"), encoding: .utf8)
        #expect(timeline.contains("\"reason\":\"keepaliveExpired\""))
        await worker.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test(arguments: [false, true])
    func aCommandWithIncompleteResultsStopsTheRemainingChild(invalidResults: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        for name in ["spawn-detached", "exit-with-detached"] {
            try Data().write(to: host.installation.hostRoot.appending(path: name))
        }
        if invalidResults {
            try Data().write(to: host.installation.hostRoot.appending(path: "invalid-detached-result"))
        }
        let operation = RemoteOperation(repository: "test", name: "Project", directory: "", command: .xcode(.init(.test)))
        let detachedPID = host.installation.hostRoot.appending(path: "detached-pid")
        let pid = try await RemoteOperationClient.exchange(.dispatch(operation, allowRuntimeDownload: false), with: shown, at: endpoint) { _, link in
            try await link.send(.operation(.files(Data(repeating: 0, count: 1024))))
            try await link.send(.operation(.filesEnd))
            while true {
                switch try await link.receive() {
                case .operation(.output): continue
                case .operation(.exited(3, _, _)):
                    let pid = try #require(Int32(String(contentsOf: detachedPID, encoding: .utf8)))
                    if invalidResults {
                        guard case .refused(let reason) = try await link.receive(), reason.contains("Invalid.xcresult") else {
                            throw HostLinkError.unexpectedReply
                        }
                    } else {
                        #expect(getpgid(pid) == pid)
                        // Close the connection while the runner still expects to send and acknowledge results.
                    }
                    return pid
                default: throw HostLinkError.unexpectedReply
                }
            }
        }
        try await HostLink.within(.seconds(5)) {
            try await waitUntil { try await host.pool.status()?.activeJobCount == 0 }
            try await waitUntil { kill(pid, 0) == -1 && errno == ESRCH }
        }
        await host.management.shutDown()
    }

    @Test func refusingAnInvalidCheckoutReleasesTheSlotWithoutAnAcknowledgement() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let operation = RemoteOperation(repository: "test", name: "Project", directory: "", command: .xcode(.init(.build)))
        try await RemoteOperationClient.exchange(.dispatch(operation, allowRuntimeDownload: false), with: shown, at: endpoint) { accepted, link in
            guard case .operation(.accepted) = accepted else { throw HostLinkError.unexpectedReply }
            try await link.send(.operation(.files(Data("Not a tar archive.".utf8))))
            try await link.send(.operation(.filesEnd))
            guard case .refused(let reason) = try await link.receive(), reason.contains("could not unpack the checkout") else {
                throw HostLinkError.unexpectedReply
            }
            try await HostLink.within(.seconds(5)) {
                try await waitUntil { try await host.pool.status()?.activeJobCount == 0 }
            }
        }
        await host.management.shutDown()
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
        for request in [HostLinkRequest.packageData(data), .compilerCache(.upload(object, data))] {
            #expect(request.isChunk)
            try await messages.send(request, isChunk: request.isChunk)
            let header = try await connection.receive(exactly: 4).content
            let count = header.reduce(0) { $0 << 8 | Int($1) }
            let bytes = try await connection.receive(exactly: count).content
            #expect(bytes.count < data.base64EncodedData().count)
            let answer = try PropertyListDecoder().decode(HostLinkReply.self, from: bytes)
            switch (request, answer) {
            case (.packageData, .packageData(let returned)),
                 (.compilerCache(.upload), .compilerCache(.data(let returned?))):
                #expect(returned == data)
            default: Issue.record("Expected the uploaded payload.")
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
}

/// Installs that a managed runner ran, each leaving a runner managed by the service as the installer does.
private actor Installs {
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

final class RunActivityCounter: Sendable {
    private let counts = Mutex((started: 0, ended: 0))

    var started: Int { counts.withLock { $0.started } }
    var active: Int { counts.withLock { $0.started - $0.ended } }

    func begin() -> () -> Void {
        counts.withLock { $0.started += 1 }
        return { self.counts.withLock { $0.ended += 1 } }
    }
}

/// An operation's output as the paired Mac received it.
private final class Output: Sendable {
    private let data = Mutex(Data())

    func append(_ output: Data) { data.withLock { $0.append(output) } }

    var text: String { data.withLock { String(decoding: $0, as: UTF8.self) } }
}
