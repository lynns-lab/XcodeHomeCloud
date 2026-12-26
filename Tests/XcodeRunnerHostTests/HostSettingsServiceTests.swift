import Foundation
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

@Suite(.timeLimit(.minutes(1)))
struct HostSettingsServiceTests {
    private func service(at root: URL) -> HostSettingsService {
        HostSettingsService(installation: HostInstallation(homeDirectory: root), hostRequest: { request in
            if case .getVMCapacity = request { return .vmCapacity(2) }
            return .repositories(.init(selectedRepositoryIDs: [], choices: []), supportsWorkloadPauses: true)
        })
    }

    @Test func catalogReadDoesNotInitializeAndDistinguishesCorruptSettings() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        let empty = await service.getSettings(scope: .pool)
        #expect(empty.settings.count == 6)
        #expect(empty.settings.allSatisfy { $0.value == .null && $0.readError == nil })
        #expect(!FileManager.default.fileExists(atPath: service.pool.directory.path()))
        try FileManager.default.createDirectory(at: service.pool.directory, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: service.pool.directory.appending(path: "configuration.json"))

        let corrupt = await service.getSettings(scope: .pool)
        #expect(corrupt.settings.allSatisfy { $0.value == nil && $0.readError != nil })
    }

    @Test func partialPoolPatchPreservesOtherSettingsAndRejectsInvalidPatchBeforeSaving() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        _ = try await service.update(.pool(.init(maximumConcurrentJobs: 4, simulatorRetention: .forever, macOSJobs: 1, checkJobs: 3)))
        let patch = try JSONDecoder().decode(HostSettingsUpdate.self, from: Data(#"{"scope":"pool","maximumConcurrentJobs":3,"checkJobs":0}"#.utf8))
        let result = try await service.update(patch)
        #expect(result.state == "saved")
        let saved = try #require(try service.pool.configuration())
        #expect(saved.maximumConcurrentJobs == 3 && saved.simulatorRetention == .forever)
        #expect(saved.macOSJobs == 1 && saved.checkJobs == 0)
        let installation = HostInstallation(homeDirectory: root)
        try installation.auditQueue.bindAudit(to: nil)
        let batch = try installation.auditQueue.delivery(for: nil)
        #expect(batch.reports.count == 2)
        #expect(batch.reports.contains { $0.details == ["before.maximumConcurrentJobs": "4", "after.maximumConcurrentJobs": "3",
                                                       "before.checkJobs": "3", "after.checkJobs": "0"] })

        await #expect(throws: (any Error).self) {
            try await service.update(.pool(.init(maximumConcurrentJobs: 8, simulatorRetention: .idleTimeout(minutes: 0))))
        }
        #expect(try service.pool.configuration()?.maximumConcurrentJobs == 3)
    }

    @Test func runnerLabelsAndPauseAreSettingsThatTheRunningServiceApplies() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        // The service saves what it takes, and refuses what it cannot apply now.
        let service = HostSettingsService(installation: installation, hostRequest: { request in
            switch request {
            case .getVMCapacity: return .vmCapacity(0)
            case .updateRunnerLabels(let labels):
                try installation.saveRunnerLabels(labels)
                return .saved
            case .setPaused:
                throw HostSettingsError("The service is stopping.")
            default:
                return .repositories(.init(selectedRepositoryIDs: [], choices: []), supportsWorkloadPauses: true)
            }
        })
        let patch = try JSONDecoder().decode(HostSettingsUpdate.self, from: Data(#"{"scope":"runnerLabels","labels":["fast"]}"#.utf8))
        let saved = try await service.update(patch)
        #expect(saved.state == "saved" && saved.settings.map(\.value) == [.array([.string("fast")])])

        await #expect(throws: HostSettingsError.self) { try await service.update(.paused(true)) }
        let catalog = await service.getSettings()
        #expect(catalog.settings.first { $0.scope == .paused }?.value == .bool(false))
        #expect(catalog.settings.first { $0.scope == .runnerLabels }?.value == .array([.string("fast")]))
        let vm = try #require(catalog.settings.first { $0.key == "vmCount" })
        #expect(!vm.editable && vm.constraints["maximum"] == .integer(0))
        #expect(catalog.settings.filter { $0.key != "vmCount" }.allSatisfy { $0.editable })
        try await service.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 1))
        let unavailable = await service.getSettings(scope: .pool)
        let disable = try #require(unavailable.settings.first { $0.key == "vmCount" })
        #expect(disable.editable && disable.constraints["maximum"] == .integer(0))

        // Without the running service the saved values are still read, and the catalog says that they cannot be changed.
        let stopped = await HostSettingsService(installation: installation, hostRequest: { _ in
            throw HostSettingsError("Service unavailable.")
        }).getSettings(scope: .runnerLabels)
        let labels = try #require(stopped.settings.first)
        #expect(labels.value == .array([.string("fast")]))
        #expect(!labels.editable && labels.unavailableReason == "Service unavailable.")
    }

    @Test(arguments: RunnerWorkload.allCases, [false, true])
    func nativePauseSettingsKeepTheWholeMacPauseIndependent(_ workload: RunnerWorkload, publicationFailure: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let service = HostSettingsService(installation: installation, hostRequest: { request in
            switch request {
            case .setWorkloadPaused(let paused, let selected, let root):
                #expect(root == installation.hostRoot)
                try installation.saveWorkloadPaused(paused, workload: selected)
                return publicationFailure ? .cleanupFailed("The pause was saved, but queue visibility could not change.") : .saved
            case .setPaused(let paused):
                try installation.savePaused(paused)
                return publicationFailure ? .cleanupFailed("The pause was saved, but queue visibility could not change.") : .saved
            default: return .repositories(.init(selectedRepositoryIDs: [], choices: []), supportsWorkloadPauses: true)
            }
        })
        let patch = try JSONDecoder().decode(HostSettingsUpdate.self, from: Data("{\"scope\":\"paused\",\"paused\":true,\"workload\":\"\(workload.commandName)\"}".utf8))
        let saved = try await service.update(patch)
        #expect(saved.state == (publicationFailure ? "savedWithErrors" : "saved"))
        #expect(saved.errors == (publicationFailure ? ["The pause was saved, but queue visibility could not change."] : []))
        #expect(installation.pausedWorkloads() == [workload] && !installation.isPaused())
        _ = try await service.update(.paused(true))
        _ = try await service.update(.paused(false, workload: workload))
        #expect(installation.isPaused() && installation.pausedWorkloads().isEmpty)
        let settings = await service.getSettings(scope: .paused)
        let own = try #require(settings.settings.first { $0.key == workload.commandName + "Paused" })
        #expect(own.value == .bool(false) && own.activeValue == .bool(true))
        let updateID = UUID()
        try installation.pauseForUpdate(updateID)
        _ = try await service.update(.paused(false))
        let updating = await service.getSettings(scope: .paused)
        let whole = try #require(updating.settings.first { $0.key == "paused" })
        #expect(whole.value == .bool(false) && whole.activeValue == .bool(true))
        _ = try await service.update(.paused(true, workload: workload))
        try installation.finishUpdate(updateID)
        let resumed = await service.getSettings(scope: .paused)
        let queue = try #require(resumed.settings.first { $0.key == workload.commandName + "Paused" })
        #expect(queue.value == .bool(true) && queue.activeValue == .bool(true))
        #expect(!installation.isPaused())
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(HostSettingsUpdate.self, from: Data(#"{"scope":"paused","paused":true,"workload":null}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(HostSettingsUpdate.self, from: Data(#"{"scope":"paused","paused":true,"workload":"unrecognized"}"#.utf8))
        }
    }

    @Test func anOlderServiceKeepsWholeMacPauseEditableWithoutAdvertisingQueueEdits() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let legacy = try JSONDecoder().decode(HostSettingsBridgeResponse.self, from:
            Data(#"{"repositories":{"_0":{"selectedRepositoryIDs":[],"choices":[]}}}"#.utf8))
        enum LegacyRequest: Decodable { case getRepositories }
        let service = HostSettingsService(installation: installation, hostRequest: { request in
            switch request {
            case .getRepositories:
                _ = try JSONDecoder().decode(LegacyRequest.self, from: JSONEncoder().encode(request))
                return legacy
            case .setPaused(let value):
                try installation.savePaused(value)
                return .saved
            default:
                Issue.record("A service without workload pause support received a queue edit.")
                throw HostSettingsError("Unsupported request.")
            }
        })
        let catalog = await service.getSettings(scope: .paused)
        let whole = try #require(catalog.settings.first { $0.key == "paused" })
        #expect(whole.editable && whole.unavailableReason == nil)
        let queues = catalog.settings.filter { $0.key != "paused" }
        #expect(queues.count == 3)
        #expect(queues.allSatisfy { !$0.editable && $0.unavailableReason?.contains("Update") == true })
        for workload in RunnerWorkload.allCases {
            let failure = await #expect(throws: HostSettingsError.self) {
                try await service.update(.paused(true, workload: workload))
            }
            #expect(failure?.message.contains("Update") == true)
        }
        #expect(installation.pausedWorkloads().isEmpty && !installation.isPaused())
        try installation.saveWorkloadPaused(true, workload: .simulator)
        let downgraded = await service.getSettings(scope: .paused)
        let savedQueue = try #require(downgraded.settings.first { $0.key == "simulatorPaused" })
        #expect(savedQueue.value == .bool(true) && savedQueue.activeValue == .bool(false))
        _ = try await service.update(.paused(true))
        #expect(installation.isPaused())
        let paused = await service.getSettings(scope: .paused)
        #expect(paused.settings.allSatisfy { $0.activeValue == .bool(true) })
    }

    @Test func anUnavailableServiceKeepsEffectivePauseUnknown() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try installation.savePaused(true)
        try installation.saveWorkloadPaused(true, workload: .simulator)
        let service = HostSettingsService(installation: installation, hostRequest: { _ in
            throw HostSettingsError("The service connection was interrupted.")
        })
        let snapshot = await service.getSettings(scope: .paused)
        #expect(snapshot.settings.count == 4)
        #expect(snapshot.settings.allSatisfy { !$0.editable && $0.activeValue == nil && $0.unavailableReason == "The service connection was interrupted." })
        #expect(snapshot.settings.first { $0.key == "paused" }?.value == .bool(true))
        #expect(snapshot.settings.first { $0.key == "simulatorPaused" }?.value == .bool(true))
    }

    @Test func synchronizationFailureReportsSavedRepositorySelection() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = HostSettingsService(installation: HostInstallation(homeDirectory: root), hostRequest: { _ in
            .repositories(.init(selectedRepositoryIDs: [7], choices: [.init(id: 7, fullName: "owner/Project")]), synchronizationError: "GitHub is unavailable.")
        })
        let result = try await service.update(.githubRepositories(selectedRepositoryIDs: [7]))
        #expect(result.state == "savedWithErrors")
        #expect(result.errors == ["GitHub is unavailable."])
        #expect(result.settings.first?.value == .array([.integer(7)]))
    }

    @Test func storagePatchKeepsActiveStorageUntilNextLaunch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        let active = try service.installation.initializeStorage()
        let target = root.appending(path: "NextStorage")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let result = try await service.update(.storage(directory: target.path()))
        #expect(result.state == "saved")
        #expect(try service.installation.storage()?.directory == active.directory)
        let item = try #require(result.settings.first)
        #expect(item.appliesAt == "nextHostLaunchAfterMigration")
        #expect(item.value != item.activeValue)
    }

    @Test func buildServiceNullClearsOverrideWithoutChangingPool() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = service(at: root)
        _ = try await service.update(.buildService(path: "/Applications/Custom/SWBBuildService"))
        #expect(try service.installation.buildServiceExecutableURL()?.path() == "/Applications/Custom/SWBBuildService")
        _ = try await service.update(.buildService(path: nil))
        #expect(try service.installation.buildServiceExecutableURL() == nil)
        #expect(try service.pool.configuration() == nil)
    }

    @Test func xcodePatchSavesTheDeveloperDirectoryAndNullClearsIt() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let xcode = InstalledXcode(developerDirectory: URL(filePath: "/Applications/Xcode.app/Contents/Developer"), version: "27.2", build: "27B48")
        let service = HostSettingsService(installation: installation, installedXcodes: { [xcode] })
        let unset = try #require(await service.getSettings(scope: .xcode).settings.first)
        #expect(unset.value == .null)
        #expect(unset.choices.map(\.label) == ["Xcode 27.2 (27B48)"])
        #expect(unset.choices.map(\.value) == [.string("/Applications/Xcode.app/Contents/Developer")])

        // A trailing slash names the same Xcode.
        let saved = try await service.update(.xcode(developerDirectory: "/Applications/Xcode.app/Contents/Developer/"))
        #expect(saved.settings.first?.value == .string("/Applications/Xcode.app/Contents/Developer"))
        #expect(try installation.developerDirectory() == xcode.developerDirectory)
        // Jobs read the saved Xcode from the installation root that their job names.
        let hosted = try HostInstallation.hostedConfiguration(environment: [
            "XCODE_RUNNER_HOST_ROOT": installation.hostRoot.path(percentEncoded: false),
            "XCODE_RUNNER_HOST_STORAGE_DIRECTORY": root.appending(path: "Storage").path(percentEncoded: false),
        ])
        #expect(hosted?.developerDirectory == xcode.developerDirectory)

        _ = try await service.update(.xcode(developerDirectory: nil))
        #expect(try installation.developerDirectory() == nil)
        #expect(try service.pool.configuration() == nil)
    }

    @Test func unavailableAppReturnsSavedRepositorySelectionWithoutAllowingEdits() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        try Data(#"{"repositories":[{"id":7,"full_name":"owner/Project"}]}"#.utf8)
            .write(to: installation.hostRoot.appending(path: "github-host.json"))
        let service = HostSettingsService(installation: installation, hostRequest: { _ in throw HostSettingsError("Service unavailable.") })
        let snapshot = await service.getSettings(scope: .githubRepositories)
        let item = try #require(snapshot.settings.first)
        #expect(item.value == .array([.integer(7)]))
        #expect(!item.editable)
        #expect(item.unavailableReason == "Service unavailable.")
        #expect(item.readError == nil)
    }

    @Test(arguments: [
        #"{"scope":"pool","maximumConcurrentJobs":3,"path":"/elsewhere"}"#,
        #"{"scope":"pool","simulatorRetention":{"mode":"forever","minutes":20}}"#,
        #"{"scope":"pool","maximumConcurrentJobs":null}"#,
        #"{"scope":"buildService"}"#,
        #"{"scope":"xcode"}"#,
        #"{"scope":"xcode","developerDirectory":"Xcode.app/Contents/Developer"}"#,
        #"{"scope":"githubRepositories","selectedRepositoryIDs":[7,7]}"#,
    ])
    func rejectsFieldsThatDoNotBelongToTypedPatch(_ json: String) {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(HostSettingsUpdate.self, from: Data(json.utf8)) }
    }
}
