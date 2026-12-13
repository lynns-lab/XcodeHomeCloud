#if arch(arm64)
import CryptoKit
import Darwin
import Foundation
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

    static func storage(_ initial: URL, repositoryID: Int?, pairing: UUID, installation: HostInstallation) throws -> VMStorage {
        let key = SHA256.hash(data: Data(initial.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let mode = repositoryID.map(String.init) ?? "pool"
        let record = installation.hostRoot.appending(path: "vm-\(pairing)-\(mode)-\(key).json")
        return try VMStorage(initial: initial, record: record)
    }

    static func attach(_ initial: URL, repositoryID: Int?, adopt: Bool) async throws {
        let installation = HostInstallation()
        let file = installation.hostRoot.appending(path: "public-vm.json")
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let fd = open(installation.ownershipLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw HostSettingsError("Drain and stop the host before attaching a VM template.")
        }
        let data = try KeychainSecretStore.managingHost(hostRoot: installation.hostRoot).read()
        let record = try data.map { try JSONDecoder().decode(HostManagement.Record.self, from: $0) }
        let manager = record?.manager?.id
        if adopt && manager == nil { throw HostSettingsError("No paired VM service to adopt.") }
        let deployment = Self(initial: initial, repositoryID: repositoryID, manager: manager, pairing: manager ?? record?.hostID ?? UUID())
        let storage = try storage(initial, repositoryID: repositoryID, pairing: deployment.pairing, installation: installation)
        try storage.checkActive()
        guard storage.pending == nil else { throw HostSettingsError("Finish moving VM storage first.") }
        let image = try VMImage(root: storage.directory)
        try await VMWorker.verify(image)
        try storage.pin()
        let pool = HostExecutionPool(directory: installation.poolDirectory)
        let count = adopt ? storage.vmCount : 0
        if adopt {
            guard PublicRunnerStatus.supportedVMCounts.contains(count), count <= capacity(memory: image.memoryBytes) else {
                throw HostSettingsError("The saved VM count is unavailable on this Mac.")
            }
            try await pool.configureHosted(.init(maximumConcurrentJobs: 0, macOSJobs: 0, checkJobs: 0, vmCount: count))
        } else {
            try await pool.configureHosted(.init(vmCount: 0), defaultMaximum: HostInstallation.defaultMaximumConcurrentJobs)
        }
        try JSONEncoder().encode(deployment).write(to: file, options: .atomic)
        print("Attached \(storage.directory.path). Public VM limit: \(count).")
    }

    static func monitor(_ settings: HostSettingsModel) async {
        let installation = settings.installation
        let file = installation.hostRoot.appending(path: "public-vm.json")
        while !Task.isCancelled {
            do {
                let data: Data
                do { data = try Data(contentsOf: file) }
                catch CocoaError.fileReadNoSuchFile { return }
                let saved = try JSONDecoder().decode(Self.self, from: data)
                try settings.management.restorePairingsIfNeeded()
                let manager = settings.management.manager
                guard manager?.id == saved.manager else {
                    throw HostSettingsError("The managing Mac changed. Reattach the VM image to confirm the new pairing.")
                }
                let storage = try storage(saved.initial, repositoryID: saved.repositoryID, pairing: saved.pairing, installation: installation)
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
