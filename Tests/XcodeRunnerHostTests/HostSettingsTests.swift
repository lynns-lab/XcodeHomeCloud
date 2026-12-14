import ComputeKit
import Foundation
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
@testable import XcodeRunnerHostApp

@MainActor @Suite(.timeLimit(.minutes(1)))
struct HostSettingsTests {
    private func model(at root: URL) -> HostSettingsModel {
        HostSettingsModel(installation: HostInstallation(homeDirectory: root.appending(path: "Home")))
    }

    @Test func readsDoNotConfigurePoolAndApplyUsesHostRoot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let settings = model(at: root)
        #expect(!settings.hasLoadedPoolStatus)
        await settings.applyPoolConfiguration()
        #expect(!FileManager.default.fileExists(atPath: settings.pool.directory.path()))
        await settings.trimSimulatorPool()
        #expect(settings.simulatorPoolError == nil)
        await settings.refreshPoolStatus()
        #expect(settings.hasLoadedPoolStatus)
        #expect(settings.poolStatus == nil)
        let pane = MacPaneModel(settings: settings)
        #expect(!pane.canSave)
        #expect(settings.runnerDraft.pool.base.simulatorRetention == .idleTimeout(minutes: 20))
        #expect(settings.runnerDraft.pool.simulatorIdleRetentionInput == "20")
        #expect(!FileManager.default.fileExists(atPath: settings.pool.directory.path()))
        settings.runnerDraft.pool.capacityInput = "6"
        #expect(pane.canSave)
        await settings.applyPoolConfiguration()
        #expect(settings.runnerDraft.errors[.pool] == nil)
        #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 6)
        #expect(settings.poolStatus?.activeJobCount == 0)
        #expect(settings.poolStatus?.waitingJobCount == 0)
        #expect(settings.pool.directory == settings.installation.poolDirectory)
        try FileManager.default.removeItem(at: root)
    }

    @Test func vmSetupRequiresConsentAndKeepsTheRunnerOffUntilVerification() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let xcode = InstalledXcode(application: URL(filePath: "/Applications/Xcode.app"), version: "27.3", build: nil)
        let settings = HostSettingsModel(installation: HostInstallation(homeDirectory: root), installedXcodes: { [xcode] })
        settings.restartHost = {}
        await settings.configureDefaultPool()
        await settings.refreshPoolStatus()
        let before = try settings.pool.configuration()
        let (stream, continuation) = AsyncStream<VMSetupRequest>.makeStream()
        defer { continuation.finish() }
        settings.vmSetupRequests = continuation
        settings.vmSetup = VMSetupStatus()
        let path = "/Applications/Xcode.app"
        let args = ["--xcode", path + "/", "--mac", "Runner"]
        let noConsent = try VMCommand.Setup.parse(args)
        #expect(throws: (any Error).self) { try noConsent.request() }
        #expect(throws: HostSettingsError.self) {
            try settings.prepareVM(.create(directory: nil, xcode: path, restoreImage: nil, acceptGuestXcodeLicense: false))
        }
        #expect(throws: HostSettingsError.self) {
            try settings.prepareVM(.create(directory: nil, xcode: "/Other.app", restoreImage: nil, acceptGuestXcodeLicense: true))
        }
        let command = try VMCommand.Setup.parse(args + ["--accept-guest-xcode-license"])
        let request = try command.request()
        guard case .settings(let report) = await settings.answer(.prepareVM(request)) else {
            Issue.record("The host refused a new image with an installed Xcode.")
            return
        }
        #expect(report.vmSetup?.isRunning == true)
        #expect(!report.canRestart)
        #expect(report.maximumVMCount == 0)
        #expect(throws: HostSettingsError.self) { try settings.prepareVM(request) }
        guard case .refused(let reason) = await settings.answer(.configureRunner(.init(vmCount: 1))) else {
            Issue.record("The host enabled public VMs during setup.")
            return
        }
        #expect(reason.contains("Prepare and verify a public VM image"))
        continuation.finish()
        var iterator = stream.makeAsyncIterator()
        guard case .create(_, let selected, _, true) = await iterator.next() else {
            Issue.record("The VM installer never received the request.")
            return
        }
        #expect(selected == path)
        #expect(await iterator.next() == nil)
        #expect(try settings.pool.configuration() == before)
    }

    #if arch(arm64)
    @Test func failedVMSetupCanRetryWithoutOverwritingAnExistingDirectory() async throws {
        guard #available(macOS 27, *) else { return }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appending(path: "Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        let directory = try VMStorage.createImageDirectory(link.appending(path: "Image"))
        #expect(directory.path == root.resolvingSymlinksInPath().appending(path: "Image").path)
        let marker = directory.appending(path: "marker")
        try Data([1]).write(to: marker)
        #expect(throws: HostSettingsError.self) { try VMStorage.createImageDirectory(directory) }
        let settings = model(at: root)
        let monitor = Task { await VMDeployment.monitor(settings) }
        defer { monitor.cancel() }
        try await waitUntil { settings.vmSetup != nil }
        for _ in 0..<2 {
            try settings.prepareVM(.existing(directory: directory.path))
            try await waitUntil { settings.vmSetup?.error != nil }
            #expect(settings.maximumVMCount == 0)
            #expect(!FileManager.default.fileExists(atPath: settings.installation.hostRoot.appending(path: "public-vm.json").path))
        }
        #expect(try Data(contentsOf: marker) == Data([1]))
        monitor.cancel()
        await monitor.value
        #expect(settings.vmSetup == nil)
    }
    #endif

    @Test func vmLimitsShareOneSaveButNeverCountAsNativeSlots() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        let pool = settings.pool
        // A pre-VM pool record, with an explicit zero for one workload.
        try FileManager.default.createDirectory(at: pool.directory, withIntermediateDirectories: true)
        try Data(#"{"maximumConcurrentJobs":3,"macOSJobs":2,"checkJobs":0,"simulatorRetention":{"mode":"forever"}}"#.utf8)
            .write(to: pool.directory.appending(path: "configuration.json"))
        let legacy = try #require(try pool.configuration())
        #expect(legacy.vmCount == nil)
        var draft = PoolSettingsDraft()
        draft.reset(to: legacy)
        draft.vmCount = 2
        var external = legacy
        external.vmCount = 1
        external.macOSJobs = 5
        draft.update(from: external)
        draft.update(from: external)
        let pending = try draft.changes(isNewPool: false)
        #expect(pending.expected?.vmCount == nil)
        #expect(pending.expected?.macOSJobs == 5)
        draft.revert()
        #expect(draft.vmCount == 1)
        await settings.refreshPoolStatus()
        let change = HostExecutionPool.ConfigurationUpdate(maximumConcurrentJobs: 1, vmCount: 2, expected: legacy)
        guard case .refused = await settings.answer(.configureRunner(change)) else {
            Issue.record("A Mac without a VM image accepted a combined edit.")
            return
        }
        #expect(try pool.configuration() == legacy)
        settings.maximumVMCount = 2
        let image = root.appending(path: "Image")
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: false)
        let storage = try VMStorage(initial: image, record: root.appending(path: "selection.json"))
        settings.vmControls = PublicRunnerControls(installation: settings.installation, storage: storage)
        for name in ["HardwareModel", "AuxiliaryStorage", "System.asif"] { try Data().write(to: image.appending(path: name)) }
        guard case .refused(let reason) = await settings.answer(.configureRunner(change)) else {
            Issue.record("Accepted a template missing its cache.")
            return
        }
        #expect(reason.contains("Cache.asif"))
        #expect(try pool.configuration() == legacy)
        try Data().write(to: image.appending(path: "Cache.asif"))
        guard case .settings(let saved) = await settings.answer(.configureRunner(change)) else {
            Issue.record("The host rejected the verified capacity.")
            return
        }
        #expect(saved.poolStatus?.configuration.vmCount == 2)
        #expect(saved.poolStatus?.configuration.maximumConcurrentJobs == 1)
        let statuses = try await pool.workloadStatuses()
        #expect(statuses.values.reduce(0) { $0 + $1.configuration.maximumConcurrentJobs } == 3)
        await #expect(throws: HostExecutionPool.ConfigurationError.self) { try await pool.configureHosted(change) }
        try await pool.configure(maximumConcurrentJobs: 4)
        #expect(try pool.configuration()?.vmCount == 2)
        try await pool.configureHosted(.init(vmCount: 0))
        #expect(try pool.configuration()?.vmCount == 0)
        #expect(try pool.configuration()?.simulatorRetention == .forever)
    }

    @Test func publicPauseAndCapacityAreIndependentOfNativeAdmission() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        try await settings.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 2))
        await settings.refreshPoolStatus()
        let controls = PublicRunnerControls(installation: settings.installation)
        controls.attach(to: settings, count: 2)
        settings.vmControls = controls
        settings.maximumVMCount = 1
        #expect(controls.vmCount == 1)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission(slot: 2) }
        #expect(HostSettingsReport(settings).vmError != nil)
        settings.maximumVMCount = 2
        var sampler = RunnerMetricSampler()
        settings.publicVM = .init(repositoryID: 0, repository: nil, state: .waitingForJob,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: sampler.sample(), isPaused: false, vmCount: 2, hosted: true))
        let target = try #require(settings.publicVM?.target)
        try await settings.changeVM(.setPaused(true), target: target)
        #expect(!settings.isPaused && controls.shouldDrain)
        settings.setPaused(true)
        settings.setPaused(false)
        #expect(controls.shouldDrain)
        let restarted = PublicRunnerControls(installation: settings.installation)
        restarted.attach(to: settings, count: 2)
        #expect(restarted.isPaused)
        try await settings.changeVM(.setPaused(false), target: target)
        #expect(!controls.shouldDrain)
        settings.setPaused(true)
        #expect(controls.shouldDrain && !controls.isPaused)
        settings.setPaused(false)
        _ = await settings.answer(.configureRunner(.init(macOSJobs: 3, vmCount: 1)))
        #expect(controls.vmCount == 1)
        try controls.checkAdmission()
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission(slot: 2) }
        #if arch(arm64)
        if #available(macOS 27, *) {
            controls.updateRepositories([.init(id: 7, fullName: "owner/App", isPrivate: false, visibility: "public")])
            let slot = PublicVMSlot(1, controls: controls)
            settings.restartHost = {}
            try slot.claim(7, name: "owner/App")
            #expect(HostSettingsReport(settings).jobCounts?.active == 0)
            #expect(HostSettingsReport(settings).activeJobsForRestart == 1)
            guard case .refused = await settings.answer(.restart) else {
                Issue.record("Restarting without confirmation would interrupt a VM job.")
                return
            }
            slot.release()
            #expect(HostSettingsReport(settings).activeJobsForRestart == 0)
        }
        #endif
        try await settings.pool.configureHosted(.init(vmCount: 0))
        #expect(controls.vmCount == 1)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() }
        _ = await settings.answer(.configureRunner(.init(vmCount: 0)))
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() }
        #expect(try settings.pool.configuration()?.macOSJobs == 3)
        #expect(throws: HostSettingsError.self) { try RunnerLabels.validated([PublicRunnerStatus.label.uppercased()]) }
    }

    @Test func defaultPoolIsSavedOnlyOnANewHost() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        await settings.configureDefaultPool()
        #expect(settings.defaultPoolError == nil)
        #expect(try await settings.pool.status()?.configuration.maximumConcurrentJobs == HostInstallation.defaultMaximumConcurrentJobs)
        try await settings.pool.configure(maximumConcurrentJobs: 6)
        await settings.configureDefaultPool()
        #expect(try await settings.pool.status()?.configuration.maximumConcurrentJobs == 6)
    }

    @Test func revertingEditsKeepsAFailedDefaultPoolSetupRetryable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        let lock = settings.pool.directory.appending(path: "pool.lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
        await settings.configureDefaultPool()
        try FileManager.default.removeItem(at: lock)
        await settings.refreshPoolStatus()
        let pane = MacPaneModel(settings: settings)
        let error = try #require(pane.report?.defaultPoolError)
        #expect(pane.canSave)
        settings.runnerDraft.pool.capacityInput = "-1"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(settings.runnerDraft.errors[.pool] != nil)
        pane.revert()
        #expect(settings.runnerDraft.errors[.pool] == nil)
        #expect(pane.report?.defaultPoolError == error)
        #expect(!pane.hasEdits)
        #expect(pane.canSave)
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == HostInstallation.defaultMaximumConcurrentJobs)
        #expect(pane.report?.defaultPoolError == nil)
        #expect(!pane.canSave)
    }

    @Test func savingLabelsAlsoConfiguresANewPool() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        await settings.refreshPoolStatus()
        let pane = MacPaneModel(settings: settings)
        #expect(!pane.canSave)
        settings.runnerDraft.runnerLabels = "fast"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == HostInstallation.defaultMaximumConcurrentJobs)
        #expect(try settings.installation.runnerLabels() == ["fast"])
        #expect(!pane.canSave)
    }

    @Test func reportedSpareSlotsCanBeReservedAlongsideAnOlderWaiter() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = model(at: root).pool
        try await pool.configure(maximumConcurrentJobs: 2)
        let older = try await pool.enqueue(requestedAt: Date())
        let slots = RunnerSlots(pool: try await pool.status(), poolError: nil, storageError: nil)
        #expect(slots == RunnerSlots(state: "available", available: 1, limit: 2, active: 0, waiting: 1))
        let spare = try #require(try await pool.reserveAvailableSlot())
        try await spare.withDescriptor { _ in
            let next = try #require(try await pool.reserve(older))
            try await next.withDescriptor { _ in () }
        }
    }

    @Test func occupiedSimulatorSlotsLeaveMacOSAndShortCheckSlotsAvailable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        let base = host.pool
        _ = try await base.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 3))
        let macOS = RunnerWorkload.macOS.pool(in: base)
        let checks = RunnerWorkload.checks.pool(in: base)
        try await base.withSlot {
            #expect(try await base.reserveAvailableSlot() == nil)
            try await macOS.withSlot {
                #expect(try await macOS.reserveAvailableSlot() == nil)
                try await checks.withSlot {
                    _ = try await base.configureHosted(.init(checkJobs: 0))
                    #expect(try await checks.status()?.activeJobCount == 1)
                    await host.refreshPoolStatus()
                    let message = await MainActor.run { HostSettingsReport(host).admissionMessage }
                    #expect(message.contains("Disabled workloads accept no new jobs"))
                    let slots = await host.readRunnerSlots()
                    #expect(slots.workloads?.last?.summary == "Disabled · 1 running · 0 waiting")
                    #expect(try await checks.reserveAvailableSlot() == nil)
                }
            }
        }
        #expect(try await checks.status()?.activeJobCount == 0)
        _ = try await base.configureHosted(.init(maximumConcurrentJobs: 0, macOSJobs: 0, checkJobs: 0))
        var statuses = try await base.workloadStatuses()
        let simulator = statuses.removeValue(forKey: .simulator)
        let disabled = RunnerSlots(pool: simulator, additional: statuses, poolError: nil, storageError: nil)
        #expect(disabled.activity == "Disabled")
    }

    @Test func poolApplySavesCapacityAndRetentionWithoutSavingRepositoryDraft() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        let settings = HostSettingsModel(installation: installation)
        await settings.refreshPoolStatus()
        settings.github.selectedRepositoryIDs = []
        settings.runnerDraft.pool.capacityInput = "2"
        settings.runnerDraft.pool.macOSInput = "1"
        settings.runnerDraft.pool.checksInput = "3"
        settings.runnerDraft.pool.keepsSimulatorsForever = true
        settings.runnerDraft.pool.simulatorIdleRetentionInput = "not used for indefinite retention"

        MacPaneModel(settings: settings).save()
        let runnerPane = MacPaneModel(settings: settings)
        #expect(runnerPane.isSaving(.pool))
        try await waitUntil { !runnerPane.isSaving }

        #expect(settings.poolStatus?.configuration.simulatorRetention == .forever)
        #expect(settings.runnerDraft.errors[.pool] == nil)
        #expect(settings.simulatorPoolError == nil)
        #expect(!settings.isApplyingPoolConfiguration)
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == 2)
        #expect(try GitHubHostConfiguration.load(from: record).repositories == [repository])
        let reopened = model(at: root)
        await reopened.refreshPoolStatus()
        #expect(reopened.runnerDraft.pool.keepsSimulatorsForever)
        #expect(reopened.runnerDraft.pool.capacityInput == "2")
        #expect(reopened.runnerDraft.pool.macOSInput == "1")
        #expect(reopened.runnerDraft.pool.checksInput == "3")
    }

    @Test func retentionRefreshPreservesEditsAndShowsExternalChanges() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        try await settings.pool.configure(maximumConcurrentJobs: 2, simulatorRetention: .idleTimeout(minutes: 30))
        settings.runnerDraft.pool.simulatorIdleRetentionInput = "5"
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus?.configuration.simulatorRetention == .idleTimeout(minutes: 30))
        #expect(settings.runnerDraft.pool.simulatorIdleRetentionInput == "5")
        try await settings.pool.configure(simulatorRetention: .forever)
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus?.configuration.simulatorRetention == .forever)
        #expect(!settings.runnerDraft.pool.keepsSimulatorsForever)
        #expect(settings.runnerDraft.pool.simulatorIdleRetentionInput == "5")
        await settings.applyPoolConfiguration()
        #expect(settings.runnerDraft.errors[.pool] != nil)
        #expect(try settings.pool.configuration()?.simulatorRetention == .forever)
        settings.runnerDraft.pool.revert()
        settings.runnerDraft.pool.keepsSimulatorsForever = false
        settings.runnerDraft.pool.simulatorIdleRetentionInput = "5"
        await settings.applyPoolConfiguration()
        #expect(settings.poolStatus?.configuration.simulatorRetention == .idleTimeout(minutes: 5))
        try await settings.pool.configure(simulatorRetention: .forever)
        await settings.refreshPoolStatus()
        #expect(settings.runnerDraft.pool.keepsSimulatorsForever)
    }

    @Test func retentionApplyPreservesUneditedCapacityChangedBeforeTheNextRefresh() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        try await settings.pool.configure(maximumConcurrentJobs: 4)
        await settings.refreshPoolStatus()
        settings.runnerDraft.pool.simulatorIdleRetentionInput = "30"
        try await settings.pool.configure(maximumConcurrentJobs: 2)

        await settings.applyPoolConfiguration()

        #expect(settings.runnerDraft.errors[.pool] == nil)
        let saved = try #require(try settings.pool.configuration())
        #expect(saved.maximumConcurrentJobs == 2 && saved.simulatorRetention == .idleTimeout(minutes: 30))
        #expect(settings.runnerDraft.pool.capacityInput == "2")
    }

    @Test func invalidIdleRetentionInputDoesNotPartiallyApplyCapacity() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        try await settings.pool.configure(maximumConcurrentJobs: 2, simulatorRetention: .idleTimeout(minutes: 15))
        await settings.refreshPoolStatus()
        settings.runnerDraft.pool.capacityInput = "3"
        settings.runnerDraft.pool.simulatorIdleRetentionInput = "0"
        await settings.applyPoolConfiguration()
        #expect(settings.runnerDraft.errors[.pool] != nil)
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == 2)
        #expect(try settings.pool.configuration()?.simulatorRetention == .idleTimeout(minutes: 15))
        #expect(!settings.isApplyingPoolConfiguration)
        settings.runnerDraft.pool.simulatorIdleRetentionInput = "10"
        await settings.applyPoolConfiguration()
        #expect(settings.runnerDraft.errors[.pool] == nil)
        #expect(settings.poolStatus?.configuration.simulatorRetention == .idleTimeout(minutes: 10))
    }

    @Test func refreshPreservesEditsAndShowsExternalCapacityChanges() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let settings = model(at: root)
        await settings.refreshPoolStatus()
        settings.runnerDraft.pool.capacityInput = "6"
        await settings.applyPoolConfiguration()
        settings.runnerDraft.pool.capacityInput = "3"
        try await settings.pool.configure(maximumConcurrentJobs: 4)
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 4)
        #expect(settings.runnerDraft.pool.capacityInput == "3")
        await settings.applyPoolConfiguration()
        #expect(settings.runnerDraft.errors[.pool] != nil)
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == 4)
        settings.runnerDraft.pool.revert()
        settings.runnerDraft.pool.capacityInput = "3"
        await settings.applyPoolConfiguration()
        #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 3)
        try await settings.pool.configure(maximumConcurrentJobs: 2)
        await settings.refreshPoolStatus()
        #expect(settings.runnerDraft.pool.capacityInput == "2")
        try FileManager.default.removeItem(at: root)
    }

    @Test func firstReadPreservesInputWhileLoadingSavedLimit() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let settings = model(at: root)
        try await settings.pool.configure(maximumConcurrentJobs: 6)
        settings.runnerDraft.pool.capacityInput = "3"
        await settings.applyPoolConfiguration()
        #expect(!settings.hasLoadedPoolStatus)
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 6)
        #expect(settings.runnerDraft.pool.capacityInput == "3")
        await settings.applyPoolConfiguration()
        #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 3)
        try FileManager.default.removeItem(at: root)
    }

    @Test func invalidInputDoesNotReplaceSavedCapacity() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let settings = model(at: root)
        await settings.refreshPoolStatus()
        await settings.applyPoolConfiguration()
        for input in ["-1", "1.5", ""] {
            settings.runnerDraft.pool.capacityInput = input
            await settings.applyPoolConfiguration()
            #expect(settings.runnerDraft.errors[.pool] != nil)
            #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 4)
            #expect(!settings.isApplyingPoolConfiguration)
        }
        settings.runnerDraft.pool.capacityInput = "2"
        await settings.applyPoolConfiguration()
        #expect(settings.runnerDraft.errors[.pool] == nil)
        #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 2)
        try FileManager.default.removeItem(at: root)
    }

    @Test func poolWriteFailureDoesNotSaveRepositorySelection() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        let settings = model(at: root)
        try await settings.pool.configure(maximumConcurrentJobs: 4)
        await settings.refreshPoolStatus()
        let lock = settings.pool.directory.appending(path: "pool.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        settings.github.selectedRepositoryIDs = []
        settings.runnerDraft.pool.capacityInput = "6"

        await settings.applyPoolConfiguration()

        #expect(settings.runnerDraft.errors[.pool]?.contains("Could not save the execution pool settings") == true)
        #expect(try GitHubHostConfiguration.load(from: record).repositories == [repository])
        let saved = try JSONDecoder().decode(HostExecutionPool.Configuration.self, from: Data(contentsOf: settings.pool.directory.appending(path: "configuration.json")))
        #expect(saved.maximumConcurrentJobs == 4)
        #expect(!settings.isApplyingPoolConfiguration)
    }

    @Test func poolApplyDoesNotWriteRepositoryConfiguration() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installation.hostRoot.path(percentEncoded: false))
            try? FileManager.default.removeItem(at: root)
        }
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        let settings = model(at: root)
        try await settings.pool.configure(maximumConcurrentJobs: 4)
        await settings.refreshPoolStatus()
        settings.github.selectedRepositoryIDs = []
        settings.runnerDraft.pool.capacityInput = "6"
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: installation.hostRoot.path(percentEncoded: false))

        await settings.applyPoolConfiguration()

        #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 6)
        #expect(try await settings.pool.status()?.configuration.maximumConcurrentJobs == 6)
        #expect(try GitHubHostConfiguration.load(from: record).repositories == [repository])
        #expect(settings.runnerDraft.errors[.pool] == nil)
        #expect(settings.github.selectedRepositoryIDs.isEmpty)
        #expect(!settings.isApplyingPoolConfiguration)
    }

    @Test func shrinkingLimitShowsJobsStillRunning() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let settings = model(at: root)
        await settings.refreshPoolStatus()
        settings.runnerDraft.pool.capacityInput = "2"
        await settings.applyPoolConfiguration()
        let started = AsyncStream<Void>.makeStream()
        let jobs = (0..<2).map { _ in
            let finish = AsyncStream<Void>.makeStream()
            let job = Task {
                try await settings.pool.withSlot {
                    started.continuation.yield()
                    for await _ in finish.stream { break }
                }
            }
            return (job: job, finish: finish.continuation)
        }
        var events = started.stream.makeAsyncIterator()
        await events.next()
        await events.next()
        settings.runnerDraft.pool.capacityInput = "1"
        await settings.applyPoolConfiguration()
        #expect(settings.poolStatus?.activeJobCount == 2)
        #expect(HostSettingsReport(settings).admissionMessage == "Existing jobs will finish. New jobs for an over-limit workload wait until it has a free slot.")
        for job in jobs { job.finish.finish() }
        for job in jobs { try await job.job.value }
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus?.activeJobCount == 0)
        try FileManager.default.removeItem(at: root)
    }

    @Test func refreshShowsSharedWaitingJobCount() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let settings = model(at: root)
        await settings.refreshPoolStatus()
        settings.runnerDraft.pool.capacityInput = "1"
        await settings.applyPoolConfiguration()
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let active = Task {
            try await settings.pool.withSlot {
                started.continuation.yield()
                for await _ in finish.stream { break }
            }
        }
        var events = started.stream.makeAsyncIterator()
        await events.next()
        let first = Task { try await settings.pool.withSlot {} }
        let second = Task { try await settings.pool.withSlot {} }
        let third = Task { try await settings.pool.withSlot {} }
        defer {
            finish.continuation.finish()
            for job in [active, first, second, third] { job.cancel() }
        }
        try await waitUntil {
            await settings.refreshPoolStatus()
            return settings.poolStatus?.waitingJobCount == 3
        }
        #expect(settings.poolStatus?.activeJobCount == 1)
        #expect(settings.poolStatus?.waitingJobCount == 3)
        #expect(settings.runnerDraft.pool.capacityInput == "1")

        second.cancel()
        do {
            try await second.value
            Issue.record("The cancelled waiting job completed without cancellation.")
        } catch is CancellationError {}
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus?.waitingJobCount == 2)

        finish.continuation.finish()
        for job in [active, first, third] { try await job.value }
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus?.activeJobCount == 0)
        #expect(settings.poolStatus?.waitingJobCount == 0)
        try FileManager.default.removeItem(at: root)
    }

    @Test func runnerNameComesFromRegistrationAndReportsReadFailures() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let directory = root.appending(path: "installation")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let metadata = directory.appending(path: ".runner")
        try Data(#"{"agentName":"repository-runner"}"#.utf8).write(to: metadata)
        let runner = RunnerSettingsRow.read(RunnerDirectory(url: directory), state: .running)
        #expect(runner.name == "repository-runner")
        #expect(runner.configurationError == nil)
        try Data("invalid JSON".utf8).write(to: metadata)
        let invalid = RunnerSettingsRow.read(RunnerDirectory(url: directory), state: .failed)
        #expect(invalid.configurationError != nil)
        #expect(invalid.state == .failed)
        try FileManager.default.removeItem(at: root)
    }

    @Test func readFailureDoesNotPresentOldStatusAsCurrent() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let settings = model(at: root)
        await settings.refreshPoolStatus()
        await settings.applyPoolConfiguration()
        #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 4)
        try FileManager.default.removeItem(at: settings.pool.directory)
        try Data().write(to: settings.pool.directory)
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus == nil)
        #expect(settings.poolError != nil)
        #expect(HostSettingsReport(settings).admissionMessage == "The execution pool is unavailable.")
        try FileManager.default.removeItem(at: root)
    }

    @Test func installedPathsComeFromOneHomeDirectory() throws {
        // Xcode runs the app with an argument that AppKit reads. An operation's own options follow the terminator.
        let arguments = HostOptions.ownArguments(in: [
            "-NSDocumentRevisionsDebugMode", "YES", "--home-directory", "/tmp/Fixture home", "--", "test", "-quiet",
        ])
        #expect(arguments == ["--home-directory", "/tmp/Fixture home", "--", "test", "-quiet"])
        let options = try HostOptions.parse(Array(arguments.prefix(2)))
        #expect(options.installation.hostRoot == URL(filePath: "/tmp/Fixture home/Library/Application Support/XcodeRunnerKit"))
        #expect(options.installation.logsDirectory == options.installation.hostRoot.appending(path: "logs/runners"))
    }

    private func modelWithUnreadSettings(at root: URL) async throws -> HostSettingsModel {
        let installation = HostInstallation(homeDirectory: root)
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        try Data([0xff]).write(to: installation.hostRoot.appending(path: "runner-labels"))
        try Data([0xff]).write(to: installation.hostRoot.appending(path: "developer-directory"))
        let settings = HostSettingsModel(installation: installation, installedXcodes: { [] })
        await settings.configureDefaultPool()
        await settings.refreshPoolStatus()
        return settings
    }

    @Test func unreadSettingsCanBeClearedAndFailedSavesRetried() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try await modelWithUnreadSettings(at: root)
        let installation = settings.installation
        let pane = MacPaneModel(settings: settings)
        let draft = settings.runnerDraft
        let keep = try #require(pane.xcodeChoices.first { $0.title == "Keep saved Xcode" })
        #expect(draft.selectedXcode == keep.id)
        draft.selectedXcode = nil
        #expect(pane.canSave)
        draft.selectedXcode = keep.id
        #expect(!pane.canSave)
        draft.runnerLabels = "fast"
        draft.runnerLabels = ""
        #expect(pane.canSave)
        draft.selectedXcode = nil
        #expect(pane.hasEdits && pane.canSave)
        settings.hostState = .stopping
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(draft.errors[.runnerLabels] != nil)
        #expect(pane.report?.runnerLabelsReadError != nil)
        #expect(try Data(contentsOf: installation.hostRoot.appending(path: "runner-labels")) == Data([0xff]))
        #expect(try installation.developerDirectory() == nil)
        #expect(pane.report?.xcodeError == nil)

        settings.hostState = .running
        #expect(pane.canSave)
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try installation.runnerLabels().isEmpty)
        #expect(pane.report?.runnerLabelsReadError == nil)
        #expect(draft.errors.isEmpty)
        #expect(!pane.canSave)
    }

    @Test func keepingAnUnreadXcodeAfterAFailedSaveOmitsItUntilEditedAgain() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try await modelWithUnreadSettings(at: root)
        let pane = MacPaneModel(settings: settings)
        let draft = settings.runnerDraft
        draft.selectedXcode = "relative"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(draft.errors[.xcode] != nil)
        let keep = try #require(pane.xcodeChoices.first { $0.title == "Keep saved Xcode" })
        draft.selectedXcode = keep.id
        #expect(draft.errors[.xcode] == nil)
        #expect(pane.report?.xcodeError != nil)
        #expect(!pane.hasEdits && !pane.canSave)
        draft.pool.capacityInput = "3"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == 3)
        #expect(try Data(contentsOf: settings.installation.hostRoot.appending(path: "developer-directory")) == Data([0xff]))
        let restored = try settings.installation.saveDeveloperDirectory(root.appending(path: "Developer"))
        await settings.refreshPoolStatus()
        #expect(pane.report?.xcodeError == nil)
        #expect(draft.selectedXcode == restored?.path(percentEncoded: false))
        #expect(!pane.hasEdits && !pane.canSave)
    }

    @Test func aSuccessfulReadRestoresUneditedSettingsAndKeepsEdits() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try await modelWithUnreadSettings(at: root)
        let pane = MacPaneModel(settings: settings)
        settings.runnerDraft.selectedXcode = nil
        try settings.installation.saveRunnerLabels(["fast"])
        let developer = try settings.installation.saveDeveloperDirectory(root.appending(path: "Developer"))
        await settings.refreshPoolStatus()
        #expect(pane.report?.runnerLabelsReadError == nil)
        #expect(pane.report?.xcodeError == nil)
        #expect(settings.runnerDraft.runnerLabels == "fast")
        #expect(settings.runnerDraft.selectedXcode == nil)
        #expect(pane.canSave)
        pane.revert()
        #expect(settings.runnerDraft.selectedXcode == developer?.path(percentEncoded: false))
        #expect(!pane.canSave)
    }

    @Test func aRecoveredSystemSelectionFollowsLaterXcodeChanges() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try await modelWithUnreadSettings(at: root)
        let pane = MacPaneModel(settings: settings)
        settings.runnerDraft.selectedXcode = nil
        try settings.installation.saveDeveloperDirectory(nil)
        await settings.refreshPoolStatus()
        #expect(!pane.canSave)
        let developer = try settings.installation.saveDeveloperDirectory(root.appending(path: "Developer"))
        await settings.refreshPoolStatus()
        #expect(settings.runnerDraft.selectedXcode == developer?.path(percentEncoded: false))
        #expect(!pane.canSave)
    }

    @Test func revertDiscardsFailedSavesAndTheirErrors() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        await settings.configureDefaultPool()
        await settings.refreshPoolStatus()
        let pane = MacPaneModel(settings: settings)
        let draft = settings.runnerDraft
        draft.pool.capacityInput = "-1"
        draft.runnerLabels = "self-hosted"
        draft.selectedXcode = "relative"
        draft.buildService = "relative"
        draft.storageDirectory = "relative"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(draft.errors.count == RunnerSetting.allCases.count)
        #expect(pane.canSave)
        pane.revert()
        #expect(draft.errors.isEmpty)
        #expect(!pane.hasEdits)
        #expect(!pane.canSave)
    }

    @Test func savingAnotherSettingPreservesAnUnreadStorageRequest() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        _ = try installation.initializeStorage(at: root.appending(path: "Active"))
        let settings = HostSettingsModel(installation: installation)
        await settings.configureDefaultPool()
        let pending = installation.hostRoot.appending(path: "requested-storage-directory")
        let unreadable = Data([0xff])
        try unreadable.write(to: pending)
        settings.storagePreparationFailed(CocoaError(.fileReadCorruptFile))
        await settings.refreshPoolStatus()
        let pane = MacPaneModel(settings: settings)
        #expect(pane.report?.storageReadError != nil)
        #expect(!pane.canSave)
        settings.runnerDraft.runnerLabels = "fast"
        pane.save()
        try await waitUntil { !pane.isSaving }
        #expect(try installation.runnerLabels() == ["fast"])
        #expect(try Data(contentsOf: pending) == unreadable)
        #expect(!pane.canSave)
    }

    @Test func storageSaveKeepsRunningSnapshotAndDisplaysOnePendingFolder() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let active = try installation.initializeStorage(at: root.appending(path: "Active"))
        let settings = HostSettingsModel(installation: installation)
        settings.storageDidBecomeAvailable(active)
        settings.hostState = .running
        let next = root.appending(path: "Next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let alias = root.appending(path: "Chosen folder")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: next)
        let physicalNext = URL(filePath: try #require(next.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath))
        settings.runnerDraft.storageDirectory = alias.path(percentEncoded: false)
        await settings.saveStorageSelection()
        #expect(settings.runnerDraft.errors[.storage] == nil)
        #expect(settings.activeStorageDirectory == active.directory)
        #expect(try installation.storage()?.directory == active.directory)
        #expect(settings.savedStorageDirectory == (try installation.requestedStorageDirectory()))
        #expect(settings.savedStorageDirectory == physicalNext)
        #expect(settings.runnerDraft.storageDirectory == physicalNext.path(percentEncoded: false))
        #expect(HostSettingsReport(settings).storageMessage == "Saved for the next host launch. Finish work using runner storage before restarting to apply the saved folder.")
        #expect(settings.hostState == .running)
    }

    @Test func storageSavePreservesSelectionsUntilCurrentConfigurationIsRepaired() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let active = try installation.initializeStorage(at: root.appending(path: "Active"))
        let settings = HostSettingsModel(installation: installation)
        settings.storageDidBecomeAvailable(active)
        settings.hostState = .running
        let previous = root.appending(path: "Previous selection")
        let next = root.appending(path: "Next selection")
        for folder in [previous, next] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        settings.runnerDraft.storageDirectory = previous.path(percentEncoded: false)
        await settings.saveStorageSelection()
        #expect(settings.runnerDraft.errors[.storage] == nil)
        let saved = try #require(settings.savedStorageDirectory)
        let activeRecord = installation.hostRoot.appending(path: "storage-directory")
        let pendingRecord = installation.hostRoot.appending(path: "requested-storage-directory")
        let originalActive = try Data(contentsOf: activeRecord)
        let originalPending = try Data(contentsOf: pendingRecord)
        let malformed = Data("invalid current storage setting".utf8)
        try malformed.write(to: activeRecord, options: .atomic)

        settings.runnerDraft.storageDirectory = next.path(percentEncoded: false)
        await settings.saveStorageSelection()
        #expect(settings.runnerDraft.errors[.storage] != nil)
        #expect(settings.savedStorageDirectory == saved)
        #expect(settings.runnerDraft.storageDirectory == next.path(percentEncoded: false))
        #expect(settings.activeStorageDirectory == active.directory)
        #expect(settings.hostState == .running)
        #expect(try Data(contentsOf: activeRecord) == malformed)
        #expect(try Data(contentsOf: pendingRecord) == originalPending)

        try originalActive.write(to: activeRecord, options: .atomic)
        await settings.saveStorageSelection()
        let physicalNext = URL(filePath: try #require(next.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath))
        #expect(settings.runnerDraft.errors[.storage] == nil)
        #expect(settings.savedStorageDirectory == physicalNext)
        #expect(try installation.requestedStorageDirectory() == physicalNext)
        #expect(settings.runnerDraft.storageDirectory == physicalNext.path(percentEncoded: false))
        #expect(try Data(contentsOf: activeRecord) == originalActive)
        #expect(try installation.storage()?.directory == active.directory)
    }

    @Test func delayedStoragePreparationDoesNotSaveTheStorageSelection() async {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        await settings.configureDefaultPool()
        await settings.refreshPoolStatus()
        let pane = MacPaneModel(settings: settings)
        settings.storageDidBecomeUnavailable(CocoaError(.fileReadNoSuchFile))
        #expect(pane.canSave)
        settings.storagePreparationIsTakingLonger()
        #expect(pane.report?.hostState == .stillPreparingStorage)
        #expect(!pane.canSave)
    }

    @Test func storageSelectionRemainsUsableAfterStartupFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        settings.storagePreparationFailed(CocoaError(.fileWriteNoPermission))
        #expect(settings.hostState == .needsAttention)
        #expect(settings.storageError != nil)
        settings.runnerDraft.storageDirectory = "relative/folder"
        await settings.saveStorageSelection()
        #expect(settings.runnerDraft.errors[.storage] != nil)
        let next = root.appending(path: "Next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        settings.runnerDraft.storageDirectory = next.path(percentEncoded: false)
        await settings.saveStorageSelection()
        #expect(settings.runnerDraft.errors[.storage] == nil)
        #expect(settings.storageError != nil)
        #expect(settings.activeStorageDirectory == nil)
        #expect(HostSettingsReport(settings).storageMessage.contains("Finish work using runner storage before restarting"))
        #expect(settings.hostState == .needsAttention)
    }
}
