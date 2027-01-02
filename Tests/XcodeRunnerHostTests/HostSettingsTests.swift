import AppKit
import ComputeKit
import CoreGraphics
import Darwin
import Foundation
import Network
import Observation
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

enum ImageActivationFailure: CaseIterable, Equatable {
    case save, cancelBeforeActivation, cancelBeforeDrainCompletes
}
enum GuestCapacityChange: CaseIterable, Equatable { case none, cancel, limitReduced }

private final class CapacityDeliveryClock: HostDeadlineClock {
    typealias Instant = ContinuousClock.Instant
    private let clock = ManualClock()
    let delivery = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    var now: Instant { clock.now }
    var minimumResolution: Duration { clock.minimumResolution }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        do { try await clock.sleep(until: deadline, tolerance: tolerance) }
        catch {
            delivery.continuation.yield(())
            let cleanup = Task { for await _ in release.stream {} }
            await cleanup.value
            throw error
        }
    }
}

@MainActor
func closeAuditLogs(_ hosts: HostSettingsModel...) async {
    for host in hosts {
        do { try await host.audit.close() }
        catch { Issue.record(error) }
    }
}

@MainActor
func serviceWindow(_ settings: HostSettingsModel, pane: HostPane? = nil) -> ClientWindowModel {
    let pairing = PairedMacs(store: MemorySecretStore(), name: settings.management.name, role: .client, browses: false)
    return ClientWindowModel(pairing: pairing, service: settings, pane: pane)
}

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
        settings.storageDidBecomeAvailable(try settings.installation.initializeStorage(at: root.appending(path: "Active")))
        settings.hostState = .running
        await settings.refreshPoolStatus()
        let slots = await settings.readRunnerSlots()
        let report = HostSettingsReport(settings)
        #expect(slots.state == "unknown")
        #expect(report.jobSummary == "Not configured")
        #expect(report.runnerUnavailableReason == nil)
        #expect(report.overviewStatus.warning == nil)
        let activity = RunnerActivity(sample: nil, report: report)
        #expect(activity.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(activity.sidebarStatus?.warning == "Set a limit to configure the shared execution pool.")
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
        #expect(settings.poolStatus?.usedSlots == 0)
        #expect(settings.pool.directory == settings.installation.poolDirectory)
        try await settings.audit.close()
        try FileManager.default.removeItem(at: root)
    }

    @Test func vmSetupPreservesWireFieldsAndProgressMessages() throws {
        let folder = "/Volumes/VM/Image"
        let states: [([String: String], VMSetupStatus.Phase)] = [
            ([:], .idle),
            (["step": "Preparing runtime assets"], .running("Preparing runtime assets")),
            (["step": "Verifying", "directory": folder], .running("Verifying")),
            (["directory": folder], .attached(notice: nil)),
            (["directory": folder, "notice": "Already attached."], .attached(notice: "Already attached.")),
            (["directory": folder, "error": "Verification failed."], .failed("Verification failed."))
        ]
        for (fields, phase) in states {
            let status = try JSONDecoder().decode(VMSetupStatus.self, from: JSONEncoder().encode(fields))
            #expect(status.phase == phase)
            let encoded = try JSONEncoder().encode(status)
            #expect(try JSONDecoder().decode([String: String].self, from: encoded) == fields)
        }
    }

    @Test func vmSetupRequiresConsentAndKeepsTheRunnerOffUntilVerification() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let xcode = InstalledXcode(application: URL(filePath: "/Applications/Xcode.app"), version: "27.3", build: nil)
        let settings = HostSettingsModel(installation: HostInstallation(homeDirectory: root), installedXcodes: { [xcode] })
        defer { await closeAuditLogs(settings) }
        settings.restartHost = {}
        await settings.configureDefaultPool()
        await settings.refreshPoolStatus()
        let before = try settings.pool.configuration()
        let (stream, continuation) = AsyncStream<VMSetupSubmission>.makeStream()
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
        let native = try VMCommand.Setup.parse(args + ["--accept-guest-xcode-license"])
        #expect(!native.acceptGuestMacOSLicense)
        _ = try native.request()
        let existing = try VMCommand.Setup.parse(["--existing", "--image", "/Volumes/VM", "--accept-guest-macos-license"])
        #expect(throws: (any Error).self) { try existing.request() }
        let command = try VMCommand.Setup.parse(args + [
            "--restore-image", "/Volumes/Tahoe.ipsw", "--accept-guest-xcode-license", "--accept-guest-macos-license",
            "--ios-runtime-build", "22G86", "--ios-runtime-build", "24C64"
        ])
        let request = try JSONDecoder().decode(VMSetupRequest.self, from: JSONEncoder().encode(command.request()))
        guard case .settings(let report) = await settings.answer(.prepareVM(request)) else {
            Issue.record("The service refused a new image with an installed Xcode.")
            return
        }
        #expect(report.vmSetup?.isRunning == true)
        #expect(!report.canRestart)
        #expect(report.maximumVMCount == 0)
        #expect(throws: HostSettingsError.self) { try settings.prepareVM(request) }
        guard case .refused(let reason) = await settings.answer(.configureRunner(.init(vmCount: 1))) else {
            Issue.record("The service enabled public VMs during setup.")
            return
        }
        #expect(reason.contains("Prepare and verify a VM image"))
        continuation.finish()
        var iterator = stream.makeAsyncIterator()
        guard case .create(_, let selected, "/Volumes/Tahoe.ipsw", true, true, let builds) = await iterator.next()?.request else {
            Issue.record("The VM installer never received the request.")
            return
        }
        #expect(selected == path)
        #expect(builds == ["22G86", "24C64"])
        #expect(await iterator.next() == nil)
        #expect(try settings.pool.configuration() == before)
    }

    #if arch(arm64)
    @Test func guestSetupTimesOutWhenTheConsoleAcceptsButDoesNotSendItsGreeting() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let peer = Mutex<NWConnection?>(nil)
        listener.newConnectionHandler = { connection in
            peer.withLock { $0 = connection }
            connection.start(queue: .global())
        }
        listener.start(queue: .global())
        defer {
            listener.cancel()
            peer.withLock { $0 }?.cancel()
        }
        try await waitUntil { (listener.port?.rawValue ?? 0) != 0 }
        let port = try #require(listener.port)
        await #expect(throws: HostSettingsError.self) {
            _ = try await VMSetupTransport(port: port.rawValue, deadline: .now + .seconds(1))
        }
        #expect(peer.withLock { $0 != nil })
    }

    @Test func guestSetupRecognizesOptionsAndChecksTheForegroundWindow() throws {
        let context = try #require(CGContext(
            data: nil, width: 1600, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        ))
        let checkbox = CGRect(x: 600, y: 490, width: 16, height: 16)
        let option = CGRect(x: 600, y: 490, width: 225, height: 20)
        context.setFillColor(red: 0, green: 0.4, blue: 1, alpha: 1)
        context.fill(checkbox)
        let image = try #require(context.makeImage())
        let analytics = VMSetupScreen(image: image, labels: [("v Share Mac Analytics with Apple", option)])
        #expect(try analytics.checked("Share Mac Analytics with Apple"))
        let signIn = VMSetupScreen(image: image, labels: [("Other Sign-In Options v", option)])
        #expect(try signIn.require("Other Sign-In Options", exact: false) == option)

        let menu = CGRect(x: 48, y: 5, width: 75, height: 20)
        let shell: [VMSetupScreen.Label] = [("builder - -zsh - 120x30", option), ("Last login: Sat Dec 19 on console", option)]
        #expect(!VMSetupScreen(image: image, labels: shell + [("Terminal", option)]).hasTerminalPrompt)
        #expect(VMSetupScreen(image: image, labels: shell + [("Terminal", menu)]).hasTerminalPrompt)

        let agreement = CGRect(x: 1090, y: 750, width: 55, height: 24)
        let confirmation = CGRect(x: 830, y: 564, width: 55, height: 24)
        let sheet: [VMSetupScreen.Label] = [
            ("macOS Software License", option), ("I have read and agree to the terms", option),
            ("Agree", agreement), ("Disagree", confirmation)
        ]
        #expect(!VMSetupScreen(image: image, labels: sheet).confirmsMacOSLicense)
        let license = VMSetupScreen(image: image, labels: sheet + [("Agree", confirmation)])
        #expect(license.confirmsMacOSLicense)
        #expect(try license.require("Agree", in: VMSetupScreen.sheet) == confirmation)
    }

    private func waitForSetupFailure(_ settings: HostSettingsModel) async throws {
        try await waitForObservation { settings.vmSetup?.isRunning != true }
        if case .failed = settings.vmSetup?.phase { return }
        Issue.record("The VM setup request finished without reporting the expected failure.")
    }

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
        defer { await closeAuditLogs(settings) }
        let monitor = Task { await VMDeployment.monitor(settings) }
        defer { monitor.cancel() }
        try await waitForObservation { settings.vmSetup != nil }
        for _ in 0..<2 {
            try settings.prepareVM(.existing(directory: directory.path))
            try await waitForSetupFailure(settings)
            #expect(settings.maximumVMCount == 0)
            #expect(!FileManager.default.fileExists(atPath: settings.installation.hostRoot.appending(path: "public-vm.json").path))
        }
        #expect(try Data(contentsOf: marker) == Data([1]))
        monitor.cancel()
        await monitor.value
        #expect(settings.vmSetup == nil)
    }

    @available(macOS 27, *)
    @Test(arguments: [false, true])
    func failedImageReplacementPreservesTheRunningDeploymentAndCanRetry(_ paused: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
        settings.hostState = .running
        settings.maximumVMCount = 2
        try await settings.pool.configureHosted(.init(maximumConcurrentJobs: 2, vmCount: 2))
        let initial = try VMStorage.createImageDirectory(root.appending(path: "OldImage"))
        let deployment = VMDeployment(initial: initial, repositoryID: 7, coordinator: nil, pairing: settings.management.hostID)
        let file = settings.installation.hostRoot.appending(path: "public-vm.json")
        let data = try JSONEncoder().encode(deployment)
        try data.write(to: file)
        let storage = try VMStorage(initial: initial, record: VMDeployment.storageRecord(initial, repositoryID: 7,
                                                                                       pairing: deployment.pairing, installation: settings.installation))
        try storage.pin()
        let controls = PublicRunnerControls(installation: settings.installation, storage: storage, pinnedRepositoryID: 7)
        controls.attach(to: settings, count: 2)
        settings.vmControls = controls
        await controls.apply(.init(id: UUID(), operation: .setPaused(paused)))
        let before = try settings.pool.configuration()
        var activated = false
        let watcher = Task {
            await VMDeployment.watchForReplacement(settings, deployment: deployment, coordinator: nil, controls: controls) { _ in activated = true }
        }
        defer { watcher.cancel() }
        try await waitForObservation { settings.vmSetup != nil }
        let native = try #require(try await settings.pool.reserveAvailableSlot())
        for _ in 0..<2 {
            try settings.prepareVM(.existing(directory: root.appending(path: "InvalidCandidate").path))
            try await waitForSetupFailure(settings)
            #expect(try Data(contentsOf: file) == data)
            #expect(controls.storage === storage)
            #expect(controls.pinnedRepositoryID == 7)
            #expect(controls.isPaused == paused)
            #expect(try settings.pool.configuration() == before)
            #expect(!activated)
        }
        try settings.prepareVM(.existing(directory: initial.path))
        try await waitForObservation { settings.vmSetup?.isRunning != true }
        let notice = "This image is already attached. Verification was not repeated."
        #expect(settings.vmSetup?.phase == .attached(notice: notice))
        #expect(try Data(contentsOf: file) == data)
        #expect(!activated)
        let report = HostSettingsReport(settings)
        #expect(report.vmSetup == nil)
        #expect(report.vmSetupWarning == nil)
        #expect(report.vmReplacement == settings.vmSetup)
        struct LegacyVMReport: Decodable {
            let vmSetup: VMSetupStatus?
            let maximumVMCount: Int?
        }
        let legacy = try JSONDecoder().decode(LegacyVMReport.self, from: JSONEncoder().encode(report))
        #expect(legacy.vmSetup == nil)
        #expect(legacy.maximumVMCount == 2)
        let output = try JSONEncoder().encode(HostControl.Status.Output(report))
        let json = try #require(try JSONSerialization.jsonObject(with: output) as? [String: Any])
        #expect((json["vmSetup"] as? [String: Any])?["notice"] as? String == notice)
        try FileManager.default.moveItem(at: initial, to: root.appending(path: "MovedOldImage"))
        try FileManager.default.createDirectory(at: initial, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let marker = initial.appending(path: "keep")
        try Data([2]).write(to: marker)
        try settings.prepareVM(.existing(directory: initial.path))
        try await waitForSetupFailure(settings)
        #expect(try Data(contentsOf: marker) == Data([2]))
        #expect(try Data(contentsOf: file) == data)
        try await native.withDescriptor { _ in }
        watcher.cancel()
        await watcher.value
        #expect(settings.vmSetup == nil)
    }

    @available(macOS 27, *)
    @Test func retiredImageReferencesKeepSavedMovesAcrossLaterAttachments() throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        try files.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let original = root.appending(path: "Original")
        let moved = try VMStorage.createImageDirectory(root.appending(path: "Moved"))
        let pairing = UUID()
        let image = VMDeployment(initial: original, repositoryID: 7, coordinator: nil, pairing: pairing, storageID: UUID())
        let record = VMDeployment.storageRecord(original, repositoryID: 7, pairing: pairing,
                                               storageID: image.storageID, installation: installation)
        // A completed move stores the current directory in this record; the original folder can be absent.
        try VMStorage(initial: moved, record: record).pin()
        let next = VMDeployment(initial: root.appending(path: "Next"), repositoryID: 7, coordinator: nil,
                                pairing: pairing, storageID: UUID(), retiring: image)
        let last = VMDeployment(initial: root.appending(path: "Last"), repositoryID: 7, coordinator: nil,
                                pairing: pairing, storageID: UUID(), retiring: next)
        let file = installation.hostRoot.appending(path: "public-vm.json")
        try JSONEncoder().encode(last).write(to: file)
        let restored = try #require(try VMDeployment.load(in: installation))
        let reference = try #require(restored.storageReference(for: original, repositoryID: 7, pairing: pairing))
        #expect(reference.storageID == image.storageID)
        let storage = try reference.storage(in: installation)
        #expect(storage.directory == moved)
        try storage.checkActive()
        #expect(restored.storageReference(for: original, repositoryID: 8, pairing: pairing) == nil)
        let rebound = VMDeployment(initial: original, repositoryID: 7, coordinator: nil, pairing: pairing,
                                   storageID: UUID(), retiring: restored)
        let later = VMDeployment(initial: root.appending(path: "Later"), repositoryID: 7, coordinator: nil,
                                  pairing: pairing, storageID: UUID(), retiring: rebound)
        #expect(later.storageReference(for: original, repositoryID: 7, pairing: pairing)?.storageID == rebound.storageID)
        try files.removeItem(at: record)
        #expect(throws: CocoaError.self) { try reference.storage(in: installation) }
    }

    @available(macOS 27, *)
    @Test(arguments: [false, true])
    func initialSetupBindsCoordinatorWhileQueuedAndWaiting(_ waiting: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecretStore()
        let coordinator = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        try store.write(JSONEncoder().encode(HostManagement.Record(hostID: UUID(), coordinator: coordinator)))
        let management = HostManagement(store: store, name: "Runner", advertises: false)
        let settings = HostSettingsModel(installation: HostInstallation(homeDirectory: root), management: management)
        defer { await closeAuditLogs(settings) }
        try await settings.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 0, shareSimulatorSlots: true))
        let (requests, continuation) = AsyncStream<VMSetupSubmission>.makeStream()
        defer { continuation.finish() }
        settings.vmSetupRequests = continuation
        settings.vmSetup = VMSetupStatus()
        try settings.prepareVM(.existing(directory: root.path))
        if !waiting { await management.stopManagement() }
        var iterator = requests.makeAsyncIterator()
        let submission = try #require(await iterator.next())
        #expect(submission.coordinator == coordinator)
        if waiting {
            let native = try #require(try await settings.pool.reserveAvailableSlot())
            defer { withExtendedLifetime(native) {} }
            let check = Task {
                try await submission.withInitialGuest(in: settings) {
                    Issue.record("An initial setup started a guest while the native slot was occupied.")
                }
            }
            defer { check.cancel() }
            // Keep capacity occupied until setup rejects the old coordinator, without starting a guest.
            // A second request still cannot enter; the original queued submission owns setup.
            #expect(throws: HostSettingsError.self) { try settings.prepareVM(.existing(directory: root.path)) }
            await management.stopManagement()
            await withTaskCancellationHandler {
                await #expect(throws: HostLinkError.self) { try await check.value }
            } onCancel: { check.cancel() }
        } else {
            #expect(throws: HostLinkError.self) { try submission.checkCoordinator(in: settings) }
        }
        #expect(try settings.pool.configuration()?.vmCount == 0)
    }

    @available(macOS 27, *)
    @Test func replacementRejectsOverlappingImageTreesBeforeCreatingFiles() throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let active = try VMStorage.createImageDirectory(root.appending(path: "Active"))
        let disposable = try VMStorage.createImageDirectory(active.appending(path: VMGuestInfo.directoryName(1)))
        let nested = try VMStorage.createImageDirectory(disposable.appending(path: "Candidate"))
        let marker = nested.appending(path: "template")
        try Data([1]).write(to: marker)
        #expect(throws: HostSettingsError.self) { try VMStorage.checkImageLocation(nested, against: active) }
        #expect(throws: HostSettingsError.self) { try VMStorage.checkImageLocation(active, against: nested) }
        let requested = disposable.appending(path: "New Candidate")
        #expect(throws: HostSettingsError.self) { try VMStorage.createImageDirectory(requested, excluding: active) }
        #expect(!files.fileExists(atPath: requested.path))
        #expect(try Data(contentsOf: marker) == Data([1]))
        #expect(try VMStorage.checkImageLocation(active, against: active) == .same)
        let other = try VMStorage.createImageDirectory(root.appending(path: "Other"), excluding: active)
        #expect(try VMStorage.checkImageLocation(other, against: active) == .other)
        let link = root.appending(path: "Selected")
        try files.createSymbolicLink(at: link, withDestinationURL: other)
        let selected = try #require(try VMStorage.existingImageDirectory(at: link.path, replacing: active))
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: nested)
        #expect(selected == other.resolvingSymlinksInPath())
        #expect(try VMStorage.checkImageLocation(selected, against: active) == .other)
        #expect(throws: HostSettingsError.self) { try VMStorage.existingImageDirectory(at: link.path, replacing: active) }
        #expect(try VMStorage.existingImageDirectory(at: active.path, replacing: active) == nil)
    }

    @available(macOS 27, *)
    @Test func inspectedRestoreFileRejectsReplacementAndPreservesUnownedCleanupTargets() throws {
        let files = FileManager.default
        let owned = try VMStorage.createTemporaryDirectory()
        defer { try? owned.removeDirectory() }
        let url = owned.directory.appending(path: "Restore.ipsw")
        try Data([1]).write(to: url)
        let inspected = try VMFiles.InputFileState(url.path)
        try inspected.check()
        let original = owned.directory.appending(path: "Original.ipsw")
        try files.moveItem(at: url, to: original)
        try Data([2]).write(to: url)
        #expect(throws: HostSettingsError.self) { try inspected.check() }
        #expect(throws: HostSettingsError.self) { try inspected.remove() }
        #expect(try Data(contentsOf: url) == Data([2]))
        #expect(try Data(contentsOf: original) == Data([1]))
        let replacement = try VMFiles.InputFileState(url.path)
        try Data([2, 3]).write(to: url)
        #expect(throws: HostSettingsError.self) { try replacement.check() }
        try replacement.remove()
        try replacement.remove()
        #expect(!files.fileExists(atPath: url.path))
    }

    @available(macOS 27, *)
    @Test func provisioningValidatesTheRuntimeDisksAndArchive() throws {
        let files = FileManager.default
        let owned = try VMStorage.createTemporaryDirectory()
        defer { try? owned.removeDirectory() }
        let directory = owned.directory
        let tools = directory.appending(path: "Tools.asif")
        let runner = directory.appending(path: "Runner.tar.gz")
        let runtime = directory.appending(path: "Runtime.dmg")
        let manifest = directory.appending(path: "runtimes")
        let app = directory.appending(path: "XcodeHomeRunner.app/Contents")
        let main = app.appending(path: "MacOS/XcodeHomeRunner")
        let signature = app.appending(path: "_CodeSignature/CodeResources")
        for file in [main, signature] {
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        // File fixtures exercise the admission receipts without installing or booting a VM.
        for file in [tools, runner, runtime] { try Data([1]).write(to: file) }
        try Data("BUILD\t\(runtime.path)\n".utf8).write(to: manifest)
        let prepared = try VMDeployment.PreparedProvisioning(directory: directory, tools: tools, runner: runner, builds: ["BUILD", "BUILD"])
        try prepared.check()
        try files.moveItem(at: runtime, to: directory.appending(path: "Original.dmg"))
        try Data([2]).write(to: runtime)
        #expect(throws: HostSettingsError.self) { try prepared.check() }
        try files.removeItem(at: runtime)
        #expect(throws: (any Error).self) { try prepared.check() }
        try Data([1]).write(to: runtime)
        let retried = try VMDeployment.PreparedProvisioning(directory: directory, tools: tools, runner: runner, builds: ["BUILD"])
        try retried.check()
        try Data([1, 2]).write(to: runner)
        #expect(throws: HostSettingsError.self) { try retried.check() }
        let verifiedApp = try VMDeployment.PreparedProvisioning(directory: directory, tools: tools, runner: runner, builds: ["BUILD"])
        try Data([1, 2]).write(to: signature)
        #expect(throws: HostSettingsError.self) { try verifiedApp.check() }
        #expect(throws: HostSettingsError.self) {
            try VMDeployment.PreparedProvisioning(directory: directory, tools: tools, runner: runner, builds: ["OTHER"])
        }
        try files.removeItem(at: manifest)
        let withoutRuntimes = try VMDeployment.PreparedProvisioning(directory: directory, tools: tools, runner: runner, builds: [])
        try withoutRuntimes.check()
    }

    @available(macOS 27, *)
    @Test func hostPreparationUsesExecutableTemporaryStorage() async throws {
        let owned = try VMStorage.createTemporaryDirectory()
        defer { try? owned.removeDirectory() }
        #expect(owned.directory.deletingLastPathComponent().path == URL.temporaryDirectory.resolvingSymlinksInPath().path)
        let executable = owned.directory.appending(path: "Probe")
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: executable)
        let process = Process()
        process.executableURL = executable
        let status = try await withCheckedThrowingContinuation { (exit: CheckedContinuation<Int32, any Error>) in
            process.terminationHandler = { _ in exit.resume(returning: process.terminationStatus) }
            do { try process.run() } catch { exit.resume(throwing: error) }
        }
        #expect(status == 0)
    }

    @available(macOS 27, *)
    @Test func preparationCleanupPreservesAReplacedDirectory() throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let url = try VMStorage.createImageDirectory(root.appending(path: "Preparation"))
        let owned = try VMStorage.Location(url)
        let retired = root.appending(path: "Moved Preparation")
        try files.moveItem(at: url, to: retired)
        try VMStorage.createImageDirectory(url)
        let marker = url.appending(path: "unrelated")
        try Data([1]).write(to: marker)
        #expect(throws: HostSettingsError.self) { try owned.removeDirectory() }
        #expect(try Data(contentsOf: marker) == Data([1]))
        #expect(files.fileExists(atPath: retired.path))
        let replacement = try VMStorage.Location(url)
        try replacement.removeDirectory()
        #expect(!files.fileExists(atPath: url.path))
    }

    @available(macOS 27, *)
    @Test func imageGenerationsKeepLegacyRecordsAndCanReuseRetiredPaths() throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        try files.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let original = try VMStorage.createImageDirectory(root.appending(path: "Image"))
        // This is the released deployment schema, before storage generation IDs were saved.
        struct LegacyDeployment: Encodable {
            let initial: URL
            let pairing: UUID
            let repositoryID: Int?
        }
        let oldData = try JSONEncoder().encode(LegacyDeployment(initial: original, pairing: UUID(), repositoryID: 7))
        let legacy = try JSONDecoder().decode(VMDeployment.self, from: oldData)
        #expect(legacy.storageID == nil)
        let oldRecord = VMDeployment.storageRecord(original, repositoryID: legacy.repositoryID, pairing: legacy.pairing, installation: installation)
        let oldStorage = try VMStorage(initial: original, record: oldRecord)
        try oldStorage.pin()
        let oldSelection = try Data(contentsOf: oldRecord)
        let other = try VMStorage.createImageDirectory(root.appending(path: "Other"))
        let active = VMDeployment(initial: other, repositoryID: legacy.repositoryID, coordinator: nil, pairing: legacy.pairing, storageID: UUID())
        let activeRecord = VMDeployment.storageRecord(other, repositoryID: active.repositoryID, pairing: active.pairing,
                                                     storageID: active.storageID, installation: installation)
        let activeStorage = try VMStorage(initial: other, record: activeRecord)
        try activeStorage.pin()
        let activeSelection = try Data(contentsOf: activeRecord)
        let selectedFile = installation.hostRoot.appending(path: "public-vm.json")
        let selected = try JSONEncoder().encode(active)
        try selected.write(to: selectedFile)
        try files.moveItem(at: original, to: root.appending(path: "Retired"))
        let reused = try VMStorage.createImageDirectory(original)
        #expect(throws: HostSettingsError.self) { try oldStorage.checkActive() }
        let candidate = VMDeployment(initial: reused, repositoryID: legacy.repositoryID, coordinator: nil,
                                     pairing: legacy.pairing, storageID: UUID())
        let candidateRecord = VMDeployment.storageRecord(reused, repositoryID: candidate.repositoryID, pairing: candidate.pairing,
                                                        storageID: candidate.storageID, installation: installation)
        #expect(candidateRecord != oldRecord && candidateRecord != activeRecord)
        let candidateStorage = try VMStorage(initial: reused, record: candidateRecord)
        try candidateStorage.pin()
        try activeStorage.checkActive()
        #expect(try Data(contentsOf: oldRecord) == oldSelection)
        #expect(try Data(contentsOf: activeRecord) == activeSelection)
        #expect(try Data(contentsOf: selectedFile) == selected)
        let restored = try JSONDecoder().decode(VMDeployment.self, from: JSONEncoder().encode(candidate))
        #expect(restored.storageID == candidate.storageID)
        let restoredRecord = VMDeployment.storageRecord(restored.initial, repositoryID: restored.repositoryID, pairing: restored.pairing,
                                                       storageID: restored.storageID, installation: installation)
        try VMStorage(record: restoredRecord).checkActive()
    }

    @available(macOS 27, *)
    @Test func candidateValidationCleansBothGuestSlotsAndPreservesAReplacedFolder() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try VMStorage.createImageDirectory(root.appending(path: "Candidate"))
        // These files exercise storage cleanup only; no VM is installed or booted.
        let inputs = ["HardwareModel", "System.asif", "Cache.asif", "AuxiliaryStorage"]
        for name in inputs { try Data([1]).write(to: directory.appending(path: name)) }
        let storage = try VMStorage(initial: directory, record: root.appending(path: "selection.json"))
        let deployment = VMDeployment(initial: directory, repositoryID: 7, coordinator: nil, pairing: UUID())
        let cleanup = VMGuestCleanup()
        var candidate = try VMDeployment.PreparedImage(deployment: deployment, storage: storage, image: VMImage(root: directory), guestCleanup: cleanup)
        let guests = PublicRunnerStatus.supportedVMCounts.map { directory.appending(path: VMGuestInfo.directoryName($0)) }
        for guest in guests {
            try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: false)
            try Data([1]).write(to: guest.appending(path: "interrupted"))
        }
        try candidate.checkStorageAndDiscardGuests()
        #expect(guests.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        try FileManager.default.createDirectory(at: guests[0], withIntermediateDirectories: false)
        for file in try VMFiles.guestSources(in: directory) {
            #expect(clonefile(file.path, guests[0].appending(path: file.lastPathComponent).path, UInt32(CLONE_NOFOLLOW)) == 0)
        }
        try candidate.checkStorageAndDiscardGuests()
        try FileManager.default.createDirectory(at: guests[1], withIntermediateDirectories: false)
        let interrupted = guests[1].appending(path: "keep-until-inputs-are-valid")
        try Data([1]).write(to: interrupted)
        try FileManager.default.removeItem(at: directory.appending(path: "Cache.asif"))
        #expect(throws: HostSettingsError.self) { try candidate.checkStorageAndDiscardGuests() }
        #expect(try Data(contentsOf: interrupted) == Data([1]))
        try Data([1]).write(to: directory.appending(path: "Cache.asif"))
        #expect(throws: HostSettingsError.self) { try candidate.checkStorageAndDiscardGuests() }
        candidate = try VMDeployment.PreparedImage(deployment: deployment, storage: storage, image: candidate.image, guestCleanup: cleanup)
        try candidate.checkStorageAndDiscardGuests()
        try FileManager.default.moveItem(at: directory, to: root.appending(path: "Original"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let replacement = guests[1].appending(path: "keep")
        try FileManager.default.createDirectory(at: guests[1], withIntermediateDirectories: true)
        for name in inputs { try Data([2]).write(to: directory.appending(path: name)) }
        try Data([2]).write(to: replacement)
        #expect(throws: HostSettingsError.self) { try candidate.checkStorageAndDiscardGuests() }
        #expect(try Data(contentsOf: replacement) == Data([2]))
    }
    #endif

    @Test func vmLimitsShareOneSaveButNeverCountAsNativeSlots() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
        let pool = settings.pool
        // A pre-VM pool record, with an explicit zero for one workload.
        try FileManager.default.createDirectory(at: pool.directory, withIntermediateDirectories: true)
        try Data(#"{"maximumConcurrentJobs":3,"macOSJobs":2,"checkJobs":0,"simulatorRetention":{"mode":"forever"}}"#.utf8)
            .write(to: pool.directory.appending(path: "configuration.json"))
        let legacy = try #require(try pool.configuration())
        #expect(legacy.vmCount == nil)
        #expect(legacy.shareSimulatorSlots == nil)
        var draft = PoolSettingsDraft()
        draft.reset(to: legacy)
        draft.vmCount = 2
        draft.shareSimulatorSlots = true
        var external = legacy
        external.vmCount = 1
        external.macOSJobs = 5
        draft.update(from: external)
        draft.update(from: external)
        let pending = try draft.changes(isNewPool: false)
        #expect(pending.expected?.vmCount == nil)
        #expect(pending.shareSimulatorSlots == true)
        #expect(pending.expected?.macOSJobs == 5)
        draft.revert()
        #expect(draft.vmCount == 1)
        #expect(!draft.shareSimulatorSlots)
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
            Issue.record("The service rejected the verified capacity.")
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

    #if arch(arm64)
    @available(macOS 27, *)
    @Test(arguments: [RunnerServiceState.preparingVM, .waitingForJob])
    func simulatorReclaimsAnUnassignedGuestBeforeStartingAndAllowsRewarming(_ phase: RunnerServiceState) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 1
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 1, shareSimulatorSlots: true))
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 1)
        let slot = PublicVMSlot(1, controls: controls)
        let started = AsyncStream<Void>.makeStream()
        var stopped = false
        let guest = Task {
            try await slot.runIfAvailable {
                slot.state = phase
                started.continuation.yield()
                defer { stopped = true }
                try await Task.sleep(for: .seconds(30))
            }
        }
        defer { guest.cancel() }
        for await _ in started.stream { break }
        let pool = HostExecutionPool(directory: host.pool.directory)
        let waiter = try await pool.enqueue(requestedAt: Date())
        #expect(try await pool.excessVMs().isEmpty)
        let reservation = try #require(try await pool.reserve(waiter))
        try await reservation.waitUntilReady()
        #expect(stopped)
        try await guest.value
        try await reservation.withDescriptor { _ in
            let replacement = try await pool.reserveVM(1, forJob: false)
            #expect(replacement == nil)
        }
        #expect(try await pool.status()?.activeJobCount == 0)
        var warmed = false
        try await slot.runIfAvailable { warmed = true }
        #expect(warmed)
    }

    @available(macOS 27, *)
    @Test func publicVMClaimKeepsTheSharedSlotUntilGuestCleanup() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 1
        host.hostState = .running
        host.storageDidBecomeAvailable(try host.installation.initializeStorage(at: root.appending(path: "Active")))
        let pool = host.pool
        try await pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 1, vmCount: 1, shareSimulatorSlots: true))
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 1)
        controls.updateRepositories([.init(id: 7, fullName: "owner/App", isPrivate: false, visibility: "public")])
        host.vmControls = controls
        let slot = PublicVMSlot(1, controls: controls)
        try await slot.runIfAvailable {
            try await slot.claim(7, name: "owner/App")
            slot.release()
            #expect(try await pool.status()?.freeSlots == 1)
            try await slot.claim(7, name: "owner/App")
            #expect(try await pool.reserveAvailableSlot() == nil)
            await host.refreshPoolStatus()
            let report = HostSettingsReport(host)
            let slots = await host.readRunnerSlots()
            #expect(slots.available == 2)
            #expect(slots.activity == "1 running")
            #expect(report.jobCounts?.active == 1)
            #expect(slots.workloads?.first?.summary == "1 of 1 in use · 1 used by VMs · 0 waiting")
            #expect(slots.workloads?.first?.capacity == "1 of 1")
            #expect(report.poolStatus?.usedSlots == 1)
            #expect(report.activeJobsForRestart == 1)
            var sampler = RunnerMetricSampler()
            let draining = PublicRunnerStatus(repositoryID: 0, repository: nil, state: .finishing,
                details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                               hostSample: sampler.sample(), isPaused: true, vmCount: 1, hosted: true))
            let mac = RunnerMacStatus(name: "Mini", slots: slots, publicVM: draining)
            #expect(mac.publicVM?.availability == "Paused")
            try await RunnerWorkload.macOS.pool(in: pool).withSlot {}
            try await RunnerWorkload.checks.pool(in: pool).withSlot {}
            try slot.consume(7)
            slot.release()
            #expect(controls.activeSlots == [1])
            let updating = try await host.updateStatus()
            #expect(updating.pending["vmWorkers"] == 1)
            #expect(!updating.ready)
            #expect(try await pool.reserveAvailableSlot() == nil)
            #expect(try await pool.excessVMs().isEmpty)
        }
        #expect(controls.activeSlots.isEmpty)
        #expect(controls.activeGuestWorkers == 0)
        #expect(try await pool.reserveAvailableSlot() != nil)
    }

    @available(macOS 27, *)
    @Test(arguments: GuestCapacityChange.allCases)
    func imageVerificationReclaimsTheOnlyIdleSharedGuestAndHandlesLiveChanges(_ change: GuestCapacityChange) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 2
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 2, shareSimulatorSlots: true))
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 2)
        let slot = PublicVMSlot(1, controls: controls)
        let started = AsyncStream<Void>.makeStream()
        let idle = AsyncStream<Void>.makeStream()
        let cleaning = AsyncStream<Void>.makeStream()
        let cleaned = AsyncStream<Void>.makeStream()
        let acquired = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { idle.continuation.finish(); cleaned.continuation.finish(); release.continuation.finish() }
        var cleanupFinished = false
        let old = Task {
            try await slot.runIfAvailable {
                try await VMImage.withCleanup {
                    slot.state = .waitingForJob
                    started.continuation.yield()
                    for await _ in idle.stream { break }
                } cleanup: {
                    cleaning.continuation.yield()
                    for await _ in cleaned.stream { break }
                    cleanupFinished = true
                }
            }
        }
        defer { old.cancel() }
        for await _ in started.stream { break }
        var admitted = false
        var pressureChecked = false
        let waiting = Task {
            defer { acquired.continuation.finish() }
            return try await VMDeployment.withGuestCapacity(in: host, number: 2,
                                                            acceptsSlot: { 2 <= (try VMDeployment.replacementSlotCapacity(in: host, controls: controls)) }, memoryPressure: {
                pressureChecked = true
                #expect(cleanupFinished)
                return 0
            }) {
                admitted = true
                acquired.continuation.yield()
                for await _ in release.stream { break }
            }
        }
        defer { waiting.cancel() }
        for await _ in cleaning.stream { break }
        #expect(!admitted)
        #expect(!pressureChecked)
        switch change {
        case .cancel: waiting.cancel()
        case .limitReduced:
            try await host.pool.configureHosted(.init(vmCount: 1))
            // The saved count takes effect before a controller waiting for Simulator cleanup has refreshed.
        case .none: break
        }
        cleaned.continuation.yield()
        try await old.value
        switch change {
        case .cancel:
            await #expect(throws: CancellationError.self) { try await waiting.value }
        case .limitReduced:
            let outcome = try await waiting.value
            #expect(outcome == .slotChanged)
            #expect(!admitted)
            #expect(!pressureChecked)
        case .none:
            for await _ in acquired.stream { break }
            #expect(admitted)
            release.continuation.yield()
            #expect(try await waiting.value == .performed)
        }
        try await host.pool.withSlot {}
        #expect(try host.pool.configuration()?.vmCount == (change == .limitReduced ? 1 : 2))
    }

    @available(macOS 27, *)
    @Test(arguments: [false, true])
    func imageReplacementRejectsUnpairingWhileWaitingForGuestAdmission(_ parked: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecretStore()
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        try store.write(JSONEncoder().encode(HostManagement.Record(hostID: UUID(), coordinator: pairing)))
        let management = HostManagement(store: store, name: "Runner", advertises: false)
        let host = HostSettingsModel(installation: HostInstallation(homeDirectory: root), management: management)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 1
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 1, shareSimulatorSlots: true))
        let native = try #require(try await host.pool.reserveAvailableSlot())
        defer { withExtendedLifetime(native) {} }
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 1)
        controls.replacement.begin()
        defer { controls.replacement.end() }
        let worker = Task {
            if parked {
                try await waitForObservation { controls.replacement.reservedSlot == 1 }
                try await controls.replacement.park(1)
            }
        }
        defer { worker.cancel() }
        var pressureChecked = false
        var admitted = false
        let verification = Task {
            try await VMDeployment.withReplacementGuest(in: host, controls: controls, coordinator: pairing,
                                                         memoryPressure: { pressureChecked = true; return 0 }) {
                admitted = true
            }
        }
        defer { verification.cancel() }
        try await waitForObservation { controls.replacement.reservedSlot == 1 }
        await management.stopManagement()
        #expect(management.coordinator == nil)
        await #expect(throws: HostLinkError.self) { try await verification.value }
        #expect(!admitted)
        #expect(!pressureChecked)
        #expect(try host.pool.configuration()?.vmCount == 1)
        controls.replacement.end()
        worker.cancel()
        _ = await worker.result
    }

    @available(macOS 27, *)
    @Test func guestCapacityReturnsSharedSlotsBetweenOperationsAndAfterFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 0, shareSimulatorSlots: true))
        let configuration = try host.pool.configuration()
        var pressureChecks = 0
        for fails in [false, true] {
            let operation: VMDeployment.GuestOperation = {
                let native = try await host.pool.reserveAvailableSlot()
                #expect(native == nil)
                if fails { throw HostSettingsError("The guest operation failed.") }
            }
            let pressure: @MainActor () -> Int32? = { pressureChecks += 1; return 0 }
            if fails {
                await #expect(throws: HostSettingsError.self) {
                    try await VMDeployment.withGuestCapacity(in: host, number: 1, memoryPressure: pressure, operation: operation)
                }
            } else {
                try await VMDeployment.withGuestCapacity(in: host, number: 1, memoryPressure: pressure, operation: operation)
            }
            // This represents Xcode copying, signature checks and downloading between physical guest operations.
            try await host.pool.withSlot {}
        }
        #expect(pressureChecks == 2)
        #expect(try host.pool.configuration() == configuration)
    }

    @available(macOS 27, *)
    @Test func imageReplacementPrefersASlotWithoutAnAssignedJob() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 2
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 2, vmCount: 2))
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 2)
        controls.updateRepositories([.init(id: 7, fullName: "owner/App", isPrivate: false, visibility: "public")])
        let first = PublicVMSlot(1, controls: controls)
        let second = PublicVMSlot(2, controls: controls)
        try await second.claim(7, name: "owner/App")
        #expect(controls.slotForImageReplacement == 1)
        try await first.claim(7, name: "owner/App")
        #expect(controls.slotForImageReplacement == 2)
        second.release()
        #expect(controls.slotForImageReplacement == 2)
        first.release()
        #expect(controls.slotForImageReplacement == 1)
    }

    @available(macOS 27, *)
    @Test func oldImageGuestRechecksReplacementAfterWaitingForPoolAdmission() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 1
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 1))
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 1)
        let slot = PublicVMSlot(1, controls: controls)
        let coordinator = try FileHandle(forUpdating: host.pool.directory.appending(path: "pool.lock"))
        defer { try? coordinator.close() }
        #expect(flock(coordinator.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        let started = AsyncStream<Void>.makeStream()
        defer { started.continuation.finish() }
        let starting = Task {
            started.continuation.yield()
            try await slot.runIfAvailable { Issue.record("A reserved replacement slot launched an old-image guest.") }
        }
        defer { starting.cancel() }
        for await _ in started.stream { break }
        controls.replacement.begin(slot: 1)
        defer { controls.replacement.end() }
        #expect(flock(coordinator.fileDescriptor, LOCK_UN) == 0)
        try await coordinator.close()
        await withTaskCancellationHandler {
            await #expect(throws: PublicRunnerControls.Paused.self) { try await starting.value }
        } onCancel: { starting.cancel() }
    }

    @available(macOS 27, *)
    @Test(arguments: [false, true])
    func replacementReselectsAnIdleSlotWhileWaiting(_ increasesCapacity: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 2
        let initialCount = increasesCapacity ? 1 : 2
        let selected = increasesCapacity ? 2 : 1
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 2, vmCount: initialCount))
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: initialCount)
        controls.updateRepositories([.init(id: 7, fullName: "owner/App", isPrivate: false, visibility: "public")])
        let first = PublicVMSlot(1, controls: controls)
        let second = PublicVMSlot(2, controls: controls)
        try await first.claim(7, name: "owner/App")
        if !increasesCapacity { try await second.claim(7, name: "owner/App") }
        defer { first.release(); second.release() }
        controls.replacement.begin()
        defer { controls.replacement.end() }
        let worker = Task {
            for await candidate in Observations({ controls.replacement.reservedSlot }) where candidate == selected {
                try await controls.replacement.park(selected)
            }
        }
        defer { worker.cancel() }
        let verification = Task {
            try await VMDeployment.withReplacementGuest(in: host, controls: controls, coordinator: nil, memoryPressure: { 0 }) {
                #expect(controls.replacement.reservedSlot == selected)
                #expect(controls.activeSlots == [increasesCapacity ? 1 : 2])
            }
        }
        defer { verification.cancel() }
        try await waitForObservation { controls.replacement.reservedSlot == initialCount }
        if increasesCapacity {
            try await host.pool.configureHosted(.init(vmCount: 2))
            controls.hostedCount = 2
        } else { first.release() }
        try await withTaskCancellationHandler {
            try await verification.value
        } onCancel: { verification.cancel() }
        // The original slot still owns its running assignment and never acknowledged parking.
        #expect(controls.activeSlots == [increasesCapacity ? 1 : 2])
        controls.replacement.end()
        worker.cancel()
        _ = await worker.result
    }

    @available(macOS 27, *)
    @Test func replacementGuestScopesReselectAfterTheOperatorReducesTheVMCount() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        host.maximumVMCount = 2
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 2, vmCount: 2))
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 2)
        controls.updateRepositories([.init(id: 7, fullName: "owner/App", isPrivate: false, visibility: "public")])
        let busy = PublicVMSlot(1, controls: controls)
        try await busy.claim(7, name: "owner/App")
        defer { busy.release() }
        controls.replacement.begin()
        defer { controls.replacement.end() }
        var holdSecond = false
        let finishSecondCleanup = AsyncStream<Void>.makeStream()
        let leftParking = AsyncStream<Int>.makeStream()
        defer { finishSecondCleanup.continuation.finish(); leftParking.continuation.finish() }
        @MainActor func parkWorker(_ number: Int) async {
            for await selected in Observations({ controls.replacement.reservedSlot }) where selected == number {
                if number == 2, holdSecond {
                    for await _ in finishSecondCleanup.stream { break }
                }
                do { try await controls.replacement.park(number) }
                catch { return }
                leftParking.continuation.yield(number)
            }
        }
        let firstWorker = Task { await parkWorker(1) }
        let secondWorker = Task { await parkWorker(2) }
        defer { firstWorker.cancel(); secondWorker.cancel() }
        var scopes = [Int]()
        try await VMDeployment.withReplacementGuest(in: host, controls: controls, coordinator: nil, memoryPressure: { 0 }) {
            scopes.append(try #require(controls.replacement.reservedSlot))
        }
        busy.release()
        for count in [1, 0] {
            try await host.pool.configureHosted(.init(vmCount: count))
            try await VMDeployment.withReplacementGuest(in: host, controls: controls, coordinator: nil, memoryPressure: { 0 }) {
                scopes.append(try #require(controls.replacement.reservedSlot))
                let disallowedPublic = try await host.pool.reserveVM(count + 1, forJob: false)
                #expect(disallowedPublic == nil)
            }
            controls.hostedCount = count
        }
        #expect(scopes == [2, 1, 1])
        #expect(try host.pool.configuration()?.vmCount == 0)
        for await number in leftParking.stream where number == 2 { break }
        controls.replacement.end()
        for await number in leftParking.stream where number == 1 { break }
        try await host.pool.configureHosted(.init(vmCount: 2))
        controls.hostedCount = 2
        try await busy.claim(7, name: "owner/App")
        let second = PublicVMSlot(2, controls: controls)
        try await second.claim(7, name: "owner/App")
        defer { second.release() }
        controls.replacement.begin()
        holdSecond = true
        let changing = Task {
            try await VMDeployment.withReplacementGuest(in: host, controls: controls, coordinator: nil, memoryPressure: { 0 }) {
                scopes.append(try #require(controls.replacement.reservedSlot))
            }
        }
        defer { changing.cancel() }
        try await waitForObservation { controls.replacement.reservedSlot == 2 }
        try await host.pool.configureHosted(.init(vmCount: 1))
        controls.hostedCount = 1
        busy.release()
        // Slot 2 has not finished its old cleanup. A now-disabled reservation must not keep waiting for it.
        try await changing.value
        #expect(scopes == [2, 1, 1, 1])
        second.release()
        finishSecondCleanup.continuation.finish()
        controls.replacement.end()
        firstWorker.cancel()
        secondWorker.cancel()
        await firstWorker.value
        await secondWorker.value
    }
    #endif

    @Test(arguments: [false, true])
    func imageReplacementBorrowsOneSlotWithoutChangingOperatorSettings(_ paused: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
        settings.maximumVMCount = 2
        try await settings.pool.configureHosted(.init(maximumConcurrentJobs: 2, vmCount: 2))
        let controls = PublicRunnerControls(installation: settings.installation)
        controls.attach(to: settings, count: 2)
        await controls.apply(.init(id: UUID(), operation: .setPaused(paused)))
        let before = try settings.pool.configuration()
        controls.replacement.begin(slot: 2)
        let parked = Task { try await controls.replacement.park(2) }
        defer { parked.cancel(); controls.replacement.end() }
        try await controls.replacement.waitForParkedSlot()
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission(slot: 2) }
        if !paused { try controls.checkAdmission(slot: 1) }
        try await settings.pool.withSlot {}
        // An operator edit made during setup must survive releasing the temporary reservation.
        controls.hostedCount = 1
        controls.replacement.end()
        try await parked.value
        #expect(controls.vmCount == 1)
        #expect(controls.isPaused == paused)
        #expect(try settings.pool.configuration() == before)
        #expect(FileManager.default.fileExists(atPath: controls.vmPauseFile.path) == paused)
    }

    #if arch(arm64)
    @available(macOS 27, *)
    @Test func imageSwitchWaitsForTheRemainingJobAndItsGuestCleanup() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controls = PublicRunnerControls(installation: HostInstallation(homeDirectory: root))
        let slot = PublicVMSlot(1, controls: controls)
        controls.updateRepositories([.init(id: 7, fullName: "owner/App", isPrivate: false, visibility: "public")])
        slot.failure = "The retired image failed preflight."
        #expect(slot.report?.state == .failed)
        let running = AsyncStream<Void>.makeStream()
        let finishJob = AsyncStream<Void>.makeStream()
        let cleaning = AsyncStream<Void>.makeStream()
        let finishCleanup = AsyncStream<Void>.makeStream()
        controls.replacement.begin(slot: 2)
        defer {
            finishJob.continuation.finish()
            finishCleanup.continuation.finish()
            controls.replacement.end()
        }
        let busy = Task {
            await slot.withFreshGuest {
                running.continuation.yield()
                for await _ in finishJob.stream { break }
                slot.release()
                cleaning.continuation.yield()
                for await _ in finishCleanup.stream { break }
            }
        }
        defer { busy.cancel() }
        for await _ in running.stream { break }
        let parked = Task { try await controls.replacement.park(2) }
        defer { parked.cancel() }
        try await controls.replacement.waitForParkedSlot()
        var image = "old"
        let switching = Task {
            try await controls.replacement.switchWhenDrained {
                image = "new"
                slot.imageDidChange()
            }
        }
        defer { switching.cancel() }
        try await parked.value
        #expect(image == "old")
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission(slot: 1) }
        finishJob.continuation.yield()
        for await _ in cleaning.stream { break }
        #expect(image == "old")
        finishCleanup.continuation.yield()
        await busy.value
        controls.replacement.activateIfReady()
        try await switching.value
        #expect(image == "new")
        #expect(slot.failure == nil)
        #expect(slot.report?.state == .preparingVM)
    }
    #endif

    @Test(arguments: ImageActivationFailure.allCases)
    func unsuccessfulImageActivationKeepsTheOldImageAndResumesAdmission(_ failure: ImageActivationFailure) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = root.appending(path: "public-vm.json")
        try Data("old".utf8).write(to: saved)
        let controls = PublicRunnerControls(installation: HostInstallation(homeDirectory: root))
        controls.replacement.begin(slot: 1)
        defer { controls.replacement.end() }
        let parked = Task { try await controls.replacement.park(1) }
        defer { parked.cancel() }
        try await controls.replacement.waitForParkedSlot()
        var image = "old"
        var activationAttempted = false
        let switching = Task {
            try await controls.replacement.switchWhenDrained {
                activationAttempted = true
                try Data("new".utf8).write(to: saved.appending(path: "not-a-directory"), options: .atomic)
                image = "new"
            }
        }
        defer { switching.cancel() }
        try await parked.value
        switch failure {
        case .save: controls.replacement.activateIfReady()
        case .cancelBeforeActivation: switching.cancel(); controls.replacement.activateIfReady()
        case .cancelBeforeDrainCompletes: switching.cancel()
        }
        await #expect(throws: (any Error).self) { try await switching.value }
        if failure == .cancelBeforeDrainCompletes {
            controls.replacement.end()
            #expect(controls.replacement.isSwitching)
        }
        controls.replacement.activateIfReady()
        #expect(image == "old")
        #expect(activationAttempted == (failure == .save))
        #expect(try Data(contentsOf: saved) == Data("old".utf8))
        #expect(!controls.replacement.isSwitching)
        controls.replacement.end()
        try controls.checkAdmission()
    }

    @Test func imageSwitchDoesNotSaveTheCandidateWhenOldGuestCleanupFails() async throws {
        let replacement = VMImageReplacement()
        replacement.begin(slot: 1)
        defer { replacement.end() }
        let parked = Task { try await replacement.park(1) }
        defer { parked.cancel() }
        try await replacement.waitForParkedSlot()
        var activated = false
        let switching = Task { try await replacement.switchWhenDrained { activated = true } }
        defer { switching.cancel() }
        try await parked.value
        replacement.activateIfReady { throw HostSettingsError("The old guest could not be discarded.") }
        await #expect(throws: HostSettingsError.self) { try await switching.value }
        #expect(!activated)
        #expect(!replacement.isSwitching)
    }

    @Test func imageVerificationDoesNotWaitForeverAfterTheBorrowedGuestFailsCleanup() async throws {
        let replacement = VMImageReplacement()
        replacement.begin(slot: 1)
        defer { replacement.end() }
        let waiting = Task { try await replacement.waitForParkedSlot() }
        defer { waiting.cancel() }
        replacement.failedToRetire(HostSettingsError("Could not discard the old guest."))
        await #expect(throws: HostSettingsError.self) { try await waiting.value }
        #expect(!replacement.isSwitching)
    }

    @Test(arguments: RunnerWorkload.allCases)
    func nativeQueuePausesKeepLimitsAndSurviveWholeMacPause(_ workload: RunnerWorkload) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        host.hostState = .running
        host.storageDidBecomeAvailable(try host.installation.initializeStorage(at: root.appending(path: "Active")))
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 2, macOSJobs: 3, checkJobs: 1, vmCount: 2, shareSimulatorSlots: true))
        let before = try #require(try host.pool.configuration())
        let controls = PublicRunnerControls(installation: host.installation)
        controls.attach(to: host, count: 2)
        host.vmControls = controls
        host.maximumVMCount = 2

        let busyPool = workload.pool(in: host.pool)
        try await busyPool.withSlot { @MainActor in
            host.setWorkloadPaused(true, workload: workload)
            #expect(host.workloadPauseErrors[workload] == nil)
            #expect(!host.isPaused)
            #expect(host.pausedWorkloads == [workload])
            #expect(!controls.shouldDrain && !controls.isPaused)
            let slots = await host.readRunnerSlots()
            let own = try #require(slots.workloads?.first { $0.id == workload.rawValue })
            #expect(own.admission == .paused)
            #expect(own.limit == before.limit(for: workload) && own.active == 1)
            #expect(own.summary.hasPrefix("Paused · "))
            #expect(slots.available == 6 - before.limit(for: workload))
            #expect(slots.sharedSimulatorLimit == 2)
            #expect(try JSONDecoder().decode(RunnerSlots.self, from: JSONEncoder().encode(slots)).sharedSimulatorLimit == 2)
            if workload == .simulator {
                #expect(throws: HostSettingsError.self) { try host.requireArchiveAdmission() }
            } else { try host.requireArchiveAdmission() }
            #expect(slots.workloads?.filter { $0.admission == .paused }.map(\.id) == [workload.rawValue])
            #expect(try host.pool.configuration() == before)
        }

        host.setPaused(true)
        #expect(host.isPaused && controls.shouldDrain)
        #expect((await host.readRunnerSlots()).workloads?.allSatisfy { $0.admission == .paused } == true)
        host.setPaused(false)
        #expect(!host.isPaused && !controls.shouldDrain)
        #expect(host.pausedWorkloads == [workload])
        let restored = model(at: root)
        defer { await closeAuditLogs(restored) }
        #expect(restored.pausedWorkloads == [workload] && !restored.isPaused)

        host.setPaused(true)
        host.setWorkloadPaused(false, workload: workload)
        #expect(host.isPaused && host.pausedWorkloads.isEmpty)
        host.setPaused(false)
        #expect(try host.pool.configuration() == before)
        #expect(await host.readRunnerSlots().available == 6)
        #expect(host.pauseEvent(true, workload: workload).details["workload"] == workload.commandName)
        let updateID = UUID()
        try host.installation.pauseForUpdate(updateID)
        try host.refreshPause()
        host.setWorkloadPaused(true, workload: workload)
        host.setPaused(false)
        #expect(host.isPaused && !host.savedPaused && host.pausedWorkloads == [workload])
        #expect((await host.readRunnerSlots()).available == 0)
        host.setPaused(true)
        try host.installation.finishUpdate(updateID)
        try host.refreshPause()
        #expect(host.savedPaused && host.isPaused)
        host.setPaused(false)
        #expect(!host.isPaused && host.pausedWorkloads == [workload])
        #expect(try host.pool.configuration() == before)
        if workload == .simulator {
            for kind in RunnerWorkload.allCases { host.setWorkloadPaused(true, workload: kind) }
            let paused = await host.readRunnerSlots()
            #expect(paused.status == .nativePaused && paused.available == 0 && paused.limit == 6)
            #expect(!host.isPaused && !controls.shouldDrain)
            #expect(paused.status != .paused)
            #expect(paused.summary == "Native queues paused")
            #expect(try JSONDecoder().decode(RunnerSlots.self, from: JSONEncoder().encode(paused)).state == "nativePaused")
            host.setWorkloadPaused(false, workload: .checks)
            let checksOnly = await host.readRunnerSlots()
            #expect(checksOnly.status == .available && checksOnly.available == 1)
            #expect(try host.pool.configuration() == before)
        }
    }

    @Test func nativePauseWireFieldsAreAdditiveAndCLIScopesMatchTheirQueue() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        let encoded = try JSONEncoder().encode(HostSettingsReport(host))
        var fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields.removeValue(forKey: "pausedWorkloads")
        let legacy = try JSONDecoder().decode(HostSettingsReport.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(legacy.pausedWorkloads == nil)
        let oldHost = PairedMacSettings()
        oldHost.show(legacy)
        var sent = false
        await oldHost.setPaused(true, workload: .macOS, on: "Old host") { _ in sent = true }
        #expect(!sent && oldHost.workloadPauseErrors[.macOS]?.contains("Update XcodeHomeRunner") == true)
        #expect(!host.installation.isPaused())
        #expect(HostLink.version == 80)
        let future = RunnerSlots(state: .available, workloads: [.init(id: RunnerWorkload.macOS.rawValue, limit: 2,
                                 active: 0, waiting: 0, admission: .unknown("Maintenance"))])
        let futureReport = try JSONDecoder().decode(RunnerSlots.self, from: JSONEncoder().encode(future))
        #expect(futureReport.workloads?.first?.admission == .unknown("Maintenance"))
        #expect(futureReport.workloads?.first?.summary.hasPrefix("Maintenance · ") == true)
        #expect(futureReport.workloads?.first?.capacity.hasPrefix("Maintenance · ") == true)
        let futureMeter = SlotMeter(try #require(futureReport.workloads?.first))
        #expect(futureMeter.note == "Maintenance")
        let paused = SlotMeter(RunnerSlots.Workload(id: RunnerWorkload.macOS.rawValue, limit: 2, active: 0, waiting: 0, admission: .paused))
        #expect(paused.isPaused && paused.note == nil && paused.detail == "Paused · 0 of 2")
        let off = SlotMeter(RunnerSlots.Workload(id: RunnerWorkload.checks.rawValue, limit: 0, active: 0, waiting: 0, admission: .paused))
        #expect(off.isDisabled && !off.isPaused && off.note == nil)
        #expect(try HostControl.Pause.parse([]).scope == .all)
        for workload in RunnerWorkload.allCases {
            #expect(try HostControl.Pause.parse(["--scope", workload.commandName]).scope.workload == workload)
            #expect(try HostControl.Resume.parse(["--scope", workload.commandName]).scope.workload == workload)
            let request = HostSettingsRequest.setWorkloadPaused(true, workload: workload)
            guard case .setWorkloadPaused(true, let decoded) = try JSONDecoder().decode(HostSettingsRequest.self, from: JSONEncoder().encode(request)) else {
                Issue.record("A native pause did not retain its workload on the wire.")
                return
            }
            #expect(decoded == workload)
        }
    }

    @Test(arguments: ["available", "busy", "paused", "unavailable", "unknown", "refreshing", "stale", "waitingForMaintenance", ""])
    func runnerCapacityKeepsKnownAndFutureStateStrings(_ value: String) throws {
        let data = try JSONSerialization.data(withJSONObject: ["state": value, "available": 0])
        let decoded = try JSONDecoder().decode(RunnerSlots.self, from: data)
        #expect(decoded.state == value)
        #expect(decoded.status == RunnerSlots.State(rawValue: value))
        if case .unrecognized = decoded.status { #expect(decoded.summary == value && decoded.activity == value) }
        let fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        #expect(fields["state"] as? String == value)
        #expect(fields["status"] == nil)
        struct PreviousSlots: Decodable { let state: String }
        #expect(try JSONDecoder().decode(PreviousSlots.self, from: JSONEncoder().encode(decoded)).state == value)
    }

    @Test func publicPauseAndCapacityAreIndependentOfNativeAdmission() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
        settings.hostState = .running
        try await settings.pool.configureHosted(.init(maximumConcurrentJobs: 1, vmCount: 2))
        await settings.refreshPoolStatus()
        let controls = PublicRunnerControls(installation: settings.installation)
        controls.attach(to: settings, count: 2)
        settings.vmControls = controls
        settings.maximumVMCount = 1
        #expect(controls.vmCount == 1)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission(slot: 2) }
        let limited = HostSettingsReport(settings)
        let vmError = try #require(limited.vmError)
        #expect(RunnerActivity(sample: nil, report: limited).sidebarStatus?.warning?.contains(vmError) == true)
        settings.maximumVMCount = 2
        var sampler = RunnerMetricSampler()
        settings.publicVM = .init(repositoryID: 0, repository: nil, state: .waitingForJob,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: sampler.sample(), isPaused: false, vmCount: 2, hosted: true))
        let target = try #require(settings.publicVM?.target)
        try await settings.changeVM(.setPaused(true), target: target)
        #expect(!settings.isPaused && controls.shouldDrain)
        #expect(settings.publicVM?.availability == "Paused")
        settings.setPaused(true)
        #expect(RunnerActivity(sample: nil, report: HostSettingsReport(settings)).runnerDetail == "Paused")
        settings.setPaused(false)
        #expect(RunnerActivity(sample: nil, report: HostSettingsReport(settings)).runnerDetail == nil)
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
            try await slot.claim(7, name: "owner/App")
            await settings.refreshPoolStatus()
            #expect(HostSettingsReport(settings).jobCounts?.active == 0)
            #expect(HostSettingsReport(settings).activeJobsForRestart == 1)
            settings.setPaused(true)
            #expect(HostSettingsReport(settings).stateTitle == "Paused")
            settings.setPaused(false)
            try await settings.changeVM(.setPaused(true), target: target)
            let report = HostSettingsReport(settings)
            let mac = RunnerMacStatus(id: UUID(), name: "Mini", slots: report.runnerSlots, publicVM: report.publicVM)
            let failed = RunnerMacStatus(id: mac.id, name: mac.name, slots: .init(state: .unknown, reason: "Timed out."))
            let offline = mac.withNativeCapacity(from: [failed])
            #expect(offline.publicVM?.availability == nil)
            try await settings.changeVM(.setPaused(false), target: target)
            guard case .refused = await settings.answer(.restart) else {
                Issue.record("Restarting without confirmation would interrupt a VM job.")
                return
            }
            slot.release()
            await settings.refreshPoolStatus()
            #expect(HostSettingsReport(settings).activeJobsForRestart == 0)
        }
        #endif
        // A new public image uses a new sample session; edits captured from the old image must be refused.
        sampler = RunnerMetricSampler()
        settings.publicVM?.details?.hostSample = sampler.sample()
        let current = try #require(settings.publicVM?.target)
        #expect(current != target)
        let previousReceipt = controls.receipt
        await #expect(throws: HostSettingsError.self) {
            try await settings.changeVM(.saveStorage(directory: root.appending(path: "Other").path), target: target)
        }
        #expect(controls.receipt == previousReceipt)
        try await settings.changeVM(.setPaused(false), target: current)

        try await settings.pool.configureHosted(.init(vmCount: 0))
        #expect(controls.vmCount == 1)
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() }
        _ = await settings.answer(.configureRunner(.init(vmCount: 0)))
        #expect(throws: PublicRunnerControls.Paused.self) { try controls.checkAdmission() }
        #expect(try settings.pool.configuration()?.macOSJobs == 3)
        #expect(throws: HostSettingsError.self) { try RunnerLabels.validated([PublicRunnerStatus.label.uppercased()]) }
    }

    @Test func defaultPoolIsSavedOnlyOnANewInstallation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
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
        defer { await closeAuditLogs(settings) }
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
        try await waitForObservation { !pane.isSaving }
        #expect(settings.runnerDraft.errors[.pool] != nil)
        pane.revert()
        #expect(settings.runnerDraft.errors[.pool] == nil)
        #expect(pane.report?.defaultPoolError == error)
        #expect(!pane.hasEdits)
        #expect(pane.canSave)
        pane.save()
        try await waitForObservation { !pane.isSaving }
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == HostInstallation.defaultMaximumConcurrentJobs)
        #expect(pane.report?.defaultPoolError == nil)
        #expect(!pane.canSave)
    }

    @Test func savingLabelsAlsoConfiguresANewPool() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
        await settings.refreshPoolStatus()
        let pane = MacPaneModel(settings: settings)
        #expect(!pane.canSave)
        settings.runnerDraft.runnerLabels = "fast"
        pane.save()
        try await waitForObservation { !pane.isSaving }
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == HostInstallation.defaultMaximumConcurrentJobs)
        #expect(try settings.installation.runnerLabels() == ["fast"])
        #expect(!pane.canSave)
    }

    @Test func quittingCountsOnlyWorkThatEndsWithThisService() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
        let jobs = ClientJobs()
        let controls = PublicRunnerControls(installation: settings.installation)
        settings.vmControls = controls
        let history = settings.operations.history
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let services = " Quitting stops runner services and VMs on this Mac."
        let relay = " This includes work on managed runners."
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == nil)
        settings.signingRequests = 1
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == "1 signing request will stop." + services)
        settings.signingRequests = 0
        let queued = history.begin(HostRun(operation: operation, client: client))
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) ==
            "1 queued run may resume if this Mac reconnects within a minute. To cancel a run, stop it on the Mac that submitted it." + services)
        var forwarded = HostRun(operation: operation, client: client)
        forwarded.state = .running
        forwarded.runnerID = UUID()
        history.begin(forwarded)
        history.interrupt(queued)
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == "1 run will stop." + relay + services)
        var local = HostRun(operation: operation, client: client)
        local.state = .transferring
        history.begin(local)
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == "2 runs will stop." + relay + services)
        history.record(.operation(.exited(0)), for: forwarded.id)
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == "1 run will stop. 1 result transfer will stop." + relay + services)
        history.interrupt(forwarded.id)
        history.interrupt(local.id)
        controls.activeSlots = [1, 2]
        #expect(settings.quitConsequence(githubJobs: 1, clientJobs: jobs) ==
            "1 GitHub Actions job on this Mac will stop. 2 GitHub Actions jobs on VMs will stop." + services)
        controls.activeSlots = []
        #expect(settings.quitConsequence(githubJobs: 0, clientJobs: jobs) == nil)
        await history.flush()
    }

    @Test func quittingTheServiceConfirmsSavingResultsEvenWhenNothingWillStop() {
        #expect(HostSettingsModel.quitMessage(hosted: nil, client: .init(stages: [.unpacking])) == """
            XcodeHomeRunner will finish saving results for 1 run before quitting.

            Quitting stops runner services and VMs on this Mac.
            """)
    }

    @Test func runnerActivityDescribesJobsWhileTheCLIReportsFreeSlots() {
        let idle = RunnerSlots(state: .available, available: 3, limit: 3, active: 0, waiting: 0)
        #expect(idle.activity == "Idle")
        #expect(idle.summary == "3 free")
        #expect(RunnerSlots(state: .available, available: 1, limit: 3, active: 2, waiting: 0).activity == "2 running")
        #expect(RunnerSlots(state: .busy, limit: 2, active: 2, waiting: 1).activity == "2 running · 1 waiting")
        #expect(RunnerSlots(state: .busy, limit: 1, active: 2, waiting: 0).activity == "2 running · Limit 1")
        #expect(RunnerSlots(state: .paused, active: 0).activity == "Paused")
        #expect(RunnerSlots(state: .paused, active: 1).activity == "Paused · 1 running")
        #expect(RunnerSlots(state: .unknown, reason: "No report.").activity == "No report.")
        #expect(RunnerSlots(state: .unavailable, reason: "Storage unavailable.").activity == "Storage unavailable.")
    }

    @Test func aSavedPauseDoesNotHideStorageProblemsAtStartup() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try installation.savePaused(true)
        let host = HostSettingsModel(installation: installation)
        defer { await closeAuditLogs(host) }
        let window = serviceWindow(host)

        for state in [HostState.starting, .preparingStorage, .stillPreparingStorage, .stopping] {
            host.hostState = state
            #expect(RunnerActivity(sample: nil, report: HostSettingsReport(host)).runnerDetail == state.rawValue)
            let paused = RunnerSlots(state: .paused, active: 0, waiting: 0, workloads: [
                .init(id: RunnerWorkload.simulator.rawValue, limit: 1, active: 0, waiting: 0)
            ])
            let mac = RunnerMacStatus(name: "Mini", slots: paused)
            let activity = RunnerActivity(sample: mac, report: HostSettingsReport(host))
            let card = RunnerCardData(mac: mac, activity: activity)
            #expect(card.status == state.rawValue && card.indicator.showsLabel)
            #expect(card.indicator.style == (state == .stopping ? .neutral : .starting))
            #expect(window.runnerRows.last?.status == nil)
        }
        host.storageDidBecomeUnavailable(CocoaError(.fileReadNoSuchFile))
        let waiting = RunnerActivity(sample: nil, report: HostSettingsReport(host))
        #expect(waiting.runnerDetail == nil)
        #expect(waiting.sidebarStatus?.symbol == "clock")
        #expect(waiting.sidebarStatus?.warning == host.storageError)
        #expect(window.runnerRows.last?.status == RunnerStatus(
            symbol: "clock", color: .systemOrange, warning: host.storageError
        ))
        #expect(window.sidebarGroups.first?.rows.first { $0.pane.pane == .settings(.runners) }?.status == window.runnerRows.first?.status)

        host.storagePreparationFailed(CocoaError(.fileWriteNoPermission))
        let report = HostSettingsReport(host)
        let sample = RunnerMacStatus(name: "Coordinator", slots: report.runnerSlots)
        let failed = RunnerActivity(sample: sample, report: report)
        #expect(failed.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(failed.sidebarStatus?.warning == host.storageError)

        let running = RunnerMacStatus(name: "Coordinator", slots: RunnerSlots(state: .busy, limit: 1, active: 1, waiting: 0))
        let resumed = RunnerActivity(sample: running, report: report)
        #expect(resumed.sidebarStatus?.warning == host.storageError)

        host.setPaused(false)
        let unpaused = RunnerActivity(sample: nil, report: HostSettingsReport(host))
        #expect(unpaused.runnerDetail == nil)
        #expect(unpaused.sidebarStatus?.warning == host.storageError)
        #expect(window.runnerRows.last?.status == RunnerStatus(
            symbol: "exclamationmark.triangle.fill", color: .systemRed, warning: host.storageError
        ))
    }

    @Test func aFailedSettingsReadLeavesLiveRunnerActivityVisible() {
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let mac = ListedMac(id: UUID(), name: "Runner")
        let slots = RunnerSlots(state: .busy, limit: 2, active: 2, waiting: 1)
        let sample = RunnerMacStatus(id: mac.id, name: mac.name, slots: slots)
        let checking = RunnerActivity(sample: sample, report: nil, connection: .checking)
        #expect(checking.sidebarStatus == nil)
        #expect(RunnerActivity(sample: sample, report: nil).sidebarStatus == nil)
        let timeout = RunnerActivity(sample: sample, report: nil, connection: .unreachable("The request timed out."))
        #expect(timeout.sample?.slots == slots)
        let card = RunnerCardData(mac: sample, activity: timeout, hasSlotSample: true)
        #expect(card.isReporting && card.running == 2 && card.waiting == 1)
        let relay = RunnerActivity(sample: sample, report: nil, relayIsOnline: false)
        let polled = RunnerCardData(mac: sample, activity: relay, hasSlotSample: true)
        #expect(polled.isReporting && polled.running == 2 && polled.waiting == 1)
        let cached = RunnerCardData(mac: sample, activity: timeout)
        #expect(!cached.isReporting && cached.running == nil && cached.waiting == nil)
        let gone = RunnerActivity(sample: sample, report: nil, connection: .notFound)
        let disconnected = RunnerCardData(mac: sample, activity: gone, hasSlotSample: true)
        #expect(!disconnected.isReporting && disconnected.running == nil && disconnected.waiting == nil)
        #expect(timeout.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(timeout.sidebarStatus?.warning == "The request timed out.")
        let pane = ClientPane(panesID: UUID(), usesService: false, pane: .settings(.runners))
        let combined = RunnerStatus.summary(for: [
            SidebarRow(pane: pane, title: "Studio", icon: .symbol("desktopcomputer"), status: timeout.sidebarStatus),
            SidebarRow(pane: pane, title: "Mini", icon: .symbol("desktopcomputer"), status: .needsAttention("Storage unavailable."))
        ])
        #expect(combined?.color == .systemRed)
        #expect(combined?.warning == "Studio — The request timed out.\nMini — Storage unavailable.")

        let unknown = RunnerSlots(state: .unknown, available: nil, reason: "The request timed out.")
        let failed = RunnerActivity(sample: RunnerMacStatus(name: mac.name, slots: unknown), report: nil,
                                    connection: timeout.connection)
        #expect(failed.sidebarStatus?.warning == "The request timed out.")

        for fallback in [nil, macs.runnerStatus(of: mac)] {
            let activity = macs.runnerActivity(of: mac.id, sample: fallback)
            #expect(activity.sidebarStatus?.symbol == "questionmark.circle")
            #expect(activity.sidebarStatus?.warning == "Not found on the local network")
        }
    }

    @Test func unknownRunnerCapacityNeedsAttentionEvenWhileConnected() {
        let slots = RunnerSlots(state: .unknown, available: nil, reason: "The request timed out.")
        let activity = RunnerActivity(sample: RunnerMacStatus(name: "Coordinator", slots: slots), report: nil)
        let card = RunnerCardData(mac: RunnerMacStatus(name: "Coordinator", slots: slots), activity: activity)
        #expect(card.running == nil && card.waiting == nil)
        #expect(activity.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(activity.sidebarStatus?.warning == "Could not check runner capacity.")

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let host = model(at: root)
        host.storageDidBecomeAvailable(.init(directory: root))
        host.hostState = .running
        let report = HostSettingsReport(host)
        #expect(report.runnerSlots.status == .refreshing && report.runnerSlots.active == nil && report.runnerSlots.available == nil)
        #expect(report.runnerUnavailableReason == nil)
        #expect(report.overviewStatus.warning == nil)
        let initial = RunnerActivity(sample: nil, report: report)
        #expect(initial.sidebarStatus == nil)
        #expect(serviceWindow(host).runnerRows.last?.status == nil)
        #expect(RunnerActivity(sample: activity.sample, report: report).sidebarStatus == activity.sidebarStatus)

        let unavailable = RunnerMacStatus(name: "Coordinator", slots: RunnerSlots(state: .unavailable, reason: "Storage unavailable."))
        let missingStorage = RunnerActivity(sample: unavailable, report: nil)
        #expect(missingStorage.runnerDetail == nil)
        #expect(missingStorage.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(missingStorage.sidebarStatus?.warning == "Storage unavailable.")
    }

    @Test func onlyCriticalMemoryPressureFlagsAnIdleMac() throws {
        let host = model(at: URL.temporaryDirectory.appending(path: UUID().uuidString))
        host.hostState = .running
        let critical = RunnerMetricSample(time: .now, clock: nil, cpu: nil, memory: .init(load: 0.95, pressure: 4))
        host.publicVM = .init(repositoryID: 0, repository: nil, state: .waitingForJob,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: 16_000_000_000, guest: nil,
                           hostSample: critical, hosted: true))
        let mac = RunnerMacStatus(name: "Mini", slots: .init(state: .available, available: 1))
        let encoder = JSONEncoder()
        let data = try encoder.encode(HostSettingsReport(host))
        var wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(RunnerActivity(sample: mac, report: HostSettingsReport(host)).sidebarStatus == nil)
        // A previous build sends CPU and memory without either storage field.
        for pressure: Int32? in [4, 2, nil] {
            let metrics = RunnerMetricSample(time: .now, clock: nil, cpu: .init(user: 1, system: 0),
                                             memory: pressure.map { .init(load: 0.95, pressure: $0) })
            wire["resourceSample"] = try JSONSerialization.jsonObject(with: encoder.encode(metrics))
            let report = try JSONDecoder().decode(HostSettingsReport.self, from: JSONSerialization.data(withJSONObject: wire))
            let activity = RunnerActivity(sample: mac, report: report)
            if pressure == 4 {
                #expect(activity.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
                #expect(activity.sidebarStatus?.warning == "Memory pressure is critical. Close unused apps on the runner.")
            } else {
                #expect(activity.sidebarStatus == nil)
            }
        }
    }

    @Test(arguments: [true, false], [true, false])
    func xcodeStorageAccessComparesTheSameFile(normal: Bool, disclaimed: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        let storage = try host.installation.initializeStorage()
        try host.installation.saveDeveloperDirectory(root)
        await host.refreshPoolStatus()
        let developer = try #require(host.savedDeveloperDirectory).resolvingSymlinksInPath()
        let paths = Mutex<[URL]>([])
        await host.refreshXcodeStorageAccess(in: storage) { tool, file, disclaim in
            #expect(tool == developer.appending(path: "Toolchains/XcodeDefault.xctoolchain/usr/bin/lipo"))
            #expect(file.deletingLastPathComponent().path == storage.buildDirectory.path)
            paths.withLock { $0.append(file) }
            return .exited((disclaim ? disclaimed : normal) ? 0 : 1)
        }
        let files = paths.withLock { $0 }
        let first = try #require(files.first)
        #expect(files == (normal ? [first, first] : [first]))
        #expect(!FileManager.default.fileExists(atPath: first.path))
        if !normal {
            #expect(host.xcodeStorageAccess == .unknown)
        } else if disclaimed {
            #expect(host.xcodeStorageAccess == .readable(storage: storage.directory, developer: developer))
        } else {
            let volume = try #require(storage.directory.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName)
            #expect(host.xcodeStorageAccess == .denied(volume: volume))
        }
    }

    @Test func xcodeStorageCheckRetriesFailuresAndFollowsTheSelectedXcode() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        let storage = try host.installation.initializeStorage()
        await host.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in
            if disclaim { throw POSIXError(.ENOSYS) }
            return .exited(0)
        }
        #expect(host.xcodeStorageAccess == .unknown)
        await host.refreshXcodeStorageAccess(in: storage) { _, _, _ in .exited(0) }
        await host.refreshXcodeStorageAccess(in: storage) { _, _, _ in
            Issue.record("An unchanged readable folder should not need another launch")
            return .exited(1)
        }
        try host.installation.saveDeveloperDirectory(root)
        await host.refreshPoolStatus()
        await host.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        #expect(host.xcodeStorageAccess.deniedVolume != nil)
        await host.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in
            disclaim ? .signaled(SIGKILL) : .exited(0)
        }
        #expect(host.xcodeStorageAccess == .unknown)
        await host.refreshXcodeStorageAccess(in: storage) { _, file, disclaim in
            if disclaim {
                try FileManager.default.removeItem(at: file)
                return .exited(1)
            }
            return .exited(0)
        }
        #expect(host.xcodeStorageAccess == .unknown)
    }

    @Test func xcodeStorageWarningFollowsTheMacOSLimitAndLeavesBuildSlotsAvailable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        let storage = try host.installation.initializeStorage()
        host.storageDidBecomeAvailable(storage)
        host.hostState = .running
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 0))
        await host.refreshPoolStatus()
        await host.refreshXcodeStorageAccess(in: storage) { _, _, disclaim in .exited(disclaim ? 1 : 0) }
        let volume = try #require(host.xcodeStorageAccess.deniedVolume)
        let disabled = HostSettingsReport(host)
        #expect(disabled.xcodeStorageAccessDeniedOnVolume == volume)
        #expect(disabled.xcodeStorageWarning == nil)
        #expect(await host.readRunnerSlots().workloads?.compactMap(\.reason) == [])

        try await host.pool.configureHosted(.init(macOSJobs: 1))
        await host.refreshPoolStatus()
        let slots = await host.readRunnerSlots()
        #expect(slots.available == 2)
        #expect(slots.workloads?.filter { $0.reason != nil }.map(\.id) == [RunnerWorkload.macOS.rawValue])
        #expect(HostControl.Runners.summary(.init(name: "Runner", slots: slots)).contains("No GitHub jobs or direct tests."))
        let report = HostSettingsReport(host)
        let warning = try #require(report.xcodeStorageWarning)
        #expect(warning.contains(volume))
        #expect(RunnerActivity(sample: nil, report: report).sidebarStatus?.warning == warning)
        await host.refreshXcodeStorageAccess(in: storage) { _, _, _ in .exited(0) }
        #expect(HostSettingsReport(host).xcodeStorageWarning == nil)
        #expect(host.runnerSlots.workloads?.compactMap(\.reason) == [])
    }

    @Test func jobStorageWarningsUseTheActiveVolumesFreeSpace() {
        let host = model(at: URL.temporaryDirectory.appending(path: UUID().uuidString))
        host.hostState = .running
        let mac = RunnerMacStatus(name: "Mini", slots: .init(state: .available, available: 1))
        func activity(free: Int64) -> RunnerActivity {
            host.jobStorage = .init(startedAt: .now, freeBytes: free, volumeUUID: nil)
            return RunnerActivity(sample: mac, report: HostSettingsReport(host))
        }
        let low = activity(free: 4_000_000_000)
        let free = Int64(4_000_000_000).formatted(.byteCount(style: .decimal))
        #expect(low.sidebarStatus?.warning == "Job storage is low on space (\(free) free). Remove unused files.")
        #expect(activity(free: 15_999_999_999).sidebarStatus?.warning != nil)
        #expect(activity(free: 16_000_000_000).sidebarStatus == nil)
        #expect(activity(free: 20_000_000_000).sidebarStatus == nil)
    }

    @Test func sharedStorageUsesOnlyTheJobVolumeReading() {
        let host = model(at: URL.temporaryDirectory.appending(path: UUID().uuidString))
        host.storageDidBecomeAvailable(.init(directory: .temporaryDirectory))
        host.hostState = .running
        let volume = UUID().uuidString
        host.jobStorage = .init(startedAt: .now, freeBytes: 4_000_000_000, volumeUUID: volume, totalBytes: 10_000_000_000)
        host.publicVM = .init(repositoryID: 0, repository: nil, state: .running,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: 2_000_000_000, volumeUUID: volume,
                           guest: nil, hostSample: .init(time: .now, clock: nil, cpu: nil, memory: nil), hosted: true))
        let window = serviceWindow(host)
        func warning() -> String? { window.runnerRows.last?.status?.warning }
        let jobs = Int64(4_000_000_000).formatted(.byteCount(style: .decimal))
        let vm = Int64(2_000_000_000).formatted(.byteCount(style: .decimal))
        let jobWarning = "Job storage is low on space (\(jobs) free). Remove unused files."
        let both = jobWarning + " VM storage is low on space (\(vm) free). Remove unused files."
        #expect(warning() == jobWarning)
        host.publicVM?.details?.volumeUUID = UUID().uuidString
        #expect(warning() == both)
        let report = HostSettingsReport(host)
        let mac = RunnerMacStatus(name: "Mini", slots: report.runnerSlots, publicVM: report.publicVM)
        let card = RunnerCardData(mac: mac, activity: RunnerActivity(sample: mac, report: report))
        #expect(card.storage?.source == "Job storage" && card.storage?.usage.used == 6_000_000_000)
        host.publicVM?.details?.volumeUUID = nil
        host.jobStorage = .init(startedAt: .now, freeBytes: 4_000_000_000, volumeUUID: nil)
        #expect(warning() == both)
        host.publicVM?.state = .offline
        #expect(warning() == jobWarning)
    }

    @Test func theRunnerOmitsMissingAndStaleStorageReadings() async throws {
        let host = model(at: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let folder = URL.temporaryDirectory
        host.storageDidBecomeAvailable(.init(directory: folder))
        #expect(HostSettingsReport(host).jobStorageFreeBytes == nil)
        let disk = try #require(await RunnerStorageSample.read(in: folder))
        host.jobStorage = disk
        let report = HostSettingsReport(host)
        #expect(report.jobStorageFreeBytes == disk.freeBytes)
        #expect(report.jobStorageTotalBytes == (try folder.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity.map(Int64.init)))
        #expect(report.jobStorageVolumeUUID == (try folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString))
        host.jobStorage = .init(startedAt: .now - .seconds(30), freeBytes: 0, volumeUUID: UUID().uuidString)
        let stale = HostSettingsReport(host)
        #expect(stale.jobStorageFreeBytes == nil && stale.jobStorageVolumeUUID == nil && stale.jobStorageTotalBytes == nil)
    }

    @Test func runnerSummaryCountsUnassignedJobsAcrossMacs() {
        let waiting = (0..<6).map { _ in UUID() }
        func card(_ name: String, ids: [UUID]?) -> RunnerCardData {
            var slots = RunnerSlots(state: .busy, limit: 1, active: 1, waiting: ids?.count ?? 1)
            slots.waitingJobIDs = ids
            let mac = RunnerMacStatus(id: UUID(), name: name, slots: slots)
            return RunnerCardData(mac: mac, activity: RunnerActivity(sample: mac, report: nil))
        }
        let a = card("A", ids: waiting)
        let b = card("B", ids: waiting)
        let c = card("C", ids: Array(waiting.dropFirst()))
        let summary = RunnerSummary([a, b, c])
        #expect(summary.online == 3 && summary.running == 3 && summary.waiting == 6)
        let earlier = card("Older", ids: nil)
        #expect(RunnerSummary([earlier]).waiting == 1)
        #expect(RunnerSummary([a, earlier]).waiting == nil)
    }

    @Test func runnerCardsUseTheReportedMacFamilyRegardlessOfTheDisplayName() throws {
        for (product, symbol) in [
            ("MacBook Air", "macbook"), ("MacBookPro16,1", "macbook"), ("Mac mini (2024)", "macmini"),
            ("Macmini8,1", "macmini"), ("Mac Studio", "macstudio"), ("MacPro7,1", "macpro.gen3"), ("iMac", "desktopcomputer")
        ] {
            var slots = RunnerSlots(state: .available)
            slots.macFamily = try #require(RunnerMacFamily(productName: product)).rawValue
            let mac = RunnerMacStatus(name: "Build Mac", slots: slots)
            let received = try JSONDecoder().decode(RunnerMacStatus.self, from: JSONEncoder().encode(mac))
            let card = RunnerCardData(mac: received, activity: RunnerActivity(sample: received, report: nil))
            #expect(card.systemImage == symbol)
        }
        for family in [nil, "Future Mac"] {
            var slots = RunnerSlots(state: .unavailable)
            slots.macFamily = family
            let mac = RunnerMacStatus(name: "Mac mini", slots: slots)
            #expect(RunnerCardData(mac: mac, activity: RunnerActivity(sample: mac, report: nil)).systemImage == "macbook")
        }
    }

    @Test func runnerCardsCountSharedVMJobsOnce() {
        let workload = RunnerSlots.Workload(id: RunnerWorkload.simulator.rawValue, limit: 3, active: 1, waiting: 0, sharedVMJobs: 1)
        let slots = RunnerSlots(state: .available, limit: 3, active: 1, waiting: 0, workloads: [workload])
        let vm = PublicRunnerStatus(repositoryID: 0, repository: nil, state: .running,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: 42, volumeTotalBytes: 256,
                           guest: nil, hostSample: .init(time: .now, clock: nil, cpu: nil, memory: nil),
                           vmCount: 2, slots: [.init(number: 1, state: .running, guest: nil, error: nil),
                                              .init(number: 2, state: .waitingForJob, guest: nil, error: nil)], hosted: true))
        let mac = RunnerMacStatus(name: "Mini", slots: slots, publicVM: vm)
        let card = RunnerCardData(mac: mac, activity: RunnerActivity(sample: mac, report: nil))
        #expect(card.running == 2)
        #expect(card.status == "2 running")
        #expect(card.indicator.style == .running && !card.indicator.showsLabel)
        let simulator = SlotMeter(workload)
        #expect(simulator.inUse == 2 && simulator.note == nil)
        let meter = SlotMeter(vm)
        #expect(meter.title == "VM" && meter.note == nil)
        #expect(meter.ready == 1 && meter.inUse == 1)
        #expect(meter.detail == "1 of 2 ready · 1 running")
        #expect(card.activity.onlineVM?.readyCount == 1)
        #expect(card.activity.separateVMStorage?.volumeTotalBytes == 256)
        #expect(card.storage?.source == "VM storage" && card.storage?.usage.used == 214)
        let disabled = RunnerSlots(state: .busy, limit: 0, active: 0, waiting: 0)
        var hosted = vm
        func vmOnly() -> RunnerCardData {
            let mac = RunnerMacStatus(name: "Mini", slots: disabled, publicVM: hosted)
            return RunnerCardData(mac: mac, activity: RunnerActivity(sample: mac, report: nil))
        }
        hosted.details?.slots?[0] = .init(number: 1, state: .finishing, guest: nil, error: nil)
        #expect(vmOnly().running == 1)
        hosted.details?.slots?.removeFirst()
        hosted.state = .waitingForJob
        #expect(vmOnly().status == "Idle")
        #expect(vmOnly().indicator.style == .neutral && !vmOnly().indicator.showsLabel)
        hosted.state = .preparingVM
        hosted.details?.slots = [.init(number: 1, state: .preparingVM, guest: nil, error: nil)]
        #expect(vmOnly().indicator.style == .preparingVM && vmOnly().indicator.showsLabel)
        #expect(SlotMeter(hosted).preparing == 1)
        hosted.state = .offline
        #expect(vmOnly().running == nil && vmOnly().status == "VM status unavailable")
        #expect(vmOnly().storage == nil)
        #expect(vmOnly().indicator.style == .neutral)
        #expect(SlotMeter(hosted).note == "Offline" && SlotMeter(hosted).preparing == 0)
        let offline = RunnerCardData(mac: mac, activity: RunnerActivity(sample: mac, report: nil, relayIsOnline: false))
        #expect(offline.running == nil && offline.status == "Offline")
        #expect(offline.activity.separateVMStorage == nil)
        let reserved = RunnerMacStatus(name: "Mini", slots: .init(state: .available, limit: 3, active: 0, waiting: 0,
            workloads: [.init(id: workload.id, limit: 3, active: 0, waiting: 0, sharedVMJobs: 1)]))
        let maintenance = RunnerCardData(mac: reserved, activity: RunnerActivity(sample: reserved, report: nil))
        #expect(maintenance.running == 0 && maintenance.status == "Idle")
        let macs = PairedMacs(store: MemorySecretStore(), name: "Coordinator", role: .coordinator, browses: false)
        let peer = ListedMac(id: UUID(), name: "Mini")
        let probe = RunnerMacStatus(id: peer.id, name: peer.name, slots: reserved.slots, publicVM: vm)
        let early = macs.runnerStatus(of: peer).withNativeCapacity(from: [probe], managedBy: macs)
        let checking = RunnerActivity(sample: early, report: nil, connection: .checking)
        let pending = RunnerCardData(mac: early, activity: checking, hasSlotSample: true)
        #expect(pending.running == 1 && pending.status == "1 running")
        let vmSample = RunnerMacStatus(id: peer.id, name: peer.name, slots: .init(state: .unknown), publicVM: vm)
        let timeout = RunnerActivity(sample: vmSample, report: nil, connection: .unreachable("Settings timed out"))
        let partial = RunnerCardData(mac: vmSample, activity: timeout, hasSlotSample: true)
        #expect(partial.isReporting && partial.running == nil && partial.waiting == nil)
        #expect(partial.status == "1 running in VMs")
        #expect(partial.indicator.style == .running)
        #expect(partial.jobSummary == "1 running in VMs")
        #expect([maintenance, partial].compactMap(\.confirmedRunning).reduce(0, +) == 1)
        let paused = RunnerMacStatus(name: "Mini", slots: .init(state: .nativePaused, limit: 3, active: 0, waiting: 0,
            workloads: reserved.slots.workloads), publicVM: vm)
        let draining = RunnerCardData(mac: paused, activity: RunnerActivity(sample: paused, report: nil))
        #expect(draining.status == "1 running" && draining.capacityDetail == "Native queues paused")
        var missingVM = mac
        missingVM.publicVM?.state = .offline
        let native = RunnerCardData(mac: missingVM, activity: RunnerActivity(sample: missingVM, report: nil))
        #expect(native.confirmedRunning == 1 && native.running == nil)
        #expect(native.jobSummary == "1 native job running")
    }

    @Test func aDedicatedVMReportsResourcesOnlyWhileReachable() {
        let metrics = RunnerMetricSample(time: .now, clock: nil, cpu: nil, memory: .init(load: 0.95, pressure: 4))
        let vm = PublicRunnerStatus(repositoryID: 0, repository: nil, state: .running,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: 0, guest: nil, hostSample: metrics, macFamily: "Mac mini",
                           slots: [.init(number: 1, state: .waitingForMemory, guest: nil, error: nil)]))
        var mac = RunnerMacStatus(name: "Mini", slots: .init(state: .unavailable), publicVM: vm)
        let activity = RunnerActivity(sample: mac, report: nil)
        #expect(activity.sidebarStatus?.warning?.contains("Memory pressure is critical.") == true)
        #expect(activity.sidebarStatus?.warning?.contains("VM storage is low on space") == true)
        #expect(RunnerCardData(mac: mac, activity: activity).storage?.usage.free == 0)
        #expect(RunnerCardData(mac: mac, activity: activity).systemImage == "macmini")
        #expect(activity.sidebarStatus?.warning?.contains("A VM is waiting for memory.") == true)
        let unreachable = RunnerActivity(sample: mac, report: nil, connection: .unreachable("Timed out."))
        #expect(unreachable.sidebarStatus?.warning == "Timed out.")
        #expect(RunnerActivity(sample: mac, report: nil, connection: .checking).sidebarStatus == nil)
        mac.publicVM?.state = .offline
        #expect(RunnerActivity(sample: mac, report: nil).sidebarStatus == nil)
    }

    @Test func aPublicVMCanWaitForMemoryWithoutDetailsOrWhileAnotherVMRuns() {
        let message = "A VM is waiting for memory. It will retry automatically."
        var vm = PublicRunnerStatus(repositoryID: 0, repository: nil, state: .waitingForMemory)
        func activity() -> RunnerActivity {
            let mac = RunnerMacStatus(name: "Mini", slots: .init(state: .unavailable, reason: vm.state.rawValue), publicVM: vm)
            return RunnerActivity(sample: mac, report: nil)
        }
        #expect(activity().sidebarStatus?.warning == message)
        vm.details = .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: .init(time: .now, clock: nil, cpu: nil, memory: nil))
        #expect(activity().sidebarStatus?.warning == message)
        vm.state = .running
        vm.details?.slots = [
            .init(number: 1, state: .running, guest: nil, error: nil),
            .init(number: 2, state: .waitingForMemory, guest: nil, error: nil),
        ]
        #expect(activity().sidebarStatus?.warning == message)
        vm.details?.slots = nil
        #expect(activity().sidebarStatus == nil)
    }

    @Test func aFailedPublicVMExplainsTheWarningAlongsideNativeActivity() {
        let host = model(at: URL.temporaryDirectory.appending(path: UUID().uuidString))
        host.hostState = .running
        let idle = RunnerSlots(state: .available, available: 1, limit: 1, active: 0, waiting: 0)
        let sample = RunnerMacStatus(name: "Coordinator", slots: idle)
        host.vmError = "Could not open the VM image."
        let unattached = RunnerActivity(sample: sample, report: HostSettingsReport(host))
        #expect(unattached.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(unattached.sidebarStatus?.warning == host.vmError)

        var sampler = RunnerMetricSampler()
        host.vmError = nil
        host.publicVM = .init(repositoryID: 0, repository: nil, state: .failed,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: sampler.sample(), vmCount: 1, hosted: true))
        let activity = RunnerActivity(sample: sample, report: HostSettingsReport(host))
        #expect(activity.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(activity.sidebarStatus?.warning == "A VM needs attention.")

        host.runnerScanError = "Could not read the folder."
        host.publicVM?.details?.vmCount = 2
        host.publicVM?.details?.slots = [
            .init(number: 1, state: .failed, guest: nil, error: "Could not start the VM."),
            .init(number: 2, state: .waitingForJob, guest: nil, error: nil),
        ]
        let combined = RunnerActivity(sample: sample, report: HostSettingsReport(host))
        #expect(host.publicVM?.availability == "1 of 2 ready")
        #expect(combined.sidebarStatus?.warning == "Could not check GitHub runners. A VM needs attention.")
    }

    @Test func publicRunnerReadinessRequiresIndividualVMReports() {
        var sampler = RunnerMetricSampler()
        var vm = PublicRunnerStatus(repositoryID: 7, repository: "owner/App", state: .waitingForJob,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: sampler.sample(), vmCount: 1))
        #expect(vm.availability == "0 of 1 ready")
        vm.details?.slots = [.init(number: 1, state: .waitingForJob, guest: nil, error: nil)]
        vm.details?.repositories = [.init(id: 7, fullName: "owner/App", error: nil, readyCount: 0)]
        #expect(vm.availability == "0 of 1 ready")
        vm.details?.repositories?.append(.init(id: 8, fullName: "owner/Other", error: nil, readyCount: 1))
        #expect(vm.availability == "1 of 1 ready")
        vm.details?.slots?.append(.init(number: 2, state: .finishing, guest: nil, error: nil))
        let meter = SlotMeter(vm)
        #expect(meter.limit == 1 && meter.ready == 1 && meter.inUse == 0)
        #expect(meter.detail == "1 of 1 ready · 1 running")
        vm.details?.vmCount = 2
        vm.details?.slots?[1] = .init(number: 2, state: .preparingVM, guest: nil, error: nil)
        let mixed = SlotMeter(vm)
        #expect(mixed.ready == 1 && mixed.preparing == 1 && mixed.inUse == 0)
        #expect(mixed.detail == "1 of 2 ready · 1 preparing")
        vm.details?.vmCount = 1
        vm.state = .preparingVM
        vm.details?.slots = []
        #expect(SlotMeter(vm).preparing == 0)
        vm.state = .waitingForRepositories
        #expect(vm.availability == "0 of 1 ready")
        vm.state = .running
        vm.details?.slots = [.init(number: 1, state: .running, guest: nil, error: nil)]
        #expect(vm.availability == "0 of 1 ready")
        vm.details?.vmCount = 0
        #expect(vm.availability == "Off")
        let off = SlotMeter(vm)
        #expect(off.isDisabled && off.note == nil && off.detail == "Off · 1 running")
    }

    @Test func aRunningPublicVMDoesNotHideAnotherVMsFailure() {
        let running = PublicRunnerStatus.Slot(number: 1, state: .running, guest: nil, error: nil)
        let failed = PublicRunnerStatus.Slot(number: 2, state: .failed, guest: nil, error: "Could not start the VM.")
        var vm = PublicRunnerStatus(repositoryID: 0, repository: nil, state: .running,
            details: .init(cpuCount: 6, memoryBytes: 1024, volumeFreeBytes: nil, guest: nil,
                           hostSample: .init(time: .now, clock: nil, cpu: nil, memory: nil),
                           vmCount: 2, slots: [running, failed], hosted: true))
        let idle = RunnerSlots(state: .available, available: 1, limit: 1, active: 0, waiting: 0)
        let activity = RunnerActivity(sample: RunnerMacStatus(name: "Coordinator", slots: idle, publicVM: vm), report: nil)
        #expect(activity.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(activity.sidebarStatus?.warning == "A VM needs attention.")

        let disabled = RunnerSlots(state: .busy, limit: 0, active: 0, waiting: 0)
        let vmOnly = RunnerActivity(sample: RunnerMacStatus(name: "Coordinator", slots: disabled, publicVM: vm), report: nil)
        #expect(vmOnly.sidebarStatus?.warning == "A VM needs attention.")

        var offline = vm
        offline.state = .offline
        let stale = RunnerActivity(sample: RunnerMacStatus(name: "Coordinator", slots: idle, publicVM: offline), report: nil)
        #expect(offline.availability == nil)
        #expect(stale.sidebarStatus == nil)

        vm.details?.slots = [running, .init(number: 2, state: .waitingForJob, guest: nil, error: nil)]
        vm.details?.receipt = .init(id: UUID(), error: "Could not save the change.")
        vm.details?.storage = .init(directory: URL(filePath: "/VM"), pending: nil, volumes: nil, copying: false,
                                   error: "The move failed. The original is still in use.")
        let healthy = RunnerActivity(sample: RunnerMacStatus(name: "Coordinator", slots: idle, publicVM: vm), report: nil)
        #expect(vm.availability == "1 of 2 ready")
        #expect(healthy.sidebarStatus == nil)

        vm.details?.repositories = [
            .init(id: 1, fullName: "owner/One", error: nil, readyCount: 1),
            .init(id: 2, fullName: "owner/Two", error: "Approval missing.", readyCount: 0),
        ]
        let partial = RunnerActivity(sample: RunnerMacStatus(name: "Coordinator", slots: idle, publicVM: vm), report: nil)
        #expect(partial.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(partial.sidebarStatus?.warning == "owner/Two: Approval missing.")
    }

    @Test(arguments: ["developer-directory", "build-service-path", "JobDefaults/options.json"])
    func unreadableJobSettingsNeedAttentionEvenWithFreeSlots(_ path: String) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let file = installation.hostRoot.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: file)
        let host = HostSettingsModel(installation: installation)
        defer { await closeAuditLogs(host) }
        host.hostState = .running
        let sample = RunnerMacStatus(name: "Coordinator", slots: RunnerSlots(state: .available, available: 1))
        let report = HostSettingsReport(host)
        let activity = RunnerActivity(sample: sample, report: report)
        #expect(activity.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        let warning = try #require(activity.sidebarStatus?.warning)
        #expect(warning == (report.xcodeError ?? report.buildServiceError ?? "Could not read job defaults."))
    }

    @Test func missingJobToolsAreReportedTogetherWithServiceProblems() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try installation.saveDeveloperDirectory(root.appending(path: "Xcode.app/Contents/Developer"))
        try installation.saveBuildServiceExecutableURL(root.appending(path: "BuildService"))
        let host = HostSettingsModel(installation: installation)
        defer { await closeAuditLogs(host) }
        host.hostState = .running
        host.setPaused(true)
        host.runnerScanError = "Could not read the folder."
        let activity = RunnerActivity(sample: nil, report: HostSettingsReport(host))
        #expect(activity.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(activity.sidebarStatus?.warning == "Could not check GitHub runners. The saved Xcode is no longer installed. The saved build service is missing.")
    }

    @Test func runnerServiceProblemsLeaveNativeCapacityVisible() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage(at: root.appending(path: "Active")))
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 3)
        await host.refreshPoolStatus()
        let slots = await host.readRunnerSlots()
        let sample = RunnerMacStatus(name: "Coordinator", slots: slots)
        let window = serviceWindow(host)
        func runner(_ name: String, _ state: RunnerServiceState, error: String? = nil) -> RunnerSettingsRow {
            .init(directory: root.appending(path: name), name: name, state: state, configurationError: error)
        }
        host.runners = [runner("A", .listening), runner("B", .paused), runner("C", .listening), runner("D", .finishing)]
        let healthy = HostSettingsReport(host)
        #expect(healthy.runnerServiceSummary == "2 listening for GitHub jobs · 1 paused · 1 finishing a job")
        #expect(healthy.runnerServiceWarning == nil)
        #expect(healthy.runnerUnavailableReason == nil)
        let idle = RunnerActivity(sample: nil, report: healthy)
        #expect(idle.sidebarStatus == nil)
        #expect(window.sidebarGroups.flatMap(\.rows).allSatisfy { $0.status == nil })
        host.setPaused(true)
        #expect(HostSettingsReport(host).stateSymbol == "pause.circle.fill")
        #expect(window.runnerRows.last?.status == nil)
        host.setPaused(false)
        host.runners += [runner("E", .failed), runner("F", .stopped), runner("G", .starting, error: "Invalid settings."),
                         runner("H", .individualService)]
        let report = HostSettingsReport(host)
        let activity = RunnerActivity(sample: sample, report: report)
        #expect(report.runnerServiceWarning == "4 GitHub runners need attention.")
        #expect(activity.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(window.runnerRows.last?.status?.warning == report.runnerServiceWarning)
        #expect(window.sidebarGroups.first?.rows.first { $0.pane.pane == .settings(.runners) }?.status == window.runnerRows.first?.status)
        host.runners = []
        host.runnerScanError = "Could not read the folder."
        #expect(HostSettingsReport(host).runnerServiceWarning == "Could not check GitHub runners.")
        #expect(window.runnerRows.last?.status?.warning == "Could not check GitHub runners.")
        let offline = RunnerActivity(sample: sample, report: nil, connection: .notFound)
        #expect(offline.sidebarStatus?.symbol == "questionmark.circle")
        #expect(offline.sidebarStatus?.warning == "Not found on the local network")
    }

    @Test func reportedSpareSlotsCanBeReservedAlongsideAnOlderWaiter() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        let pool = host.pool
        try await pool.configure(maximumConcurrentJobs: 2)
        host.storageDidBecomeAvailable(try host.installation.initializeStorage(at: root.appending(path: "Active")))
        host.hostState = .running
        let older = try await pool.enqueue(requestedAt: Date())
        let slots = await host.readRunnerSlots()
        var expected = RunnerSlots(state: .available, available: 1, limit: 2, active: 0, waiting: 1, workloads: [
            .init(id: RunnerWorkload.simulator.rawValue, limit: 2, active: 0, waiting: 1, admission: .accepting,
                  sharedWorkloads: Dictionary(uniqueKeysWithValues: RunnerWorkload.allCases.map { ($0.rawValue, .accepting) })),
        ])
        let waiter = try #require(try await pool.status()?.waitingJobIDs?.first)
        expected.waitingJobIDs = [waiter]
        #expect(slots == expected)
        #expect(slots.activity == "0 running · 1 waiting")
        #expect(RunnerActivity(sample: nil, report: HostSettingsReport(host)).runnerDetail == "0 of 2 in use")
        await host.refreshPoolStatus()
        #expect(host.poolStatus?.usedSlots == 0)
        let spare = try #require(try await pool.reserveAvailableSlot())
        try await spare.withDescriptor { _ in
            let next = try #require(try await pool.reserve(older))
            try await next.withDescriptor { _ in
                await host.refreshPoolStatus()
                let usage = await host.poolStatus?.usedSlots
                #expect(usage == 2)
                let sample = await RunnerMacStatus(name: "Runner", slots: host.readRunnerSlots())
                let detail = await RunnerActivity(sample: sample, report: nil).runnerDetail
                #expect(detail == "2 of 2 in use")
            }
        }
    }

    @Test func occupiedSimulatorSlotsLeaveMacOSAndShortCheckSlotsAvailable() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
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
                    let usage = await host.additionalPoolStatus[RunnerWorkload.checks.rawValue]?.usedSlots
                    #expect(usage == 1)
                    let slots = await host.readRunnerSlots()
                    #expect(slots.workloads?.last?.summary == "Disabled · 1 running · 0 waiting")
                    #expect(slots.workloads?.last?.capacity == "Off")
                    try await MainActor.run {
                        let meter = SlotMeter(try #require(slots.workloads?.last))
                        #expect(meter.title == "Checks" && meter.isDisabled && meter.note == nil)
                        #expect(meter.detail == "Off · 1 in use")
                    }
                    #expect(try await checks.reserveAvailableSlot() == nil)
                }
            }
        }
        #expect(try await base.workloadStatuses().values.allSatisfy { $0.activeJobCount == 0 })
        _ = try await base.configureHosted(.init(macOSJobs: 0))
        var enabled = try await base.workloadStatuses()
        let onlySimulator = enabled.removeValue(forKey: .simulator)
        #expect(RunnerSlots(pool: onlySimulator, additional: enabled, poolError: nil, storageError: nil).activity == "macOS disabled")
        _ = try await base.configureHosted(.init(maximumConcurrentJobs: 0, macOSJobs: 0, checkJobs: 0))
        var statuses = try await base.workloadStatuses()
        let simulator = statuses.removeValue(forKey: .simulator)
        let disabled = RunnerSlots(pool: simulator, additional: statuses, poolError: nil, storageError: nil)
        #expect(disabled.activity == "Disabled")
        host.storagePreparationFailed(CocoaError(.fileWriteNoPermission))
        await host.refreshPoolStatus()
        let report = HostSettingsReport(host)
        #expect(report.runnerUnavailableReason == host.storageError)

        host.vmSetup = VMSetupStatus(phase: .failed("Could not verify the image."))
        #expect(HostSettingsReport(host).vmSetupWarning == nil)
        #expect(HostSettingsReport(host).vmSetup?.phase == .failed("Could not verify the image."))
        try await base.configureHosted(.init(vmCount: 1))
        await host.refreshPoolStatus()
        let vmOnly = HostSettingsReport(host)
        #expect(vmOnly.vmSetupWarning == "Set Concurrent VMs to Off and save before setting up a new image.")
        #expect(vmOnly.vmSetup?.phase == .failed("Could not verify the image."))
        #expect(vmOnly.poolStatus?.configuration.vmCount == 1)
    }

    @Test func poolApplySavesCapacityAndRetentionWithoutSavingRepositoryDraft() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        let settings = HostSettingsModel(installation: installation)
        defer { await closeAuditLogs(settings) }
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
        try await waitForObservation { !runnerPane.isSaving }

        #expect(settings.poolStatus?.configuration.simulatorRetention == .forever)
        #expect(settings.runnerDraft.errors[.pool] == nil)
        #expect(settings.simulatorPoolError == nil)
        #expect(!settings.isApplyingPoolConfiguration)
        #expect(try settings.pool.configuration()?.maximumConcurrentJobs == 2)
        #expect(try GitHubHostConfiguration.load(from: record).repositories == [repository])
        let reopened = model(at: root)
        defer { await closeAuditLogs(reopened) }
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
        defer { await closeAuditLogs(settings) }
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
        defer { await closeAuditLogs(settings) }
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
        defer { await closeAuditLogs(settings) }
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
        try await settings.audit.close()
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
        try await settings.audit.close()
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
        try await settings.audit.close()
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
        defer { await closeAuditLogs(settings) }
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
        defer { try? FileManager.default.removeItem(at: root) }
        let record = installation.hostRoot.appending(path: "github-host.json")
        let repository = GitHubRepository(id: 1, fullName: "owner/Project")
        try GitHubHostConfiguration(repositories: [repository]).save(to: record)
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
        try await settings.pool.configure(maximumConcurrentJobs: 4)
        await settings.refreshPoolStatus()
        settings.github.selectedRepositoryIDs = []
        settings.runnerDraft.pool.capacityInput = "6"
        // Block atomic replacement of the repository file while the audit database remains writable.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: record.path)
        defer {
            do { try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: record.path) }
            catch { Issue.record(error) }
        }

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
        #expect(settings.poolStatus?.usedSlots == 2)
        for job in jobs { job.finish.finish() }
        for job in jobs { try await job.job.value }
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus?.activeJobCount == 0)
        try await settings.audit.close()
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
        #expect(settings.poolStatus?.usedSlots == 1)
        let slots = await settings.readRunnerSlots()
        #expect(slots.workloads?.first?.capacity == "1 of 1")
        let mac = RunnerMacStatus(name: "Runner", slots: slots)
        let card = RunnerCardData(mac: mac, activity: RunnerActivity(sample: mac, report: nil))
        #expect(card.status == "1 running")
        #expect(RunnerSummary([card]).waiting == 3)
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
        try await settings.audit.close()
        try FileManager.default.removeItem(at: root)
    }

    @Test func anExplicitRefreshDoesNotJoinAnOlderPoolSnapshot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (captured, capture) = AsyncStream<Void>.makeStream()
        let (release, finish) = AsyncStream<Void>.makeStream()
        defer { capture.finish(); finish.finish() }
        let reads = Mutex(0)
        let host = HostSettingsModel(installation: HostInstallation(homeDirectory: root.appending(path: "Home")),
            poolStatusReader: { pool in
                let snapshot = try await pool.workloadStatuses()
                let first = reads.withLock { count in defer { count += 1 }; return count == 0 }
                if first {
                    capture.yield(())
                    for await _ in release { break }
                }
                return snapshot
            })
        defer { await closeAuditLogs(host) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage(at: root.appending(path: "Active")))
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let earlier = Task { await host.refreshPoolStatus() }
        defer { earlier.cancel() }
        var capturedRead = captured.makeAsyncIterator()
        await capturedRead.next()
        try await host.pool.configure(maximumConcurrentJobs: 3)
        var occupied = try await host.pool.reserveAvailableSlot()
        defer { occupied = nil }
        try #require(occupied != nil)
        let fresh = Task {
            // This MainActor turn registers the new refresh before the released result can be applied.
            finish.yield(())
            await host.refreshPoolStatus()
        }
        defer { fresh.cancel() }
        await earlier.value
        await fresh.value
        #expect(host.poolStatus?.configuration.maximumConcurrentJobs == 3)
        #expect(host.poolStatus?.activeJobCount == 1)
        #expect(host.runnerDraft.pool.capacityInput == "3")
    }

    @Test(arguments: [false, true])
    func lateCapacityReadersDoNotJoinAnEarlierFullSample(storageStillPending: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let holdPool = Mutex(false), holdStorage = Mutex(false)
        let (poolStarted, capturePool) = AsyncStream<Void>.makeStream()
        let (storageStarted, captureStorage) = AsyncStream<Void>.makeStream()
        let (releasePool, finishPool) = AsyncStream<Void>.makeStream()
        let (releaseStorage, finishStorage) = AsyncStream<Void>.makeStream()
        defer { capturePool.finish(); captureStorage.finish(); finishPool.finish(); finishStorage.finish() }
        let host = HostSettingsModel(installation: HostInstallation(homeDirectory: root.appending(path: "Home")),
            poolStatusReader: { pool in
                let result = try await pool.workloadStatuses()
                if holdPool.withLock({ value in defer { value = false }; return value }) {
                    capturePool.yield(())
                    for await _ in releasePool { break }
                }
                return result
            }, storageAvailabilityReader: { storage in
                try await RemoteOperations.requireStorage(storage)
                if holdStorage.withLock({ value in defer { value = false }; return value }) {
                    captureStorage.yield(())
                    for await _ in releaseStorage { break }
                }
            })
        defer { await closeAuditLogs(host) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage(at: root.appending(path: "Active")))
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 2)
        #expect((await host.readRunnerSlots()).available == 2)
        try await host.pool.configure(maximumConcurrentJobs: 4)
        holdPool.withLock { $0 = true }
        holdStorage.withLock { $0 = true }
        let first = Task { await host.readRunnerSlots() }
        defer { first.cancel() }
        var pool = poolStarted.makeAsyncIterator(), storage = storageStarted.makeAsyncIterator()
        await pool.next()
        await storage.next()
        if storageStillPending {
            finishPool.finish()
            try await waitForObservation { host.poolStatus?.configuration.maximumConcurrentJobs == 4 }
        } else {
            finishStorage.finish()
        }
        try await host.pool.configure(maximumConcurrentJobs: 3)
        var occupied = try await host.pool.reserveAvailableSlot()
        defer { occupied = nil }
        try #require(occupied != nil)
        let later = Task {
            // Register before the released first result can be delivered on this actor.
            finishPool.finish()
            finishStorage.finish()
            return await host.readRunnerSlots()
        }
        defer { later.cancel() }
        _ = await first.value
        let current = await later.value
        #expect(current.limit == 3 && current.active == 1 && current.available == 2)
    }

    @Test func lateCapacityReadersRecheckStorageAfterTheFirstReply() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let reads = Mutex(0)
        let (firstStarted, captureFirst) = AsyncStream<Void>.makeStream()
        let (secondStarted, captureSecond) = AsyncStream<Void>.makeStream()
        let (releaseFirst, finishFirst) = AsyncStream<Void>.makeStream()
        let (releaseSecond, finishSecond) = AsyncStream<Void>.makeStream()
        defer { captureFirst.finish(); captureSecond.finish(); finishFirst.finish(); finishSecond.finish() }
        let host = HostSettingsModel(installation: HostInstallation(homeDirectory: root.appending(path: "Home")),
            poolStatusReader: { pool in
                let result = try await pool.workloadStatuses()
                let sample = reads.withLock { value in defer { value += 1 }; return value }
                if sample == 1 {
                    captureFirst.yield(())
                    for await _ in releaseFirst { break }
                } else if sample == 2 {
                    captureSecond.yield(())
                    for await _ in releaseSecond { break }
                }
                return result
            })
        defer { await closeAuditLogs(host) }
        let storage = try host.installation.initializeStorage(at: root.appending(path: "Active"))
        host.storageDidBecomeAvailable(storage)
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 2)
        #expect((await host.readRunnerSlots()).available == 2)
        let first = Task { await host.readRunnerSlots() }
        defer { first.cancel() }
        var firstRead = firstStarted.makeAsyncIterator()
        await firstRead.next()
        let second = Task {
            finishFirst.finish()
            return await host.readRunnerSlots()
        }
        defer { second.cancel() }
        #expect((await first.value).available == 2)
        var secondRead = secondStarted.makeAsyncIterator()
        await secondRead.next()
        try FileManager.default.removeItem(at: storage.workDirectory)
        let later = Task {
            finishSecond.finish()
            return await host.readRunnerSlots()
        }
        defer { later.cancel() }
        _ = await second.value
        let unavailable = await later.value
        #expect(unavailable.status == .unavailable && unavailable.reason?.contains("storage") == true)
        #expect(host.poolStatus?.configuration.maximumConcurrentJobs == 2 && host.poolError == nil)
    }

    @Test func lateStorageReadersWaitEvenBeforeTheirSharedPoolReadStarts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let poolReads = Mutex(0), storageReads = Mutex(0)
        let (poolStarted, capturePool) = AsyncStream<Void>.makeStream()
        let (storageFinished, captureStorage) = AsyncStream<Void>.makeStream()
        let (releasePool, finishPool) = AsyncStream<Void>.makeStream()
        defer { capturePool.finish(); captureStorage.finish(); finishPool.finish() }
        let host = HostSettingsModel(installation: HostInstallation(homeDirectory: root.appending(path: "Home")),
            poolStatusReader: { pool in
                let result = try await pool.workloadStatuses()
                let sample = poolReads.withLock { value in defer { value += 1 }; return value }
                if sample == 1 {
                    capturePool.yield(())
                    for await _ in releasePool { break }
                }
                return result
            }, storageAvailabilityReader: { storage in
                let sample = storageReads.withLock { value in defer { value += 1 }; return value }
                try await RemoteOperations.requireStorage(storage)
                if sample == 2 { captureStorage.yield(()) }
            })
        defer { await closeAuditLogs(host) }
        let storage = try host.installation.initializeStorage(at: root.appending(path: "Active"))
        host.storageDidBecomeAvailable(storage)
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 2)
        #expect((await host.readRunnerSlots()).available == 2)
        try FileManager.default.removeItem(at: storage.workDirectory)
        let background = Task { await host.refreshPoolStatus() }
        defer { background.cancel() }
        var pool = poolStarted.makeAsyncIterator()
        await pool.next()
        try await waitForObservation { host.runnerSlots.status == .unavailable }
        try FileManager.default.createDirectory(at: storage.workDirectory, withIntermediateDirectories: true)
        let first = Task { await host.readRunnerSlots() }
        defer { first.cancel() }
        var checkedStorage = storageFinished.makeAsyncIterator()
        await checkedStorage.next()
        try FileManager.default.removeItem(at: storage.workDirectory)
        let later = Task {
            finishPool.finish()
            return await host.readRunnerSlots()
        }
        defer { later.cancel() }
        _ = await first.value
        await background.value
        let unavailable = await later.value
        #expect(unavailable.status == .unavailable && unavailable.reason?.contains("storage") == true)
        #expect(host.poolError == nil && host.poolStatus?.configuration.maximumConcurrentJobs == 2)
    }

    @Test func capacityDeliveryRechecksAQueueResumedAfterSampling() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let resumed = Mutex(false), resumedReads = Mutex(0)
        let (resampleStarted, capture) = AsyncStream<Void>.makeStream()
        let (releaseResample, finish) = AsyncStream<Void>.makeStream()
        defer { capture.finish(); finish.finish() }
        let host = HostSettingsModel(installation: HostInstallation(homeDirectory: root.appending(path: "Home")),
            poolStatusReader: { pool in
                let result = try await pool.workloadStatuses()
                if resumed.withLock({ $0 }) {
                    let sample = resumedReads.withLock { count in defer { count += 1 }; return count }
                    if sample == 0 {
                        capture.yield(())
                        for await _ in releaseResample { break }
                    }
                }
                return result
            })
        defer { await closeAuditLogs(host) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage(at: root.appending(path: "Active")))
        host.hostState = .running
        try await host.pool.configure(.init(maximumConcurrentJobs: 1, vmCount: 0, shareSimulatorSlots: true))
        host.setWorkloadPaused(true, workload: .simulator)
        let waiting = try await host.pool.enqueue(requestedAt: .now, work: .paired(.simulator, intake: host.installation.intake))
        defer { try? waiting.withdraw() }
        let paused = await host.readRunnerSlots()
        #expect(paused.available == 1 && paused.waiting == 1)
        let clock = CapacityDeliveryClock()
        defer { clock.delivery.continuation.finish(); clock.release.continuation.finish() }
        let reading = Task { await HostLink.$clock.withValue(clock) { await host.readRunnerSlots() } }
        defer { reading.cancel() }
        var delivered = clock.delivery.stream.makeAsyncIterator()
        await delivered.next()
        resumed.withLock { $0 = true }
        host.setWorkloadPaused(false, workload: .simulator)
        var resampling = resampleStarted.makeAsyncIterator()
        await resampling.next()
        clock.release.continuation.finish()
        finish.finish()
        let current = await reading.value
        #expect(current.available == 0 && current.waiting == 1)
        #expect(resumedReads.withLock { $0 } == 1)
        #expect(try await host.pool.reserveAvailableSlot() == nil)
    }

    @Test func capacityWaitsForItsFirstStorageVerdict() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (started, capture) = AsyncStream<Void>.makeStream()
        let (release, finish) = AsyncStream<Void>.makeStream()
        defer { capture.finish(); finish.finish() }
        let host = HostSettingsModel(installation: HostInstallation(homeDirectory: root.appending(path: "Home")),
            storageAvailabilityReader: { storage in
                try await RemoteOperations.requireStorage(storage)
                capture.yield(())
                for await _ in release { break }
            })
        defer { await closeAuditLogs(host) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage(at: root.appending(path: "Active")))
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 2)
        await host.refreshPoolStatus()
        var captured = started.makeAsyncIterator()
        await captured.next()
        #expect(host.poolStatus?.configuration.maximumConcurrentJobs == 2)
        #expect(host.runnerSlots.status == .refreshing)
        #expect(host.runnerSlots.available == nil && host.runnerSlots.active == nil)
        #expect(HostSettingsReport(host).jobCounts == nil)
        finish.finish()
        #expect((await host.readRunnerSlots()).available == 2)
    }

    @Test func capacityReaderTimeoutsDoNotChangeCompletedIOResults() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocking = Mutex(false)
        let (storageStarted, captureStorage) = AsyncStream<Void>.makeStream()
        let (poolStarted, capturePool) = AsyncStream<Void>.makeStream()
        let (releaseStorage, finishStorage) = AsyncStream<Void>.makeStream()
        let (releasePool, finishPool) = AsyncStream<Void>.makeStream()
        defer { captureStorage.finish(); capturePool.finish(); finishStorage.finish(); finishPool.finish() }
        let host = HostSettingsModel(installation: HostInstallation(homeDirectory: root.appending(path: "Home")),
            poolStatusReader: { pool in
                let result = try await pool.workloadStatuses()
                if blocking.withLock({ $0 }) {
                    capturePool.yield(())
                    for await _ in releasePool { break }
                }
                return result
            }, storageAvailabilityReader: { storage in
                try await RemoteOperations.requireStorage(storage)
                if blocking.withLock({ $0 }) {
                    captureStorage.yield(())
                    for await _ in releaseStorage { break }
                }
            })
        defer { await closeAuditLogs(host) }
        host.storageDidBecomeAvailable(try host.installation.initializeStorage(at: root.appending(path: "Active")))
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 2)
        #expect((await host.readRunnerSlots()).available == 2)
        blocking.withLock { $0 = true }
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            let first = Task { await host.readRunnerSlots() }
            defer { first.cancel() }
            var storage = storageStarted.makeAsyncIterator()
            var pool = poolStarted.makeAsyncIterator()
            await storage.next()
            await pool.next()
            let second = Task { await host.readRunnerSlots() }
            defer { second.cancel() }
            let timeout = HostLink.requestTimeout + HostLink.requestTimeout / 2
            try await clock.waitForTimer(after: timeout, count: 2)
            clock.advance(by: timeout)
            #expect((await first.value).status == .unknown)
            #expect((await second.value).status == .unknown)
            #expect(host.poolStatus?.configuration.maximumConcurrentJobs == 2)
            #expect(host.poolStatus?.activeJobCount == 0 && host.poolError == nil)
            #expect(host.runnerSlots.status == .stale && host.runnerSlots.available == nil && host.runnerSlots.active == nil)
            let timedOut = HostSettingsReport(host)
            #expect(timedOut.jobCounts == nil)
            #expect(timedOut.overviewStatus.warning == "Could not check runner capacity.")
            #expect(timedOut.runnerUnavailableReason == nil)
            let shown = CoordinatorSource.local(host).inventory(samples: [], session: nil, failed: false)
            #expect(shown?.first?.slots.status == .stale && shown?.first?.slots.available == nil)
            let activity = RunnerActivity(sample: shown?.first, report: timedOut)
            #expect(activity.sidebarStatus?.warning?.contains("Could not check runner capacity.") == true)
            finishStorage.finish()
            finishPool.finish()
            #expect((await host.readRunnerSlots()).available == 2)
        }
    }

    @Test func poolRefreshPreservesTheLastStorageFailureUntilANewProbeSucceeds() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = model(at: root)
        defer { await closeAuditLogs(host) }
        let storage = try host.installation.initializeStorage(at: root.appending(path: "Active"))
        host.storageDidBecomeAvailable(storage)
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 1)
        #expect((await host.readRunnerSlots()).status == .available)
        try FileManager.default.removeItem(at: storage.workDirectory)
        let unavailable = await host.readRunnerSlots()
        #expect(unavailable.status == .unavailable && unavailable.reason?.contains("storage") == true)
        host.setWorkloadPaused(true, workload: .checks)
        #expect(host.runnerSlots.status == .unavailable && host.runnerSlots.reason == unavailable.reason)
        try await host.pool.configure(maximumConcurrentJobs: 3)
        await host.refreshPoolStatus()
        #expect(host.poolStatus?.configuration.maximumConcurrentJobs == 3)
        #expect(host.runnerDraft.pool.capacityInput == "3")
        #expect(host.runnerSlots.status == .unavailable && host.runnerSlots.reason == unavailable.reason)
        #expect((await host.readRunnerSlots()).status == .unavailable)
        try FileManager.default.createDirectory(at: storage.workDirectory, withIntermediateDirectories: true)
        #expect((await host.readRunnerSlots()).status == .available)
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
        settings.storageDidBecomeAvailable(try settings.installation.initializeStorage(at: root.appending(path: "Active")))
        settings.hostState = .running
        await settings.refreshPoolStatus()
        await settings.applyPoolConfiguration()
        #expect(settings.poolStatus?.configuration.maximumConcurrentJobs == 4)
        _ = await settings.readRunnerSlots()
        try FileManager.default.removeItem(at: settings.pool.directory)
        try Data().write(to: settings.pool.directory)
        await settings.refreshPoolStatus()
        #expect(settings.poolStatus == nil)
        #expect(settings.poolError != nil)
        let report = HostSettingsReport(settings)
        let sample = RunnerMacStatus(name: "Coordinator", slots: RunnerSlots(state: .available, available: 1))
        let activity = RunnerActivity(sample: sample, report: report)
        #expect(activity.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(activity.sidebarStatus?.warning == report.poolError)
        _ = await settings.readRunnerSlots()
        let unavailable = HostSettingsReport(settings)
        #expect(unavailable.runnerUnavailableReason == nil)
        #expect(unavailable.overviewStatus.warning == nil)
        let failed = RunnerActivity(sample: nil, report: unavailable)
        #expect(failed.sidebarStatus?.symbol == "exclamationmark.triangle.fill")
        #expect(failed.sidebarStatus?.warning == unavailable.poolError)
        try await settings.audit.close()
        try FileManager.default.removeItem(at: root)
    }

    @Test func installedPathsComeFromOneHomeDirectory() throws {
        // Xcode runs the app with an argument that AppKit reads. An operation's own options follow the terminator.
        let arguments = HostOptions.ownArguments(in: [
            "-NSDocumentRevisionsDebugMode", "YES", "--home-directory", "/tmp/Fixture home", "--", "test", "-quiet",
        ])
        #expect(arguments == ["--home-directory", "/tmp/Fixture home", "--", "test", "-quiet"])
        let options = try HostOptions.parse(Array(arguments.prefix(2)))
        #expect(options.installation.hostRoot == URL(filePath: "/tmp/Fixture home/Library/Application Support/XcodeRunnerKit.noindex"))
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
        defer { await closeAuditLogs(settings) }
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
        try await waitForObservation { !pane.isSaving }
        #expect(draft.errors[.runnerLabels] != nil)
        #expect(pane.report?.runnerLabelsReadError != nil)
        #expect(try Data(contentsOf: installation.hostRoot.appending(path: "runner-labels")) == Data([0xff]))
        #expect(try installation.developerDirectory() == nil)
        #expect(pane.report?.xcodeError == nil)

        settings.hostState = .running
        #expect(pane.canSave)
        pane.save()
        try await waitForObservation { !pane.isSaving }
        #expect(try installation.runnerLabels().isEmpty)
        #expect(pane.report?.runnerLabelsReadError == nil)
        #expect(draft.errors.isEmpty)
        #expect(!pane.canSave)
    }

    @Test func keepingAnUnreadXcodeAfterAFailedSaveOmitsItUntilEditedAgain() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try await modelWithUnreadSettings(at: root)
        defer { await closeAuditLogs(settings) }
        let pane = MacPaneModel(settings: settings)
        let draft = settings.runnerDraft
        draft.selectedXcode = "relative"
        pane.save()
        try await waitForObservation { !pane.isSaving }
        #expect(draft.errors[.xcode] != nil)
        let keep = try #require(pane.xcodeChoices.first { $0.title == "Keep saved Xcode" })
        draft.selectedXcode = keep.id
        #expect(draft.errors[.xcode] == nil)
        #expect(pane.report?.xcodeError != nil)
        #expect(!pane.hasEdits && !pane.canSave)
        draft.pool.capacityInput = "3"
        pane.save()
        try await waitForObservation { !pane.isSaving }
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
        defer { await closeAuditLogs(settings) }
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
        defer { await closeAuditLogs(settings) }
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
        defer { await closeAuditLogs(settings) }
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
        try await waitForObservation { !pane.isSaving }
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
        defer { await closeAuditLogs(settings) }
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
        try await waitForObservation { !pane.isSaving }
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
        defer { await closeAuditLogs(settings) }
        settings.storageDidBecomeAvailable(active)
        settings.hostState = .running
        #expect(HostSettingsReport(settings).storageMessage.contains("must not contain or be inside Work, CompilationCache, or Build."))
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
        #expect(HostSettingsReport(settings).storageMessage ==
            "Saved. The folder will change when XcodeHomeRunner restarts. For moves, the destination must not contain or be inside Work, CompilationCache, or Build. Finish work using runner storage before restarting.")
        #expect(settings.hostState == .running)
    }

    @Test func savingTheCurrentFolderAgainCancelsAPendingMove() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
        let active = try settings.installation.initializeStorage(at: root.appending(path: "Active"))
        settings.storageDidBecomeAvailable(active)
        let alias = root.appending(path: "Current")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: active.directory)
        let next = root.appending(path: "Next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)

        settings.runnerDraft.storageDirectory = next.path(percentEncoded: false)
        await settings.saveStorageSelection()
        #expect(HostSettingsReport(settings).storageChangeIsPending)
        for folder in [alias, active.directory] {
            settings.runnerDraft.storageDirectory = folder.path(percentEncoded: false)
            await settings.saveStorageSelection()
            #expect(settings.runnerDraft.errors[.storage] == nil)
            #expect(!HostSettingsReport(settings).storageChangeIsPending)
            #expect(try settings.installation.requestedStorageDirectory() == active.directory)
        }
        #expect(try await settings.installation.prepareStorageForLaunch().directory == active.directory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: next.path).isEmpty)
    }

    @Test func storageSavePreservesSelectionsUntilCurrentConfigurationIsRepaired() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let active = try installation.initializeStorage(at: root.appending(path: "Active"))
        let settings = HostSettingsModel(installation: installation)
        defer { await closeAuditLogs(settings) }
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
        defer { await closeAuditLogs(settings) }
        await settings.configureDefaultPool()
        await settings.refreshPoolStatus()
        let pane = MacPaneModel(settings: settings)
        settings.storageDidBecomeUnavailable(CocoaError(.fileReadNoSuchFile))
        #expect(pane.canSave)
        settings.storagePreparationIsTakingLonger()
        #expect(pane.report?.hostState == .stillPreparingStorage)
        let sample = await RunnerMacStatus(name: "Runner", slots: settings.readRunnerSlots())
        let activity = RunnerActivity(sample: sample, report: pane.report)
        #expect(activity.sidebarStatus == nil)
        #expect(activity.runnerDetail == "Still preparing storage")
        #expect(!pane.canSave)
    }

    @Test func storageSelectionRemainsUsableAfterStartupFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = model(at: root)
        defer { await closeAuditLogs(settings) }
        settings.storagePreparationFailed(CocoaError(.fileWriteNoPermission))
        #expect(settings.hostState == .needsAttention)
        #expect(settings.storageError != nil)
        #expect(HostSettingsReport(settings).storageMessage.contains("must not contain or be inside Work, CompilationCache, or Build."))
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
