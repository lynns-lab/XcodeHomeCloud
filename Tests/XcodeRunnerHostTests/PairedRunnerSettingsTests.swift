import AppKit
import CompilerCacheKit
import ComputeKit
import Darwin
import DistributionKit
import Foundation
import Network
import Observation
import ParameterStoreKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    @Test func aPrivateCompilerOfferWaitsForItsFirstRunnerInventory() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostID = UUID()
        let management = MemorySecretStore()
        try management.write(JSONEncoder().encode(HostManagement.Record(hostID: hostID)))
        let workerID = UUID()
        let mac = PairedMac(pairing: .init(id: workerID, name: "Worker", key: Data(repeating: 1, count: 32)), hostID: UUID(),
            clientGrant: .init(managementID: workerID, coordinatorID: hostID, generation: UUID(), id: UUID(), key: Data(repeating: 2, count: 32)))
        let peers = MemorySecretStore()
        try peers.write(JSONEncoder().encode([mac]))
        let host = managedMac(store: management, at: root, managedStore: peers, github: { installation in
            let client = GitHubClient { _ in throw URLError(.badURL) }
            return GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: MemorySecretStore()))
        })
        defer { await closeAuditLogs(host) }
        await host.github.restore()
        let offer = HostLinkRequest.compilerCache(.offer(.init(repository: 1, owner: 2, isPublic: false), []))
        #expect(host.managedMacs.allowsCompilerCache(.offer(.init(repository: 1, owner: 2, isPublic: false), []), from: mac.pairing))
        await #expect(throws: CancellationError.self) {
            try await host.managedMacs.answerPackageRequest(offer, from: mac.pairing,
                reply: { _ in Issue.record("An unknown runner inventory acknowledged a private contribution") }, next: { .packageEnd })
        }
        let state = try #require(host.managedMacs.settings(of: mac.id))
        state.show(HostSettingsReport(host))
        try await host.managedMacs.answerPackageRequest(offer, from: mac.pairing, reply: { answer in
            guard case .refused = answer else { throw HostLinkError.unexpectedReply }
        }, next: { .packageEnd })
    }

    enum CompilerHandoff: CaseIterable { case recover, repositoryRestoration, refusal, acknowledgedDisconnect, cancel, timeout }

    @Test(arguments: CompilerHandoff.allCases)
    func compilerContributionRetriesOnlyBeforeAcknowledgment(handoff scenario: CompilerHandoff) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(named: "Coordinator", at: root.appending(path: "Coordinator"), github: { installation in
            let client = GitHubClient { _ in throw URLError(.badURL) }
            return GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: MemorySecretStore()))
        })
        let runner = managedMac(named: "Runner", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(host, runner) }
        defer { await host.managedMacs.shutDown(); await runner.management.shutDown() }
        let mac = try await pair(host.managedMacs, with: runner.management)
        try Data(("A" + UUID().uuidString).utf8).write(to: host.installation.updateHandoffLock)
        let lock = try FileHandle(forUpdating: host.installation.updateHandoffLock)
        defer { try? lock.close() }
        #expect(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let scope = CompilerScope(repository: 1, owner: 2, isPublic: true)
        let key = CacheKey(.object, hashing: Data("cache output".utf8))
        let bytes = Data("cache output".utf8)
        let buffer = CompilerBuffer()
        let entry = try #require(buffer.reserve(key, bytes))
        var batch = SharedCompilerCache.Batch(coordinator: mac.pairing, scope: scope)
        let appended = batch.append(.init(entries: [key: entry]), from: .init(run: 1, runner: 9, name: "runner"))
        #expect(appended)
        let requests = Mutex(0)
        let uploads = Mutex(0)
        let (server, endpoint) = try await listener(key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) { request, reply, next in
            requests.withLock { $0 += 1 }
            if try await host.isUpdatingHost() {
                return try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
            }
            if scenario == .repositoryRestoration, await !host.github.hasRestored {
                return try await host.managedMacs.answerPackageRequest(request, from: mac.pairing, reply: reply, next: next)
            }
            if scenario == .refusal { return try await reply(.refused("Contribution rejected")) }
            guard case .compilerCache(.offer(let offered, _)) = request else { throw HostLinkError.unexpectedReply }
            #expect(offered == scope)
            try await reply(.compilerCache(.missing([key])))
            guard case .compilerCache(.upload(let uploaded, let value)) = try await next() else { throw HostLinkError.unexpectedReply }
            #expect(uploaded == key && value.bytes == bytes)
            uploads.withLock { $0 += 1 }
            if scenario == .acknowledgedDisconnect { throw CancellationError() }
            try await reply(.completed)
        }
        defer { server.cancel() }
        let cache = SharedCompilerCache(coordinator: mac.pairing)
        let clock = ManualClock()
        let transfer = Task { try await HostLink.$clock.withValue(clock) { try await cache.send(batch, to: endpoint) } }
        defer { transfer.cancel() }
        try await clock.waitForTimer(after: .milliseconds(250))
        #expect(requests.withLock { $0 } == 1 && uploads.withLock { $0 } == 0)
        if scenario == .cancel {
            transfer.cancel()
            await #expect(throws: CancellationError.self) { try await transfer.value }
        } else if scenario == .timeout {
            clock.advance(by: .seconds(120))
            await #expect(throws: HostLinkError.timedOut) { try await transfer.value }
        } else {
            #expect(flock(lock.fileDescriptor, LOCK_UN) == 0)
            clock.advance(by: .milliseconds(250))
            if scenario == .repositoryRestoration {
                try await clock.waitForTimer(after: .milliseconds(250))
                #expect(requests.withLock { $0 } == 2)
                await host.github.restore()
                clock.advance(by: .milliseconds(250))
            }
            switch scenario {
            case .recover, .repositoryRestoration: try await transfer.value
            case .refusal: await #expect(throws: HostSettingsError.self) { try await transfer.value }
            case .acknowledgedDisconnect: await #expect(throws: HostLinkError.self) { try await transfer.value }
            case .cancel, .timeout: break
            }
            #expect(requests.withLock { $0 } == (scenario == .repositoryRestoration ? 3 : 2))
            #expect(uploads.withLock { $0 } == (scenario == .refusal ? 0 : 1))
        }
    }

    @Test(arguments: [false, true])
    func nativeQueuePausesReachTheSelectedRunnerDirectlyAndThroughTheCoordinator(relayed: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(named: "Coordinator", at: root.appending(path: "Coordinator"))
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
        await coordinator.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        await client.checkStatus(of: shown.id, at: try local(coordinator.management.ports[shown.id]))
        let macs: any MacList = relayed ? client.macsManaged(by: shown.id) : coordinator.managedMacs
        let settings = try #require(macs.settings(of: mac.id))
        for workload in RunnerWorkload.allCases {
            await macs.setWorkloadPaused(true, workload: workload, of: mac.id)
            #expect(settings.workloadPauseErrors[workload] == nil)
            #expect(settings.report?.pausedWorkloads?.contains(workload) == true)
            #expect(runner.installation.pausedWorkloads().contains(workload))
            #expect(!runner.isPaused && coordinator.pausedWorkloads.isEmpty)
        }
        await macs.setPaused(true, of: mac.id)
        await macs.setWorkloadPaused(false, workload: .macOS, of: mac.id)
        #expect(runner.isPaused && runner.pausedWorkloads == [.simulator, .checks])
        await macs.setPaused(false, of: mac.id)
        #expect(!runner.isPaused && settings.report?.pausedWorkloads == [.simulator, .checks])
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
        try await waitForObservation { !pane.isSaving }
        #expect(try runner.pool.configuration()?.maximumConcurrentJobs == 2)
        #expect((try? Data(contentsOf: labels)) == unreadable)
        #expect((try? Data(contentsOf: developer)) == unreadable)
        #expect(!pane.canSave)

        draft.runnerLabels = "self-hosted"
        draft.selectedXcode = "relative"
        pane.save()
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
        #expect(pane.report?.storageReadError == nil && pane.report?.buildServiceError == nil)
        #expect(try installation.requestedStorageDirectory() == storage)
        #expect(try installation.buildServiceExecutableURL() == service)
        #expect(!pane.canSave)

        // Returning to readable paths after a failed save must not queue them for a later unreadable report.
        draft.storageDirectory = "relative"
        draft.buildService = "relative"
        pane.save()
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
        #expect(try runner.installation.runnerLabels() == ["fast"])

        draft.runnerLabels += ", "
        try await refresh()
        #expect(draft.runnerLabels == "fast, ")
        #expect(!pane.hasEdits && !pane.canSave)

        draft.runnerLabels += "slow"
        #expect(pane.hasEdits && pane.canSave)
        pane.save()
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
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
        try await waitForObservation { !pane.isSaving }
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

        try Data(("A" + UUID().uuidString).utf8).write(to: host.installation.updateHandoffLock)
        let handoff = open(host.installation.updateHandoffLock.path, O_RDWR | O_CLOEXEC)
        try #require(handoff >= 0)
        defer { close(handoff) }
        try #require(flock(handoff, LOCK_EX | LOCK_NB) == 0)
        let connections = Mutex(0)
        let (server, endpoint) = try await listener(key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) {
            request, reply, next in
            connections.withLock { $0 += 1 }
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
        let clock = ManualClock()
        let fetching = Task {
            try await HostLink.$clock.withValue(clock) {
                try await fetch.transfer(to: endpoint, coordinator: mac.pairing, input: input, output: output)
            }
        }
        try await clock.waitForTimer(after: PackageFetch.connectionRetryDelay)
        #expect(try await host.updateStatus().pending["packageTransfers"] == 0)
        try #require(flock(handoff, LOCK_UN) == 0)
        clock.advance(by: PackageFetch.connectionRetryDelay)
        try await fetching.value
        #expect(connections.withLock { $0 } == 2)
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
        let refusals = Mutex(0)
        let (earlier, refusing) = try await listener(key: mac.pairing.coordinatorKey, identity: mac.id.uuidString) { _, reply, _ in
            refusals.withLock { $0 += 1 }
            try await reply(.refused(reason))
        }
        defer { earlier.cancel() }
        let refusal = try await #require(throws: HostSettingsError.self) {
            try await fetch.transfer(to: refusing, coordinator: mac.pairing, input: input, output: output)
        }
        #expect(refusal.message == reason)
        #expect(refusals.withLock { $0 } == 1)

        await runner.github.shutDown()
        await runner.management.shutDown()
        await host.managedMacs.shutDown()
        await host.management.shutDown()
    }

    @Test(arguments: [false, true])
    func packageTransferDoesNotReplayAfterAcknowledgment(afterResponse: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "request")
        try Data().write(to: source)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 7, count: 32))
        let connections = Mutex(0)
        let finish = AsyncStream<Void>.makeStream()
        defer { finish.continuation.finish() }
        let partial = Data("partial".utf8)
        let (server, endpoint) = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { _, reply, next in
            connections.withLock { $0 += 1 }
            try await reply(.completed)
            guard case .packageEnd = try await next() else { throw HostLinkError.unexpectedReply }
            if afterResponse {
                try await reply(.packageResponse(.init(status: 200, length: nil, contentType: nil)))
                try await reply(.packageData(partial))
                for await _ in finish.stream {}
            }
            throw CancellationError()
        }
        defer { server.cancel() }
        let output = Pipe()
        let deliveries = AsyncStream<Data>.makeStream()
        output.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            if !bytes.isEmpty { deliveries.continuation.yield(bytes) }
        }
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            deliveries.continuation.finish()
            try? output.fileHandleForWriting.close()
        }
        let fetch = PackageFetch(repository: "owner/Package", operation: .refs, protocolV2: true, gzip: false)
        let transfer = Task { try await fetch.transfer(to: endpoint, coordinator: pairing, input: input, output: output.fileHandleForWriting) }
        defer { transfer.cancel() }
        if afterResponse {
            var received = Data()
            for await chunk in deliveries.stream {
                received.append(chunk)
                if received.suffix(partial.count) == partial { break }
            }
            #expect(received.filter { $0 == 10 }.count == 1)
            finish.continuation.finish()
        }
        await #expect(throws: (any Error).self) { try await transfer.value }
        #expect(connections.withLock { $0 } == 1)
    }

    @Test(arguments: [false, true])
    func packageConnectionRecoveryEndsAtCancellationOrItsExistingTimeout(cancelled: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "request")
        try Data().write(to: source)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 8, count: 32))
        let connections = Mutex(0)
        let (server, endpoint) = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { _, _, _ in
            connections.withLock { $0 += 1 }
            throw CancellationError()
        }
        defer { server.cancel() }
        let clock = ManualClock()
        let transfer = Task {
            try await HostLink.$clock.withValue(clock) {
                try await PackageFetch(repository: "owner/Package", operation: .refs, protocolV2: true, gzip: false)
                    .transfer(to: endpoint, coordinator: pairing, input: input, output: .standardOutput)
            }
        }
        defer { transfer.cancel() }
        try await clock.waitForTimer(after: PackageFetch.connectionRetryDelay)
        if cancelled {
            transfer.cancel()
            await #expect(throws: CancellationError.self) { try await transfer.value }
        } else {
            clock.advance(by: .seconds(PackageFetch.idleTimeout))
            await #expect(throws: HostLinkError.timedOut) { try await transfer.value }
        }
        #expect(connections.withLock { $0 } == 1)
    }

    @Test func packageAuthenticationUsesTheRemainingRecoveryWindow() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "request")
        try Data().write(to: source)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 9, count: 32))
        let connections = Mutex(0)
        let authenticating = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { authenticating.continuation.finish(); release.continuation.finish() }
        let (server, endpoint) = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString, connected: { _ in
            if connections.withLock({ $0 += 1; return $0 }) == 2 {
                authenticating.continuation.finish()
                for await _ in release.stream {}
            }
        }) { _, _, _ in throw CancellationError() }
        defer { server.cancel() }
        let clock = ManualClock()
        let transfer = Task {
            try await HostLink.$clock.withValue(clock) {
                try await PackageFetch(repository: "owner/Package", operation: .refs, protocolV2: true, gzip: false)
                    .transfer(to: endpoint, coordinator: pairing, input: input, output: .standardOutput)
            }
        }
        defer { transfer.cancel() }
        try await clock.waitForTimer(after: PackageFetch.connectionRetryDelay)
        clock.advance(by: .seconds(PackageFetch.idleTimeout - 1))
        for await _ in authenticating.stream {}
        try await clock.waitForTimer(after: .seconds(1))
        clock.advance(by: .seconds(1))
        await #expect(throws: HostLinkError.timedOut) { try await transfer.value }
        #expect(connections.withLock { $0 } == 2)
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

    @Test func coordinatorSetupInstallsTheServiceWithoutRequestingManagement() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecretStore()
        try store.write(Data("unreadable".utf8))
        let mac = managedMac(named: "Mini", store: store, at: root)
        defer { await mac.management.shutDown(); await closeAuditLogs(mac) }
        await #expect(throws: HostSettingsError.self) { try await mac.answer(pairing: .app(.read)) }
        store.remove()
        var installed = false
        let setup = ThisMacSetup(install: { _ in installed = true }, pairing: { request in
            if case .read = request { return try await mac.answer(pairing: .app(request)) }
            Issue.record("A new coordinator must not wait for another coordinator.")
            throw HostSettingsError("Unexpected pairing request")
        }, hasHost: { installed })
        setup.sectionAppeared()
        defer { setup.sectionDisappeared() }
        setup.start(asCoordinator: true)
        try await waitUntil { setup.phase == .coordinator }
        #expect(installed)
        let storage = try mac.installation.initializeStorage()
        await mac.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        try await waitUntil { setup.xcodeStorageWarning != nil }
        #expect(setup.phase == .coordinator)
    }

    @Test func restoredManagementSupersedesCoordinatorSetupAndRemoteAdministration() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = managedMac(named: "Mini", at: root)
        mac.releaseKeys = ReleaseKeychain(store: MemorySecretStore())
        let group = PairedMacs(store: MemorySecretStore(), name: "Studio", role: .coordinator, browses: false)
        let client = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        defer {
            await client.shutDown()
            await group.shutDown()
            await mac.management.shutDown()
            await closeAuditLogs(mac)
        }
        let paired = try await pair(client, with: mac.management, access: .admin)
        try await waitForObservation { mac.management.ports[paired.id] != nil }
        let endpoint = try local(mac.management.ports[paired.id])
        await client.checkStatus(of: paired.id, at: endpoint)
        let window = ClientWindowModel(pairing: client, pane: .releaseKeys)
        window.start()
        defer { window.stop() }
        let keys = try #require(window.panes?.environments.keychain)
        try await waitUntil { keys.canEdit }
        keys.editor = ReleaseKeyEditorDraft()

        _ = try await pair(group, with: mac.management)
        let setup = ThisMacSetup(install: { _ in }, pairing: { try await mac.answer(pairing: $0) }, hasHost: { false })
        setup.start(asCoordinator: true)
        try await waitUntil { setup.phase == .managed }
        await client.checkStatus(of: paired.id, at: endpoint)
        try await waitUntil { window.coordinator?.managedBy == "Studio" && keys.editor == nil }
        #expect(!keys.canEdit && window.shownPane == .runs)
        #expect(window.coordinator?.acceptsSubmissions == true)
        #expect(!CoordinatorSource.local(mac).acceptsSubmissions)
        #expect(window.sidebarGroups.flatMap(\.rows).allSatisfy { $0.pane.pane != .settings(.access) })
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
        setup.start(asCoordinator: true)
        try await waitUntil { setup.phase == .coordinator }
        #expect(thisMac.management.pairingWindow == nil)
        setup.start()
        try await waitUntil { setup.phase == .waiting }
        #expect(thisMac.management.pairingWindow?.role == .coordinator)
        setup.start(asCoordinator: true)
        try await waitUntil { setup.phase == .coordinator }
        #expect(thisMac.management.pairingWindow == nil)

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
}
