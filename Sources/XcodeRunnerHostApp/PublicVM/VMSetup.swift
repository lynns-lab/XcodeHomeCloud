import Foundation
import Observation
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

struct VMSetupStatus: Codable, Equatable, Sendable {
    var step: String?
    var directory: String?
    var error: String?
    var notice: String?
    var isRunning: Bool { step != nil }
}

enum VMSetupRequest: Codable, Sendable {
    case create(directory: String?, xcode: String, restoreImage: String?, acceptGuestXcodeLicense: Bool,
                acceptGuestMacOSLicense: Bool = false, iOSRuntimeBuilds: [String] = [])
    case existing(directory: String)

    func validated(xcodes: [InstalledXcode]) throws -> Self {
        switch self {
        case .existing(let directory):
            try Self.validatePath(directory)
            return self
        case .create(let directory, let xcode, let restore, let accepted, let macOSLicense, let builds):
            guard accepted else {
                throw HostSettingsError("Confirm that you can accept the Xcode license in the guest.")
            }
            if let directory { try Self.validatePath(directory) }
            if let restore { try Self.validatePath(restore) }
            try Self.validatePath(xcode)
            let application = URL(filePath: xcode, directoryHint: .isDirectory).standardizedFileURL.path
            guard xcodes.contains(where: { $0.applicationPath == application }) else {
                throw HostSettingsError("Choose an installed Xcode app on the runner.")
            }
            return .create(directory: directory, xcode: application, restoreImage: restore, acceptGuestXcodeLicense: accepted,
                           acceptGuestMacOSLicense: macOSLicense, iOSRuntimeBuilds: builds)
        }
    }

    private static func validatePath(_ path: String) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw HostSettingsError("Enter an absolute path on the runner.")
        }
    }
}

struct VMSetupSubmission: Sendable {
    let request: VMSetupRequest
    let coordinator: HostPairing?

    @MainActor func checkCoordinator(in settings: HostSettingsModel) throws {
        guard settings.management.coordinator == coordinator else { throw HostLinkError.rejected }
    }
}

extension InstalledXcode {
    var applicationPath: String { developerDirectory.deletingLastPathComponent().deletingLastPathComponent().path }
}

/// An image update borrows one guest slot without changing the operator's admission settings.
@MainActor @Observable final class VMImageReplacement {
    private enum Activation {
        case pending(() throws -> Void)
        case cancelled(any Error)
    }
    private enum Phase {
        case idle
        case preparing
        case waitingForSlot(Int)
        case slotFailed(Int, any Error)
        case draining(Activation)
        case abandoned
        case finished(Result<Void, any Error>)
    }
    private var phase: Phase = .idle
    private var parkedSlots: Set<Int> = []
    var isPreparing: Bool { if case .idle = phase { false } else { true } }
    var reservedSlot: Int? {
        switch phase {
        case .waitingForSlot(let number), .slotFailed(let number, _): number
        default: nil
        }
    }
    var isSwitching: Bool {
        switch phase {
        case .draining, .abandoned: true
        default: false
        }
    }
    private var activationResult: Result<Void, any Error>? {
        if case .finished(let result) = phase { result } else { nil }
    }

    func blocks(_ number: Int) -> Bool { reservedSlot == number || isSwitching }

    func begin(slot: Int? = nil) {
        phase = slot.map(Phase.waitingForSlot) ?? .preparing
    }

    func reserve(_ number: Int) { phase = .waitingForSlot(number) }

    func end() {
        // A cancelled request can finish before the old generation's other jobs do.
        phase = isSwitching ? .abandoned : .idle
    }

    func park(_ number: Int) async throws {
        parkedSlots.insert(number)
        defer { parkedSlots.remove(number) }
        try await wait { self.reservedSlot == number && !self.isSwitching }
    }

    func waitForParkedSlot(whileRequested: @escaping @MainActor () -> Bool = { true }) async throws {
        try await wait {
            if case .waitingForSlot(let number) = self.phase { whileRequested() && !self.parkedSlots.contains(number) }
            else { false }
        }
        if case .slotFailed(_, let error) = phase { throw error }
    }

    func failedToRetire(_ error: any Error) {
        if case .waitingForSlot(let number) = phase { phase = .slotFailed(number, error) }
    }

    /// The serving loop calls activate only after all old guests and their writable files are gone.
    func switchWhenDrained(_ activate: @escaping () throws -> Void) async throws {
        try Task.checkCancellation()
        let cancelled = Mutex(false)
        phase = .draining(.pending {
            // Activation runs on the serving task, so check the setup task's cancellation too.
            try cancelled.withLock { isCancelled in
                if isCancelled { throw CancellationError() }
                try activate()
            }
        })
        do {
            try await withTaskCancellationHandler {
                try await wait { self.activationResult == nil }
            } onCancel: { cancelled.withLock { $0 = true } }
        } catch {
            // Once workers start retiring, finish that generation even if setup is cancelled.
            // Otherwise a still-running worker could keep an already retired sibling offline.
            if activationResult == nil { phase = .draining(.cancelled(error)); throw error }
        }
        if let activationResult { try activationResult.get() }
    }

    func activateIfReady(prepare: () throws -> Void = {}) {
        switch phase {
        case .draining(let activation):
            let result: Result<Void, any Error>
            switch activation {
            case .pending(let operation): result = Result { try Task.checkCancellation(); try prepare(); try operation() }
            case .cancelled(let error): result = .failure(error)
            }
            phase = .finished(result)
        case .abandoned:
            phase = .idle
        default: break
        }
    }

    private func wait(while waiting: @escaping @MainActor () -> Bool) async throws {
        for await waiting in Observations(waiting) where !waiting { return }
        throw CancellationError()
    }
}

#if arch(arm64)
import Darwin
import Subprocess
import Virtualization
import XcodeRunnerHostService
import XcodeRunnerVM

@available(macOS 27, *)
extension VMSetupSubmission {
    @MainActor func withInitialGuest(in settings: HostSettingsModel, operation: VMImage.GuestOperation) async throws {
        _ = try await VMDeployment.withGuestCapacity(in: settings, number: 1, acceptsSlot: {
            try checkCoordinator(in: settings)
            return true
        }, operation: operation)
    }
}

@available(macOS 27, *)
extension VMDeployment {
    typealias GuestOperation = VMImage.GuestOperation
    typealias UsingGuest = VMImage.UsingGuest
    enum GuestCapacityOutcome: Equatable, Sendable { case performed, slotChanged }

    struct InputFileState: Equatable {
        let url: URL
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let changedSeconds: Int
        let changedNanoseconds: Int
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(_ path: String) throws {
            url = URL(filePath: path)
            var info = stat()
            guard lstat(path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            guard info.st_mode & S_IFMT == S_IFREG else { throw HostSettingsError("The verified VM input is no longer a regular file: \(path)") }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }

        func check() throws {
            guard self == (try Self(url.path)) else {
                throw HostSettingsError("A verified VM input changed: \(url.path). Prepare or verify the image again.")
            }
        }

        func remove() throws {
            let current: Self
            do { current = try Self(url.path) }
            catch let error as POSIXError where error.code == .ENOENT { return }
            guard device == current.device, inode == current.inode else {
                throw HostSettingsError("The owned VM input was replaced. Its current file has been preserved: \(url.path)")
            }
            try FileManager.default.removeItem(at: url)
        }
    }

    @MainActor private struct PreparedRestore {
        let image: VZMacOSRestoreImage
        let file: InputFileState
    }

    @MainActor struct PreparedProvisioning {
        private let files: [URL: InputFileState]

        init(directory: URL, tools: URL, runner: URL, builds: [String]) throws {
            let app = directory.appending(path: "XcodeHomeRunner.app/Contents")
            var inputs = [tools, runner, app.appending(path: "MacOS/XcodeHomeRunner"), app.appending(path: "_CodeSignature/CodeResources")]
            if !builds.isEmpty {
                let manifest = directory.appending(path: "runtimes")
                let rows = try String(contentsOf: manifest, encoding: .utf8).split(whereSeparator: \.isNewline)
                    .map { $0.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false) }
                guard rows.allSatisfy({ $0.count == 2 && !$0[1].isEmpty }), rows.count == Set(builds).count,
                      Set(rows.map { String($0[0]) }) == Set(builds) else {
                    throw HostSettingsError("The prepared iOS Simulator builds do not match the requested builds.")
                }
                inputs += [manifest] + rows.map { URL(filePath: String($0[1])).resolvingSymlinksInPath() }
            }
            files = try Dictionary(uniqueKeysWithValues: Set(inputs).map { ($0, try InputFileState($0.path)) })
        }

        func check() throws {
            for verified in files.values { try verified.check() }
        }
    }

    @MainActor struct PreparedImage {
        let deployment: VMDeployment
        let storage: VMStorage
        let image: VMImage
        private let files: [String: InputFileState]

        init(deployment: VMDeployment, storage: VMStorage, image: VMImage) throws {
            self.deployment = deployment
            self.storage = storage
            self.image = image
            files = try Self.snapshot(in: image.root)
        }

        private static func snapshot(in directory: URL) throws -> [String: InputFileState] {
            try Dictionary(uniqueKeysWithValues: VMFiles.guestSources(in: directory).map { ($0.lastPathComponent, try InputFileState($0.path)) })
        }

        func checkStorageAndDiscardGuests() throws {
            try storage.checkActive()
            guard files == (try Self.snapshot(in: image.root)) else {
                throw HostSettingsError("The candidate template changed after verification. Verify the image again.")
            }
            for slot in PublicRunnerStatus.supportedVMCounts { try image.discardInterruptedGuest(slot: slot) }
        }
    }

    private static func prepareImage(_ request: VMSetupRequest, settings: HostSettingsModel, previous: Self? = nil,
                                     currentDirectory: URL? = nil,
                                     usingGuest: UsingGuest) async throws -> PreparedImage? {
        try Task.checkCancellation()
        try settings.management.restorePairingsIfNeeded()
        guard settings.management.coordinator?.needsPairing != true else { throw HostLinkError.rejected }
        let coordinator = settings.management.coordinator?.id
        guard previous == nil || previous?.coordinator == coordinator else {
            throw HostSettingsError("The coordinator changed. Reattach the VM image to confirm the new pairing.")
        }
        let pairing = identity(for: coordinator, localID: settings.management.hostID, previous: previous)
        if case .existing(let path) = request, let currentDirectory {
            let candidate = URL(filePath: path, directoryHint: .isDirectory).resolvingSymlinksInPath()
            if try VMStorage.checkImageLocation(candidate, against: currentDirectory) == .same { return nil }
        }
        _ = try settings.pool.configurationForVMMaintenance()
        _ = try VMWorker.executable()
        let directory: URL
        let localRestore: PreparedRestore?
        switch request {
        case .existing(let path):
            localRestore = nil
            directory = URL(filePath: path, directoryHint: .isDirectory).resolvingSymlinksInPath()
        case .create(let path, _, let restore, _, let macOSLicense, _):
            if let restore {
                settings.vmSetup?.step = "Checking the macOS restore image"
                localRestore = try await restoreImage(at: URL(filePath: restore), acceptGuestMacOSLicense: macOSLicense)
            } else { localRestore = nil }
            settings.vmSetup?.step = "Checking Xcode and Swift package support"
            if path == nil { try settings.installation.storage()?.requireAvailableParent() }
            directory = try VMStorage.createImageDirectory(at: path, storage: settings.activeStorageDirectory, excluding: currentDirectory)
        }
        settings.vmSetup?.directory = directory.path
        let deployment = Self(initial: directory, repositoryID: previous?.repositoryID, coordinator: coordinator,
                              pairing: pairing, storageID: previous == nil ? nil : UUID(), retiring: previous)
        let record = storageRecord(directory, repositoryID: deployment.repositoryID, pairing: pairing, storageID: deployment.storageID, installation: settings.installation)
        let storage = try VMStorage(initial: directory, record: record)
        try storage.checkActive()
        guard storage.directory.path == directory.path, storage.pending == nil else {
            throw HostSettingsError("This image already has a storage move. Check its saved location.")
        }
        if case .create(_, let xcode, _, _, let macOSLicense, let builds) = request {
            try await createImage(storage, xcode: xcode, restore: localRestore, acceptGuestMacOSLicense: macOSLicense,
                                  builds: builds, settings: settings, usingGuest: usingGuest)
        }
        try storage.checkActive()
        _ = try VMFiles.guestSources(in: directory)
        let image = try VMImage(root: directory)
        let prepared = try PreparedImage(deployment: deployment, storage: storage, image: image)
        try await VMWorker.verify(image, usingGuest: { operation in
            settings.vmSetup?.step = "Waiting for one VM slot to verify the image"
            try await usingGuest {
                try prepared.checkStorageAndDiscardGuests()
                settings.vmSetup?.step = "Checking isolation and cache reuse in two fresh VMs"
                try await operation()
            }
        })
        try prepared.checkStorageAndDiscardGuests()
        try Task.checkCancellation()
        guard settings.management.coordinator?.id == coordinator else {
            throw HostSettingsError("The pairing changed. Check the settings and register the image again.")
        }
        return prepared
    }

    private static func save(_ prepared: PreparedImage, settings: HostSettingsModel, file: URL) throws {
        try Task.checkCancellation()
        guard settings.management.coordinator?.id == prepared.deployment.coordinator else { throw HostLinkError.rejected }
        try prepared.checkStorageAndDiscardGuests()
        try prepared.storage.pin()
        try JSONEncoder().encode(prepared.deployment).write(to: file, options: .atomic)
    }

    /// Host-only preparation runs outside this scope, so native work can use shared capacity between guest boots.
    @discardableResult
    static func withGuestCapacity(in settings: HostSettingsModel, number: Int,
                                  acceptsSlot: @escaping @MainActor () throws -> Bool = { true },
                                  memoryPressure: @MainActor () -> Int32? = VMDeployment.sampleMemoryPressure,
                                  operation: GuestOperation) async throws -> GuestCapacityOutcome {
        while true {
            try Task.checkCancellation()
            guard try acceptsSlot() else { return .slotChanged }
            if let reservation = try await settings.pool.reserveVMForMaintenance(number, whileRequested: { try await acceptsSlot() }) {
                defer { withExtendedLifetime(reservation) {} }
                try Task.checkCancellation()
                guard try acceptsSlot() else { return .slotChanged }
                if memoryPressure() != 4 {
                    try await operation()
                    return .performed
                }
            }
            guard try acceptsSlot() else { return .slotChanged }
            try await Task.sleep(for: .seconds(1))
        }
    }

    static func sampleMemoryPressure() -> Int32? {
        var sampler = RunnerMetricSampler()
        return sampler.sample().memory?.pressure
    }

    static func replacementSlotCapacity(in settings: HostSettingsModel, controls: PublicRunnerControls) throws -> Int {
        max(1, min(controls.vmCount, try settings.pool.configuration()?.vmCount ?? 0))
    }

    static func withReplacementGuest(in settings: HostSettingsModel, controls: PublicRunnerControls, coordinator: HostPairing?,
                                     memoryPressure: @MainActor () -> Int32? = VMDeployment.sampleMemoryPressure,
                                     operation: GuestOperation) async throws {
        while true {
            try Task.checkCancellation()
            guard settings.management.coordinator == coordinator, !controls.incompatibleCoordinator else { throw HostLinkError.rejected }
            let capacity = try replacementSlotCapacity(in: settings, controls: controls)
            let number = controls.slotForImageReplacement(upTo: capacity)
            controls.replacement.reserve(number)
            try await controls.replacement.waitForParkedSlot {
                settings.management.coordinator == coordinator && !controls.incompatibleCoordinator &&
                    number <= controls.replacementSlotCapacity &&
                    number == controls.slotForImageReplacement(upTo: controls.replacementSlotCapacity)
            }
            let outcome = try await withGuestCapacity(in: settings, number: number,
                                                      acceptsSlot: {
                                                          guard settings.management.coordinator == coordinator, !controls.incompatibleCoordinator else { throw HostLinkError.rejected }
                                                          let capacity = try replacementSlotCapacity(in: settings, controls: controls)
                                                          return number <= capacity && number == controls.slotForImageReplacement(upTo: capacity)
                                                      },
                                                      memoryPressure: memoryPressure, operation: operation)
            if outcome == .performed { return }
        }
    }

    static func watchForReplacement(_ settings: HostSettingsModel, deployment: Self, coordinator: HostPairing?, controls: PublicRunnerControls,
                                    activate: @escaping @MainActor (PreparedImage) -> Void) async {
        let (requests, continuation) = AsyncStream<VMSetupSubmission>.makeStream()
        var selected = deployment
        settings.vmSetupRequests = continuation
        settings.vmSetup = VMSetupStatus()
        defer { continuation.finish(); settings.vmSetupRequests = nil; settings.vmSetup = nil }
        for await submission in requests {
            do {
                try submission.checkCoordinator(in: settings)
                guard submission.coordinator == coordinator else { throw HostLinkError.rejected }
                guard let activeStorage = controls.storage else { throw HostSettingsError("VM storage is unavailable.") }
                guard activeStorage.pending == nil else { throw HostSettingsError("Finish moving VM storage first.") }
                controls.replacement.begin()
                defer { controls.replacement.end() }
                let prepared = try await prepareImage(submission.request, settings: settings, previous: selected, currentDirectory: activeStorage.directory) { operation in
                    try await withReplacementGuest(in: settings, controls: controls, coordinator: coordinator, operation: operation)
                }
                if prepared == nil { try activeStorage.checkActive() }
                if let prepared {
                    settings.vmSetup?.step = "Waiting for public jobs and VM cleanup before switching images"
                    try await controls.replacement.switchWhenDrained {
                        guard settings.management.coordinator == coordinator, !controls.incompatibleCoordinator else { throw HostLinkError.rejected }
                        try save(prepared, settings: settings, file: settings.installation.hostRoot.appending(path: "public-vm.json"))
                        activate(prepared)
                        selected = prepared.deployment
                    }
                }
                settings.vmSetup = VMSetupStatus(directory: prepared?.storage.directory.path ?? activeStorage.directory.path,
                                                notice: prepared == nil ? "This image is already attached. Verification was not repeated." : nil)
            } catch {
                if Task.isCancelled { return }
                let step = settings.vmSetup?.step ?? "VM setup"
                settings.vmSetup = VMSetupStatus(directory: settings.vmSetup?.directory, error: "\(step): \(error.localizedDescription)")
            }
        }
    }

    /// The service already owns the installation lock. Keep one consumer until it has a verified deployment to serve.
    static func waitForSetup(_ settings: HostSettingsModel, file: URL) async {
        let (requests, continuation) = AsyncStream<VMSetupSubmission>.makeStream()
        settings.vmSetupRequests = continuation
        settings.vmSetup = VMSetupStatus()
        defer {
            continuation.finish()
            settings.vmSetupRequests = nil
            settings.vmSetup = nil
        }
        for await submission in requests {
            do {
                try Task.checkCancellation()
                try settings.management.restorePairingsIfNeeded()
                try submission.checkCoordinator(in: settings)
                guard try settings.pool.configuration()?.vmCount ?? 0 == 0 else {
                    throw HostSettingsError("Turn off public VMs before registering an image.")
                }
                guard let prepared = try await prepareImage(submission.request, settings: settings, usingGuest: { operation in
                    try await submission.withInitialGuest(in: settings, operation: operation)
                }) else { continue }
                try submission.checkCoordinator(in: settings)
                guard try settings.pool.configuration()?.vmCount ?? 0 == 0 else {
                    throw HostSettingsError("The VM limit changed. Check the settings and register the image again.")
                }
                // The running service holds the same ownership lock as the offline attach command.
                try save(prepared, settings: settings, file: file)
                return
            } catch {
                if Task.isCancelled { return }
                let step = settings.vmSetup?.step ?? "VM setup"
                settings.vmSetup = VMSetupStatus(directory: settings.vmSetup?.directory, error: "\(step): \(error.localizedDescription)")
            }
        }
    }

    static func runtimeBytes(for builds: [String], developerDirectory: String?) async throws -> Int {
        guard !builds.isEmpty else { return 0 }
        let script = Bundle.main.bundleURL.appending(path: "Contents/Resources/HostSetup/provision-public-vm.sh")
        var environment: [Subprocess.Environment.Key: String] = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": URL.homeDirectory.path]
        environment["DEVELOPER_DIR"] = developerDirectory
        let result = try await Subprocess.run(
            .path("/bin/bash"), arguments: .init([script.path, "--check-runtimes"] + builds),
            environment: .custom(environment), output: .string(limit: 128), error: .string(limit: 8192)
        )
        guard result.terminationStatus.isSuccess else { throw HostSettingsError(result.standardError) }
        guard let bytes = Int(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw HostSettingsError("Could not measure the selected iOS Simulator images.")
        }
        return bytes
    }

    private static func restoreImage(at url: URL, acceptGuestMacOSLicense: Bool) async throws -> PreparedRestore {
        let file = try InputFileState(url.resolvingSymlinksInPath().path)
        let image = try await VZMacOSRestoreImage.image(from: file.url)
        try file.check()
        if image.needsSetupAssistant { try VMSetupAssistant.requireConsent(acceptGuestMacOSLicense) }
        return PreparedRestore(image: image, file: file)
    }

    @concurrent private static func stageDownload(_ source: URL, at destination: URL) async throws {
        try FileManager.default.moveItem(at: source, to: destination)
    }

    private static func createImage(_ storage: VMStorage, xcode: String, restore: PreparedRestore?, acceptGuestMacOSLicense: Bool,
                                    builds: [String], settings: HostSettingsModel,
                                    usingGuest: UsingGuest) async throws {
        let directory = storage.directory
        let preparation = directory.appending(path: "Preparation-\(UUID())")
        let tools = preparation.appending(path: "Tools.asif")
        let runner = preparation.appending(path: "ActionsRunner.tar.gz")
        let app = Bundle.main.bundleURL
        let scripts = app.appending(path: "Contents/Resources/HostSetup")
        func run(_ tool: Subprocess.Executable, _ arguments: [String]) async throws {
            try Task.checkCancellation()
            try storage.checkActive()
            // Allow the scripts to eject the tools volume and remove temporary guest credentials before service shutdown.
            var options = Subprocess.PlatformOptions()
            options.createSession = true
            options.teardownSequence = [
                .send(signal: .terminate, toProcessGroup: true, allowedDurationToNextStep: .seconds(8))
            ]
            let result = try await Subprocess.run(
                tool, arguments: .init(arguments),
                environment: .custom(["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": settings.installation.homeDirectory.path]),
                platformOptions: options, output: .discarded, error: .string(limit: 8192)
            )
            guard result.terminationStatus.isSuccess else {
                let reason = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
                throw HostSettingsError(reason.isEmpty ? "Command failed (\(result.terminationStatus))." : reason)
            }
        }
        try await run(.path("/usr/bin/codesign"), ["--verify", "--strict", "-R=anchor apple and identifier \"com.apple.dt.Xcode\"", xcode])
        try await run(.path("/usr/bin/env"), [
            "DEVELOPER_DIR=\(xcode)/Contents/Developer", "/usr/bin/xcrun", "swift", "package",
            "--package-path", scripts.appending(path: "BuildProbe").path,
            "--scratch-path", directory.appending(path: "Probe").path, "dump-package"
        ])
        if !builds.isEmpty { settings.vmSetup?.step = "Checking the selected iOS Simulator runtimes" }
        let bytes = try await runtimeBytes(for: builds, developerDirectory: "\(xcode)/Contents/Developer")
        // Prepare the large host inputs before parking any public worker.
        settings.vmSetup?.step = "Copying and verifying Xcode"
        try storage.checkActive()
        try VMStorage.createImageDirectory(preparation)
        let ownedPreparation = try VMStorage.Location(preparation)
        // The script preserves the tools disk if it cannot eject it; only own deletion after success.
        try await run(.path("/bin/bash"), [scripts.appending(path: "make-public-tools.sh").path, xcode, tools.path])
        try await VMImage.withCleanup {
            try ownedPreparation.check()
            settings.vmSetup?.step = "Downloading and verifying the Actions runner"
            try await run(.path("/bin/bash"), [scripts.appending(path: "provision-public-vm.sh").path, "--prepare-runner", runner.path])
            let hostPreparation = try VMStorage.createTemporaryDirectory()
            try await VMImage.withCleanup {
                let provisioning = hostPreparation.directory.appending(path: "Inputs")
                settings.vmSetup?.step = "Preparing the app and iOS Simulator inputs for provisioning"
                try await run(.path("/usr/bin/env"), [
                    "DEVELOPER_DIR=\(xcode)/Contents/Developer", "/bin/bash",
                    scripts.appending(path: "provision-public-vm.sh").path,
                    "--prepare-provision", provisioning.path, app.path, runner.path
                ] + builds)
                let verified = try PreparedProvisioning(directory: provisioning, tools: tools, runner: runner, builds: builds)
                @MainActor func checkInputs() throws {
                    try storage.checkActive()
                    try ownedPreparation.check()
                    try hostPreparation.check()
                    try verified.check()
                }
                @MainActor func install(_ image: PreparedRestore) async throws {
                    settings.vmSetup?.step = "Waiting for one VM slot to install macOS"
                    try await usingGuest {
                        try checkInputs()
                        try image.file.check()
                        settings.vmSetup?.step = "Installing macOS"
                        try await VMImage(root: directory).install(from: image.image, runtimeBytes: bytes)
                    }
                }
                if let restore {
                    try await install(restore)
                } else {
                    settings.vmSetup?.step = "Downloading macOS from Apple"
                    let latest = try await VZMacOSRestoreImage.latestSupported
                    let (url, response) = try await URLSession.shared.download(from: latest.url)
                    let ipsw = directory.appending(path: "Restore.ipsw")
                    var download = try InputFileState(url.path)
                    try await VMImage.withCleanup {
                        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                            throw HostSettingsError("Could not download the macOS restore image.")
                        }
                        try storage.checkActive()
                        try download.check()
                        try await stageDownload(download.url, at: ipsw)
                        download = try InputFileState(ipsw.path)
                        try storage.checkActive()
                        let image = try await restoreImage(at: ipsw, acceptGuestMacOSLicense: acceptGuestMacOSLicense)
                        try await install(image)
                    } cleanup: {
                        if download.url.path == ipsw.path { try storage.checkActive() }
                        try download.remove()
                    }
                }
                settings.vmSetup?.step = "Waiting for one VM slot to set up Xcode and the Actions runner"
                try await usingGuest {
                    try checkInputs()
                    settings.vmSetup?.step = builds.isEmpty ? "Setting up Xcode and the Actions runner in the guest"
                        : "Setting up Xcode, the Actions runner and iOS Simulator builds \(builds.joined(separator: ", "))"
                    try await run(.path("/usr/bin/env"), [
                        "DEVELOPER_DIR=\(xcode)/Contents/Developer", "/bin/bash",
                        scripts.appending(path: "provision-public-vm.sh").path,
                        "--use-prepared", provisioning.path, directory.path, tools.path, runner.path, "--accept-guest-xcode-license"
                    ] + (acceptGuestMacOSLicense ? ["--accept-guest-macos-license"] : []) + builds)
                }
            } cleanup: {
                try hostPreparation.removeDirectory()
            }
        } cleanup: {
            try storage.checkActive()
            try ownedPreparation.removeDirectory()
        }
        try Task.checkCancellation()
        try storage.checkActive()
        settings.vmSetup?.step = "Building the compiler cache"
        try await VMImage(root: directory).publishCache(usingGuest: { operation in
            settings.vmSetup?.step = "Waiting for one VM slot to build and validate the compiler cache"
            try await usingGuest {
                try storage.checkActive()
                settings.vmSetup?.step = "Building and validating the compiler cache"
                try await operation()
            }
        })
    }
}
#endif
