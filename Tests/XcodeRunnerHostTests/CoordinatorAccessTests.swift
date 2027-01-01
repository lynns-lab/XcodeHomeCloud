@testable import CompilerCacheKit
import ComputeKit
import CryptoKit
import DistributionKit
import Foundation
import Network
import RunnerBuildKit
import SecretsManagerKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
@testable import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp
@testable import XcodeRunnerCLI

extension HostPairingTests {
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
        let model = OverviewModel(coordinator: .remote(pairing, shown), pane: .buildSettings)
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
        let workspace = ClientWindowModel(pairing: other)
        #expect(workspace.sidebarGroups.last?.rows.map(\.title) == ["Macs & Access"])
        workspace.start()
        defer { workspace.stop() }
        let overview = try #require(workspace.panes?.environments)
        #expect(second.accessReport?.access == .developer)
        #expect(second.accessReport?.macs == initial.macs)
        #expect(try await second.access(.list).macs == initial.macs)
        workspace.pane = .settings(.access)
        #expect(workspace.shownPane == .settings(.access))
        overview.setAccess(.developer, for: admin.id)
        #expect(!overview.changingAccess)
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
        #expect(workspace.sidebarGroups.last?.title == "Administration")
        workspace.pane = .settings(.access)
        overview.setAccess(.developer, for: developer.id)
        try await waitUntil { overview.accessError != nil }
        #expect(overview.keychain.changeError == nil && !overview.keychain.loaded)
        workspace.pane = .settings(.releaseKeys)
        try await waitUntil { overview.keychain.canEdit }
        _ = try await second.releaseKeys(.list)
        overview.keychain.editor = ReleaseKeyEditorDraft()
        overview.keychain.showingCloud = true
        _ = try await source.access(.set(developer.id, .developer))
        #expect(owner.accessReport?.macs.first { $0.id == developer.id }?.access == .developer)
        await other.checkStatus(of: developer.id, at: endpoint)
        try await waitUntil { !overview.keychain.canEdit }
        #expect(overview.keychain.editor == nil && !overview.keychain.showingCloud)
        #expect(workspace.shownPane == .runs)
        #expect(workspace.sidebarGroups.last?.rows.map(\.title) == ["Macs & Access"])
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
        let model = OverviewModel(coordinator: .remote(pairing, shown), pane: .buildSettings)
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
        #expect(model.selectedKeyID == entry.id)
        #expect(model.selectedKey?.name == "Release")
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
        try await waitUntil { model.selectedKey?.name == "Updated" }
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

    @Test func stoppingWhileVerifyingARepositoryDefersTheCheckout() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = GitHubRepository(id: 101, fullName: "Owner/Project", isPrivate: true, visibility: "private")
        let verification = AsyncStream<Void>.makeStream()
        let response = AsyncStream<Void>.makeStream()
        defer { response.continuation.finish() }
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[]}"#),
            .init(path: "/repositories/101", body: #"{"id":101,"full_name":"Owner/Project","private":true,"visibility":"private"}"#,
                  beforeReply: {
                      verification.continuation.yield()
                      for await _ in response.stream {}
                  })
        ])
        let client = await transport.client
        let credentials = MemorySecretStore()
        try credentials.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "Owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let (host, _, shown, endpoint, _) = try await hostAndCheckout(at: root, githubRepository: repo, github: { installation in
            GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                               client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: credentials))
        }, repositoryStore: { _ in MemorySecretStore() })
        defer {
            await host.management.shutDown()
            await closeAuditLogs(host)
        }
        await host.github.restore()
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let hold = RemoteOperationClient.SubmissionHold()
        defer { hold.close() }
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let token = try await hold.connect(submission.id, to: shown, at: endpoint)
        let operation = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .xcode(.init(.build)),
                                        submission: submission, submissionHold: token, githubRepository: repo.fullName,
                                        repositoryEnvironment: .init(repo))
        let attempt = Task {
            defer { verification.continuation.finish() }
            return try await admission(operation, on: shown, at: endpoint)
        }
        defer { attempt.cancel() }
        for await _ in verification.stream {
            host.hostState = .stopping
            await host.github.shutDown()
            response.continuation.finish()
            break
        }
        guard case .dispatchInProgress = try await attempt.value else { throw HostLinkError.unexpectedReply }
        #expect(host.hostState == .stopping)
        #expect(try await host.pool.status()?.activeJobCount == 0)
        // An unbound CLI selection must also be deferred until the replacement coordinator can resolve it.
        var named = operation
        named.repositoryEnvironment = .init(commandLine: repo.fullName)
        guard case .dispatchInProgress = try await admission(named, on: shown, at: endpoint) else {
            throw HostLinkError.unexpectedReply
        }
    }

    @Test func developmentSigningWaitEndsOnTimeoutOrCancellation() async throws {
        let service = try NativeSigningSocket()
        do {
            _ = try await KeyClient.prepareDevelopmentSigning(at: service.path, timeout: .milliseconds(50))
            Issue.record("The runner did not answer the signing request.")
        } catch {
            #expect(XcodeBuildFailure(underlyingError: error).localizedDescription.contains("Timed out waiting for development signing"))
        }
        let waiting = try NativeSigningSocket()
        let task = Task { try await KeyClient.prepareDevelopmentSigning(at: waiting.path, timeout: .seconds(2)) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        withExtendedLifetime((service, waiting)) {}
    }

    @Test func developmentSigningIsBoundToTheSelectedMacAndLiveTest() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 101, fullName: "Owner/Project", isPrivate: true, visibility: "private")
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories",
                  body: #"{"repositories":[{"id":101,"full_name":"Owner/Project","owner":{"id":42},"private":true,"visibility":"private"}]}"#),
            .init(path: "/repositories/101", body: #"{"id":101,"full_name":"Owner/Project","private":true,"visibility":"private"}"#)
        ])
        let client = await transport.client
        let credentials = MemorySecretStore()
        try credentials.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "Owner"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        let (host, _, shown, _, _) = try await hostAndCheckout(at: root, githubRepository: .init(id: repository.id, fullName: repository.fullName), github: { installation in
            GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                               client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: credentials))
        })
        defer { await host.management.shutDown(); await closeAuditLogs(host) }
        let localKeys = MemorySecretStore()
        host.releaseKeys = ReleaseKeychain(store: MemorySecretStore(), localStore: localKeys)
        let (key, material) = try await host.releaseKeys.addDevelopmentFixture()
        let grant = KeyGrant(.development, repository: repository)
        let report = try await host.releaseKeys.answer(.grant(key.id, key.revision, grant, login: "")) { [repository] }
        let granted = try #require(report.keys.first)
        let submission = UUID()
        host.github.startRestoring()
        var operation = RemoteOperation(repository: "Project", name: "Project", directory: "",
                                        command: .xcode(.init(.test)), submission: .init(id: submission, requestedAt: .now),
                                        githubRepository: repository.fullName)
        operation.command = .xcode(.init(.test, arguments: ["--destination=name=My Mac"]))
        let offer = try #require(await host.registerDevelopmentTests(operation, from: shown.id, on: nil))
        let id = offer.id
        #expect(host.developmentTests[id]?.repository.id == repository.id)
        #expect(try await host.developmentSigning(for: .paired(id), on: nil) == material)
        guard case .audit(let page) = await host.answerAudit(.list(.init(category: "signing", submissionID: submission.uuidString))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(page.events.contains { $0.event == "signing.development" && $0.outcome == "authorized" })
        operation.command = .xcode(.init(.test, arguments: ["--package=Modules"]))
        #expect(await host.registerDevelopmentTests(operation, from: shown.id, on: nil) == nil)
        await #expect(throws: HostLinkError.self) { try await host.developmentSigning(for: .paired(id), on: UUID()) }
        let missing = UUID()
        let attempt = DevelopmentSigningJob.actions(repository: 101, runner: 1, dispatch: missing, workerObserved: true)
        await #expect(throws: HostLinkError.self) { try await host.developmentSigning(for: attempt, on: nil) }
        guard case .audit(let refused) = await host.answerAudit(.list(.init(dispatchID: missing.uuidString))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(refused.events.contains { $0.outcome == "refused" && $0.reason == "assignmentMissing" })

        _ = try await host.releaseKeys.answer(.revoke(granted.id, granted.revision, grant.id)) { [repository] }
        operation.command = .xcode(.init(.test))
        #expect(await host.registerDevelopmentTests(operation, from: shown.id, on: nil) == nil)
        let saved = try #require(localKeys.read())
        try localKeys.write(Data("unreadable".utf8))
        #expect(await host.registerDevelopmentTests(operation, from: shown.id, on: nil) == nil)
        try localKeys.write(saved)
        let service = try NativeSigningSocket()
        async let _: Void = service.serveDevelopment({ .paired(id) }, on: host, coordinator: nil, runner: "Mac")
        func requestSigning(_ path: String) async throws {
            let session = try await KeyClient.prepareDevelopmentSigning(at: path)
            #expect(session.profiles == nil)
            try await session.finish()
        }
        do {
            try await requestSigning(service.path)
            Issue.record("The revoked permission allowed signing.")
        } catch {
            #expect(XcodeBuildFailure(underlyingError: error).localizedDescription.contains("Check Release Keys on the coordinator"))
        }
        guard case .audit(let revoked) = await host.answerAudit(.list(.init(category: "signing", submissionID: submission.uuidString))) else {
            throw HostLinkError.unexpectedReply
        }
        #expect(revoked.events.contains { $0.outcome == "refused" && $0.reason == "permissionRevoked" })
        host.developmentTests[id] = nil
        await #expect(throws: (any Error).self) { try await requestSigning(service.path) }
    }

    @Test func repositoryEnvironmentStaysOnTheCoordinatorUntilAnOptedInRun() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 101, fullName: "Owner/Project", isPrivate: true, visibility: "private")
        let record = #"{"id":101,"full_name":"Owner/Project","owner":{"id":42},"private":true,"visibility":"private"}"#
        let listing: [GitHubTestTransport.Reply] = [
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: "{\"repositories\":[\(record)]}"),
        ]
        let transport = GitHubTestTransport(listing + [
            .init(path: "/user", body: #"{"id":1,"login":"RenamedOwner"}"#),
            .init(path: "/user", body: #"{"id":1,"login":"RenamedOwner"}"#),
            .init(path: "/repositories/101", body: #"{"default_branch":"develop"}"#),
            .init(path: "/repositories/101", body: #"{"default_branch":"develop"}"#),
        ] + listing + listing + listing + [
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
        closedPanes.environments.selectedRepositoryID = repository.id
        closed.start()
        closed.pane = .settings(.repositories(.privateRunners))
        closed.stop()

        let window = serviceWindow(host, pane: .repositories(.privateRunners))
        let environments = try #require(window.panes?.environments)
        environments.selectedRepositoryID = repository.id
        window.start()
        // The repository list reloads alongside the selected environment on open, refresh and activation.
        try await waitUntil { environments.repositoryEnvironment != nil && !host.github.isLoadingRepositories }
        #expect(closedPanes.environments.repositoryEnvironment == nil)
        #expect(window.title == "Repositories")
        let detail = try #require(environments.repositoryEnvironment)
        #expect(detail.section == .overview)
        #expect(detail.entries == nil && !environments.keychain.loaded)
        let chosen = UUID()
        detail.preferredKey = chosen
        #expect(detail.takePreferredKey() == chosen)
        #expect(detail.takePreferredKey() == nil)
        detail.section = .entries
        try await waitUntil { detail.entries?.loaded == true }
        detail.kind = .variable
        try await waitUntil { detail.entries?.entries.first?.value == "test-region" }
        detail.entries?.selection = "REGION"
        let list = try #require(window.panes?.repositories(.privateRunners))
        list.query = "no matching repository"
        try await waitUntil { detail.entries?.loaded == false }
        _ = try await edit(.variable, .set("REGION", "changed", replacing: true))
        window.refresh()
        #expect(detail.entries?.loaded == false)
        list.query = ""
        try await waitUntil { detail.entries?.entries.first?.value == "changed" && !host.github.isLoadingRepositories }
        _ = try await edit(.variable, .set("REGION", "test-region", replacing: true))
        window.becameActive()
        try await waitUntil { detail.entries?.entries.first?.value == "test-region" && !host.github.isLoadingRepositories }
        window.pane = .settings(.github)
        window.pane = .settings(.repositories(.privateRunners))
        #expect(window.panes?.environments.selectedRepositoryID == repository.id)
        #expect(window.panes?.environments.repositoryEnvironment?.entries?.selection == "REGION")
        window.stop()
        await #expect(throws: HostSettingsError.self) { try await edit(.variable, .set("API_KEY", "shadow", replacing: false)) }

        let checkout = try await Checkout.containing(directory.appending(path: "App/Empty"))
        func run(_ name: RepositoryEnvironmentSelection?, id: UUID = UUID()) async throws -> String {
            let log = Output()
            let output = root.appending(path: UUID().uuidString)
            _ = try await RemoteOperationClient.run(
                ["build", "--scheme=App"], in: checkout, host: granted, outputDirectory: output, repositoryEnvironment: name,
                endpoint: { _ in grantEndpoint }, submissionID: id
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
        let refusedName = UUID()
        try host.github.saveSelection([])
        await #expect(throws: (any Error).self) {
            try await run(.init(commandLine: "owner/project"), id: refusedName)
        }
        guard case .audit(let audit) = await host.answerAudit(.list(.init(category: "secrets"))) else {
            throw HostLinkError.unexpectedReply
        }
        let changes = audit.events.filter { $0.details["item"] == "API_KEY" }
        #expect(Set(changes.compactMap { $0.details["action"] }) == ["create", "replace", "remove"])
        #expect(changes.allSatisfy { $0.actor == granted.id.uuidString && $0.details["store"] == "coordinator" })
        #expect(audit.events.contains { $0.event == "secrets.planningVariables" && $0.mac == paired.id.uuidString })
        let access = audit.events.filter { $0.event == "secrets.values" }
        let rejected = try #require(access.first { $0.outcome == "refused" && $0.details["submissionID"] == refusedName.uuidString })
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
        let model = OverviewModel(coordinator: .remote(pairing, shown), pane: .buildSettings)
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
}
