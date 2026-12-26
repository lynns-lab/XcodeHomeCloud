#if arch(arm64)
import Darwin
import DiskImageKit
import Foundation
import Subprocess
import Virtualization
import XcodeRunnerHostProtocol

extension VZMacOSRestoreImage {
    package var needsSetupAssistant: Bool { operatingSystemVersion.majorVersion == 26 }
}

/// A trusted template has one writer. A VM job can write only its own overlay and auxiliary storage.
@available(macOS 27, *)
@MainActor package final class VMImage {
    package typealias GuestOperation = @MainActor () async throws -> Void
    package typealias UsingGuest = @MainActor (@escaping GuestOperation) async throws -> Void
    package let root: URL
    package let cpuCount = min(6, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
    package let memoryBytes = min(12 * 1024 * 1024 * 1024, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
    package let system: URL
    package let cache: URL
    private let auxiliary: URL
    private let imageLock: FileHandle
    private let files = FileManager.default

    package init(root: URL, holding imageLock: FileHandle? = nil) throws {
        let root = root.resolvingSymlinksInPath()
        self.root = root
        system = root.appending(path: "System.asif")
        cache = root.appending(path: "Cache.asif")
        auxiliary = root.appending(path: "AuxiliaryStorage")
        self.imageLock = try imageLock ?? VMFiles.lock(root)
    }

    package static func withCleanup<Value>(
        _ body: @MainActor () async throws -> Value, cleanup: @escaping @MainActor () async throws -> Void
    ) async throws -> Value {
        let result: Result<Value, any Error>
        do { result = .success(try await body()) }
        catch { result = .failure(error) }
        do { try await Task { try await cleanup() }.value }
        catch {
            guard case .failure(let failure) = result else { throw error }
            throw HostSettingsError("\(failure.localizedDescription) Cleanup failed: \(error.localizedDescription)")
        }
        return try result.get()
    }

    package func install(from image: VZMacOSRestoreImage, runtimeBytes: Int) async throws {
        guard let requirements = image.mostFeaturefulSupportedConfiguration else {
            throw HostSettingsError("The restore image does not support this Mac.")
        }
        guard image.operatingSystemVersion.majorVersion >= 26 else {
            throw HostSettingsError("The guest runner requires macOS 26 or later.")
        }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = requirements.hardwareModel
        platform.machineIdentifier = VZMacMachineIdentifier()
        platform.auxiliaryStorage = try VZMacAuxiliaryStorage(creatingStorageAt: auxiliary, hardwareModel: requirements.hardwareModel, options: [])
        try requirements.hardwareModel.dataRepresentation.write(to: root.appending(path: "HardwareModel"), options: .withoutOverwriting)
        try platform.machineIdentifier.dataRepresentation.write(to: root.appending(path: "MachineID"), options: .withoutOverwriting)
        // Keep the space for builds independent of the selected runtimes. ASIF allocates blocks on write.
        let gibibyte = 1024 * 1024 * 1024
        let blocks = (128 + (runtimeBytes + gibibyte - 1) / gibibyte) * (gibibyte / 4096)
        let disk = try DiskImage(creating: .asif(url: system, blockCount: blocks, blockSize: .bytes4096))
        let machine = try makeMachine(platform: platform, disks: [disk], bootstrapMAC: .randomLocallyAdministered())
        let installer = VZMacOSInstaller(virtualMachine: machine, restoringFromImageAt: image.url)
        try await installer.install()
        // Installation and first boot run in separate processes. Older templates all use native provisioning.
        if image.needsSetupAssistant {
            try Data().write(to: root.appending(path: "SetupAssistant"), options: .withoutOverwriting)
        }
    }

    /// Only OS installation and trusted provisioning get a network adapter. Neither receives a job.
    package func provision(
        tools: URL, password: String, runSetupAssistant: @MainActor (VZVirtualMachine) async throws -> Void
    ) async throws {
        let platform = try platform()
        let mac = VZMACAddress.randomLocallyAdministered()
        let machine = try makeMachine(platform: platform, disks: [
            try DiskImage(opening: .open(url: system, mode: .readWrite)),
            try DiskImage(opening: .open(url: tools, mode: .readOnly))
        ], bootstrapMAC: mac)
        do {
            if files.fileExists(atPath: root.appending(path: "SetupAssistant").path) {
                try await runSetupAssistant(machine)
            } else {
                let user = VZMacGuestProvisioningOptions()
                user.username = "builder"
                user.fullName = "CI Builder"
                user.password = password
                user.logsInAutomatically = true
                user.enablesRemoteLogin = true
                let options = VZMacOSVirtualMachineStartOptions()
                try options.setGuestProvisioning(user)
                try await machine.start(options: options)
            }
            // Hand the VM to the SSH installer only after the console has finished using the guest.
            try mac.string.write(to: root.appending(path: "BootstrapMAC"), atomically: true, encoding: .utf8)
            while machine.state != .stopped {
                guard machine.state != .error else { throw HostSettingsError("The setup VM stopped unexpectedly.") }
                try await Task.sleep(for: .seconds(1))
            }
        } catch {
            do { if machine.canStop { try await machine.stop() } }
            catch let stop { throw HostSettingsError("\(error.localizedDescription) Failed to stop guest: \(stop.localizedDescription)") }
            throw error
        }
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: system.path)
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: auxiliary.path)
    }

    private func platform(guestDirectory: URL? = nil) throws -> VZMacPlatformConfiguration {
        guard let model = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: root.appending(path: "HardwareModel"))),
              model.isSupported else { throw HostSettingsError("The VM hardware model is unavailable on this Mac.") }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = model
        if let guestDirectory {
            let copy = guestDirectory.appending(path: "AuxiliaryStorage")
            try files.copyItem(at: auxiliary, to: copy)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: copy)
            platform.machineIdentifier = VZMacMachineIdentifier()
        } else {
            guard let id = VZMacMachineIdentifier(dataRepresentation: try Data(contentsOf: root.appending(path: "MachineID"))) else {
                throw HostSettingsError("Missing VM install identity.")
            }
            platform.machineIdentifier = id
            platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: auxiliary)
        }
        return platform
    }

    private func makeMachine(platform: VZMacPlatformConfiguration, disks: [DiskImage], bootstrapMAC: VZMACAddress? = nil) throws -> VZVirtualMachine {
        let configuration = VZVirtualMachineConfiguration()
        configuration.platform = platform
        configuration.bootLoader = VZMacOSBootLoader()
        configuration.cpuCount = cpuCount
        configuration.memorySize = memoryBytes
        let gpu = VZMacGraphicsDeviceConfiguration()
        gpu.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: 1600, heightInPixels: 1000, pixelsPerInch: 110)]
        configuration.graphicsDevices = [gpu]
        configuration.keyboards = [VZMacKeyboardConfiguration()]
        configuration.pointingDevices = [VZMacTrackpadConfiguration()]
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        configuration.storageDevices = try disks.map {
            VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(diskImage: $0))
        }
        if let bootstrapMAC {
            let net = VZVirtioNetworkDeviceConfiguration()
            net.macAddress = bootstrapMAC
            net.attachment = VZNATNetworkDeviceAttachment()
            configuration.networkDevices = [net]
        } else {
            configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        }
        try configuration.validate()
        return VZVirtualMachine(configuration: configuration)
    }

    private static func diskutil(_ arguments: [String]) async throws {
        let result = try await Subprocess.run(
            .path("/usr/sbin/diskutil"), arguments: .init(arguments), output: .discarded, error: .string(limit: 8192)
        )
        guard result.terminationStatus.isSuccess else {
            throw HostSettingsError("Could not prepare the compiler cache volume. \(result.standardError)")
        }
    }

    package func publishCache(cleanedUp: @escaping @MainActor (Result<Void, any Error>) -> Void = { _ in },
                              usingGuest: UsingGuest = { operation in try await operation() }) async throws {
        let staged = root.appending(path: "Pending-\(UUID()).asif")
        let mount = root.appending(path: "Empty-\(UUID())")
        let owner = try VMFiles.GuestFolder(root)
        var stagedFile: VMFiles.InputFileState?
        @MainActor func checkStaging() throws {
            try owner.check(root)
            try stagedFile?.checkIdentity()
        }
        do {
            // Only the blank volume is mounted by the physical Mac. Jobs can never modify it.
            try await Self.diskutil(["image", "create", "blank", "--format", "ASIF", "--size", "16G", "--volumeName", "XHRBuildSeed", staged.path])
            try owner.check(root)
            stagedFile = try VMFiles.InputFileState(staged.path)
            try await Task { try await Self.diskutil(["image", "attach", "--nobrowse", "--mountPoint", mount.path, staged.path]) }.value
            let cas = mount.appending(path: "CAS")
            try await Self.withCleanup {
                try Data().write(to: mount.appending(path: ".metadata_never_index"))
                try files.createDirectory(at: cas, withIntermediateDirectories: false)
                // The enclosing disk is private. The builder's UID can differ from the physical Mac user's.
                try files.setAttributes([.posixPermissions: 0o777], ofItemAtPath: cas.path)
            } cleanup: {
                try await Self.diskutil(["eject", mount.path])
            }
            try Task.checkCancellation()
            try await usingGuest {
                try checkStaging()
                try await self.withGuest(cacheSource: .building(staged), cleanedUp: cleanedUp) { wire, _ in
                    try await wire.send(VMTask.sealCache)
                    _ = try await wire.result()
                }
            }
            try checkStaging()
            try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: staged.path)
            // Verify reuse through a new overlay before replacing a known working cache.
            try await usingGuest {
                try checkStaging()
                try await self.withGuest(cacheSource: .validating(staged), cleanedUp: cleanedUp) { _, _ in }
            }
            try Task.checkCancellation()
            try checkStaging()
            guard rename(staged.path, cache.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        } catch {
            guard !files.fileExists(atPath: mount.path) else {
                throw HostSettingsError("\(error.localizedDescription) Eject \(mount.path) before removing \(staged.path).")
            }
            do {
                try owner.check(root)
                if let stagedFile { try stagedFile.remove() }
                else if files.fileExists(atPath: staged.path) {
                    throw HostSettingsError("The partial cache disk has been preserved: \(staged.path)")
                }
            } catch let cleanup {
                throw HostSettingsError("\(error.localizedDescription) Cleanup failed: \(cleanup.localizedDescription)")
            }
            throw error
        }
    }

    private func cleanup(_ directory: URL, after failure: any Error) throws -> Never {
        do { try files.removeItem(at: directory) }
        catch {
            throw HostSettingsError("\(failure.localizedDescription) Cleanup of \(directory.path) failed: \(error.localizedDescription)")
        }
        throw failure
    }

    enum CacheSource {
        case building(URL), validating(URL), published
    }

    package func discardInterruptedGuest(slot: Int, cleanedUp: (Result<Void, any Error>) -> Void = { _ in }) throws {
        let current = root.appending(path: VMGuestInfo.directoryName(slot))
        // Clean up an interrupted run only inside an initialized, locked image directory.
        guard files.fileExists(atPath: root.appending(path: "HardwareModel").path),
              files.fileExists(atPath: system.path) else { throw HostSettingsError("Missing macOS template.") }
        do { try VMFiles.discardGuest(at: current) }
        catch { cleanedUp(.failure(error)); throw error }
        cleanedUp(.success(()))
    }

    func withGuest(
        slot: Int = 1, cacheSource: CacheSource = .published,
        cleanedUp: @escaping @MainActor (Result<Void, any Error>) -> Void = { _ in },
        perform: @MainActor (VMWire, VMListener) async throws -> Void
    ) async throws {
        let current = root.appending(path: VMGuestInfo.directoryName(slot))
        try discardInterruptedGuest(slot: slot, cleanedUp: cleanedUp)
        try files.createDirectory(at: current, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var stopFailure: (any Error)?
        do {
            let systemDisk = try overlay(system, in: current)
            let cacheDisk: DiskImage
            let allowsHTTPS: Bool
            switch cacheSource {
            case .building(let staged):
                cacheDisk = try DiskImage(opening: .open(url: staged, mode: .readWrite))
                allowsHTTPS = false
            case .validating(let staged):
                cacheDisk = try overlay(staged, in: current)
                allowsHTTPS = false
            case .published:
                cacheDisk = try overlay(cache, in: current)
                allowsHTTPS = true
            }
            let machine = try makeMachine(platform: platform(guestDirectory: current), disks: [systemDisk, cacheDisk])
            let listener = VMListener()
            try await machine.start()
            do {
                guard let device = machine.socketDevices.first as? VZVirtioSocketDevice else {
                    throw HostSettingsError("The VM is missing its control device.")
                }
                listener.attach(to: device, allowsHTTPS: allowsHTTPS)
                let wire = try await listener.ready(on: machine)
                if case .validating = cacheSource {
                    guard let ready = listener.guest?.preflight, ready.hits > 0 else {
                        throw HostSettingsError("Xcode did not reuse the trusted cache.")
                    }
                }
                try await perform(wire, listener)
                await listener.stopClockUpdates()
            } catch {
                await listener.stopClockUpdates()
                do { if machine.canStop { try await machine.stop() } }
                catch let stop {
                    let failure = HostSettingsError("\(error.localizedDescription) Failed to stop guest: \(stop.localizedDescription)")
                    stopFailure = failure
                    throw failure
                }
                throw error
            }
            do { if machine.canStop { try await machine.stop() } }
            catch { stopFailure = error; throw error }
        } catch {
            do { try files.removeItem(at: current) }
            catch let cleanup {
                let failure = HostSettingsError("\(error.localizedDescription) Cleanup of \(current.path) failed: \(cleanup.localizedDescription)")
                cleanedUp(.failure(failure))
                throw failure
            }
            if let stopFailure { cleanedUp(.failure(stopFailure)) }
            else { cleanedUp(.success(())) }
            throw error
        }
        do { try files.removeItem(at: current) }
        catch { cleanedUp(.failure(error)); throw error }
        cleanedUp(.success(()))
    }

    private func overlay(_ base: URL, in current: URL) throws -> DiskImage {
        let disk = try DiskImage(opening: .open(url: base, mode: .readOnly))
        return try disk.appending(.asifLayer(url: current.appending(path: base.lastPathComponent), type: .overlay))
    }
}

extension VMWire {
    package func result(simulatorCount: Int = 0) async throws -> CompilationCacheUsage {
        let report = try await receive(VMReport.self, timeout: .seconds(600 * (1 + simulatorCount)))
        if let error = report.error { throw HostSettingsError(error) }
        guard let usage = report.usage else { throw HostSettingsError("Missing guest test results.") }
        return usage
    }
}
#endif
