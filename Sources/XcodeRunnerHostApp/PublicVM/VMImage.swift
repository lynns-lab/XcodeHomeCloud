#if arch(arm64)
import Darwin
import DiskImageKit
import Foundation
import Subprocess
import Virtualization
import XcodeRunnerHostSupport

/// A trusted template has one writer. A VM job can write only its own overlay and auxiliary storage.
@available(macOS 27, *)
@MainActor final class VMImage {
    let root: URL
    let cpuCount = min(6, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
    let memoryBytes = min(12 * 1024 * 1024 * 1024, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
    let system: URL
    let cache: URL
    private let auxiliary: URL
    private let lock: FileHandle
    private let files = FileManager.default

    init(root: URL, holding imageLock: FileHandle? = nil) throws {
        self.root = root
        system = root.appending(path: "System.asif")
        cache = root.appending(path: "Cache.asif")
        auxiliary = root.appending(path: "AuxiliaryStorage")
        lock = try imageLock ?? VMStorage.lock(root)
    }

    func install(from restore: URL) async throws {
        let image = try await VZMacOSRestoreImage.image(from: restore)
        guard let requirements = image.mostFeaturefulSupportedConfiguration else {
            throw HostSettingsError("The restore image does not support this Mac.")
        }
        guard image.operatingSystemVersion.majorVersion >= 27 else {
            throw HostSettingsError("Automatic guest setup requires a macOS 27 or later restore image.")
        }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = requirements.hardwareModel
        platform.machineIdentifier = VZMacMachineIdentifier()
        platform.auxiliaryStorage = try VZMacAuxiliaryStorage(creatingStorageAt: auxiliary, hardwareModel: requirements.hardwareModel, options: [])
        try requirements.hardwareModel.dataRepresentation.write(to: root.appending(path: "HardwareModel"), options: .withoutOverwriting)
        try platform.machineIdentifier.dataRepresentation.write(to: root.appending(path: "MachineID"), options: .withoutOverwriting)
        let disk = try DiskImage(creating: .asif(url: system, blockCount: 128 * 1024 * 1024 * 1024 / 4096, blockSize: .bytes4096))
        let machine = try makeMachine(platform: platform, disks: [disk], bootstrap: true)
        let installer = VZMacOSInstaller(virtualMachine: machine, restoringFromImageAt: restore)
        try await installer.install()
    }

    /// Only OS installation and trusted provisioning get a network adapter. Neither receives a job.
    func provision(tools: URL, password: String) async throws {
        let platform = try platform()
        let machine = try makeMachine(platform: platform, disks: [
            try DiskImage(opening: .open(url: system, mode: .readWrite)),
            try DiskImage(opening: .open(url: tools, mode: .readOnly))
        ], bootstrap: true)
        let user = VZMacGuestProvisioningOptions()
        user.username = "builder"
        user.fullName = "CI Builder"
        user.password = password
        user.logsInAutomatically = true
        user.enablesRemoteLogin = true
        let options = VZMacOSVirtualMachineStartOptions()
        try options.setGuestProvisioning(user)
        try await machine.start(options: options)
        while machine.state != .stopped {
            guard machine.state != .error else { throw HostSettingsError("The setup VM stopped unexpectedly.") }
            try await Task.sleep(for: .seconds(1))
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

    private func makeMachine(platform: VZMacPlatformConfiguration, disks: [DiskImage], bootstrap: Bool) throws -> VZVirtualMachine {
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
        if bootstrap {
            let net = VZVirtioNetworkDeviceConfiguration()
            net.macAddress = .randomLocallyAdministered()
            net.attachment = VZNATNetworkDeviceAttachment()
            configuration.networkDevices = [net]
            try net.macAddress.string.write(to: root.appending(path: "BootstrapMAC"), atomically: true, encoding: .utf8)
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

    func publishCache() async throws {
        let staged = root.appending(path: "Pending-\(UUID()).asif")
        let mount = root.appending(path: "Empty-\(UUID())")
        do {
            // Only the blank volume is mounted by the host. Jobs can never modify it.
            try await Self.diskutil(["image", "create", "blank", "--format", "ASIF", "--size", "16G", "--volumeName", "XHRBuildSeed", staged.path])
            try await Task { try await Self.diskutil(["image", "attach", "--nobrowse", "--mountPoint", mount.path, staged.path]) }.value
            let cas = mount.appending(path: "CAS")
            try await Self.withCleanup {
                try files.createDirectory(at: cas, withIntermediateDirectories: false)
                // The enclosing disk is private. The builder's UID can differ from the host user's.
                try files.setAttributes([.posixPermissions: 0o777], ofItemAtPath: cas.path)
            } cleanup: {
                try await Self.diskutil(["eject", mount.path])
            }
            try Task.checkCancellation()
            try await withGuest(cacheSource: .building(staged)) { wire, _ in
                try await wire.send(VMTask.sealCache)
                _ = try await wire.result()
            }
            try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: staged.path)
            // Verify reuse through a new overlay before replacing a known working cache.
            try await withGuest(cacheSource: .validating(staged)) { _, _ in }
            try Task.checkCancellation()
            guard rename(staged.path, cache.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        } catch {
            guard !files.fileExists(atPath: mount.path) else {
                throw HostSettingsError("\(error.localizedDescription) Eject \(mount.path) before removing \(staged.path).")
            }
            guard files.fileExists(atPath: staged.path) else { throw error }
            try cleanup(staged, after: error)
        }
    }

    func verify() async throws {
        for task in [VMTask.writeMarkers, .checkIsolation] {
            try await withGuest { wire, listener in
                guard let ready = listener.guest?.preflight, ready.hits > 0 else { throw HostSettingsError("Xcode did not reuse the trusted cache.") }
                try await listener.pauseWhileWaiting()
                try await listener.resumeForJob()
                try await wire.send(task)
                let usage = try await wire.result()
                print("\(task) passed with \(usage.summary) cache hits.")
            }
        }
        print("Verified two fresh guests with no shared directories, default routes or inherited markers.")
    }

    private func cleanup(_ directory: URL, after failure: any Error) throws -> Never {
        do { try files.removeItem(at: directory) }
        catch { throw HostSettingsError("\(failure.localizedDescription) Cleanup of \(directory.path) failed: \(error.localizedDescription)") }
        throw failure
    }

    enum CacheSource {
        case building(URL), validating(URL), published
    }

    func discardInterruptedGuest(slot: Int) throws {
        let current = root.appending(path: PublicVMSlot.directoryName(slot))
        // Clean up an interrupted run only inside an initialized, locked image directory.
        guard files.fileExists(atPath: root.appending(path: "HardwareModel").path),
              files.fileExists(atPath: system.path) else { throw HostSettingsError("Missing macOS template.") }
        try VMStorage.discardGuest(at: current)
    }

    func withGuest(
        slot: Int = 1, cacheSource: CacheSource = .published,
        perform: @MainActor (VMWire, VMListener) async throws -> Void
    ) async throws {
        let current = root.appending(path: PublicVMSlot.directoryName(slot))
        try discardInterruptedGuest(slot: slot)
        try files.createDirectory(at: current, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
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
            let machine = try makeMachine(platform: platform(guestDirectory: current), disks: [systemDisk, cacheDisk], bootstrap: false)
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
            } catch {
                do { if machine.canStop { try await machine.stop() } }
                catch let stop { throw HostSettingsError("\(error.localizedDescription) Failed to stop guest: \(stop.localizedDescription)") }
                throw error
            }
            if machine.canStop { try await machine.stop() }
        } catch { try cleanup(current, after: error) }
        try files.removeItem(at: current)
    }

    private func overlay(_ base: URL, in current: URL) throws -> DiskImage {
        let disk = try DiskImage(opening: .open(url: base, mode: .readOnly))
        return try disk.appending(.asifLayer(url: current.appending(path: base.lastPathComponent), type: .overlay))
    }
}

extension VMWire {
    func result() async throws -> CompilationCacheUsage {
        let report = try await receive(VMReport.self, timeout: .seconds(600))
        if let error = report.error { throw HostSettingsError(error) }
        guard let usage = report.usage else { throw HostSettingsError("Missing guest test results.") }
        return usage
    }
}
#endif
