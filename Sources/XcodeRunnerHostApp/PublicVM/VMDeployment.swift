#if arch(arm64)
import CryptoKit
import Darwin
import Foundation
import SecretsManagerKit
import XcodeRunnerHostProtocol
import XcodeRunnerHostService
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM

/// The pairing and original image locate an existing, possibly moved, VM storage record.
@available(macOS 27, *)
@MainActor struct VMDeployment: Codable {
    let initial: URL
    let repositoryID: Int?
    let manager: UUID?
    let pairing: UUID

    static func capacity(memory: UInt64) -> Int {
        guard memory > 0 else { return 0 }
        return Int(min(2, ProcessInfo.processInfo.physicalMemory / memory))
    }

    static func storageRecord(_ initial: URL, repositoryID: Int?, pairing: UUID, installation: HostInstallation) -> URL {
        let key = SHA256.hash(data: Data(initial.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let mode = repositoryID.map(String.init) ?? "pool"
        return installation.hostRoot.appending(path: "vm-\(pairing)-\(mode)-\(key).json")
    }

    struct LegacyService: Decodable {
        let programArguments: [String]
        enum CodingKeys: String, CodingKey { case programArguments = "ProgramArguments" }

        func matches(_ initial: URL, repositoryID: Int?) -> Bool {
            guard Array(programArguments.dropFirst().prefix(3)) == ["host", "vm", "serve"] else { return false }
            // Parse the same argument syntax as the old service, including --option=value.
            guard let command = try? VMCommand.Serve.parse(Array(programArguments.dropFirst(4))) else { return false }
            return initial.path == URL(filePath: command.options.image, directoryHint: .isDirectory).path &&
                command.repositoryID == repositoryID && command.selectedRepositories == (repositoryID == nil)
        }
    }

    static func identity(for manager: UUID?, localID: UUID?, previous: Self?) -> UUID {
        if let manager { return manager }
        if let previous, previous.manager == nil { return previous.pairing }
        return localID ?? UUID()
    }

    static func attach(_ initial: URL, repositoryID: Int?, adopt: Bool) async throws {
        let installation = HostInstallation()
        let file = installation.hostRoot.appending(path: "public-vm.json")
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let fd = open(installation.ownershipLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw HostSettingsError("Drain and stop the service before attaching a VM template.")
        }
        let data = try KeychainSecretStore.managingHost(hostRoot: installation.hostRoot).read()
        let record = try data.map { try JSONDecoder().decode(HostManagement.Record.self, from: $0) }
        guard record?.manager?.needsPairing != true else { throw HostLinkError.rejected }
        let manager = record?.manager?.id
        let pool = HostExecutionPool(directory: installation.poolDirectory)
        if adopt {
            let plist = installation.homeDirectory.appending(path: "Library/LaunchAgents/lynnpd.xcodehomerunner.public-vm.plist")
            let service = try PropertyListDecoder().decode(LegacyService.self, from: Data(contentsOf: plist))
            guard manager != nil, service.matches(initial, repositoryID: repositoryID),
                  try pool.configuration()?.vmCount ?? 0 == 0 else {
                throw HostSettingsError("Use the original dedicated agent’s image and repository options on a paired runner with public VMs off.")
            }
        }
        let previous: Self?
        do { previous = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { previous = nil }
        let deployment = Self(initial: initial, repositoryID: repositoryID, manager: manager,
                              pairing: identity(for: manager, localID: record?.hostID, previous: previous))
        let path = storageRecord(initial, repositoryID: repositoryID, pairing: deployment.pairing, installation: installation)
        let reattaching = previous?.initial.path == initial.path && previous?.repositoryID == repositoryID &&
            previous?.pairing == deployment.pairing
        let storage = try VMStorage(initial: reattaching ? nil : initial, record: path)
        try storage.checkActive()
        guard storage.pending == nil else { throw HostSettingsError("Finish moving VM storage first.") }
        let image = try VMImage(root: storage.directory)
        try await VMWorker.verify(image)
        try storage.pin()
        let count = adopt ? storage.vmCount : 0
        guard !adopt || PublicRunnerStatus.supportedVMCounts.contains(count) && count <= capacity(memory: image.memoryBytes) else {
            throw HostSettingsError("The saved VM count is unavailable on this Mac.")
        }
        func commit(_ update: HostExecutionPool.ConfigurationUpdate) async throws {
            do { try await pool.configureHosted(update, defaultMaximum: HostInstallation.defaultMaximumConcurrentJobs) }
            catch let failure as HostExecutionPool.ConfigurationCleanupFailure {
                FileHandle.standardError.write(Data("Limits saved. Simulator cleanup needs attention: \(failure.localizedDescription)\n".utf8))
            }
        }
        if !adopt { try await commit(.init(vmCount: 0)) }
        // Publish the verified identity while VM admission is off. The pool write is the only enable step.
        try JSONEncoder().encode(deployment).write(to: file, options: .atomic)
        if adopt {
            try await commit(.init(maximumConcurrentJobs: 0, macOSJobs: 0, checkJobs: 0, vmCount: count, shareSimulatorSlots: false))
        }
        print("Attached \(storage.directory.path). Public VM limit: \(count).")
    }

    static func monitor(_ settings: HostSettingsModel) async {
        let installation = settings.installation
        let file = installation.hostRoot.appending(path: "public-vm.json")
        while !Task.isCancelled {
            do {
                let data: Data
                do { data = try Data(contentsOf: file) }
                catch CocoaError.fileReadNoSuchFile {
                    await waitForSetup(settings, file: file)
                    continue
                }
                let saved = try JSONDecoder().decode(Self.self, from: data)
                try settings.management.restorePairingsIfNeeded()
                let manager = settings.management.manager
                guard manager?.id == saved.manager else {
                    throw HostSettingsError("The manager changed. Reattach the VM image to confirm the new pairing.")
                }
                let path = storageRecord(saved.initial, repositoryID: saved.repositoryID, pairing: saved.pairing, installation: installation)
                let storage = try VMStorage(record: path)
                try await VMImage.serve(storage: storage, repositoryID: saved.repositoryID, manager: manager,
                                        pairing: saved.pairing, settings: settings)
            } catch {
                if Task.isCancelled { return }
                settings.vmError = error.localizedDescription
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }
}
#endif
