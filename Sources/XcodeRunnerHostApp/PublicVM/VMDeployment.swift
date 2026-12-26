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

/// Each image generation keeps its storage identity even when a retired path is reused.
@available(macOS 27, *)
@MainActor struct VMDeployment: Codable {
    private enum CodingKeys: String, CodingKey {
        case initial, repositoryID, pairing, storageID
        case coordinator = "manager"
    }
    let initial: URL
    let repositoryID: Int?
    let coordinator: UUID?
    let pairing: UUID
    let storageID: UUID?

    init(initial: URL, repositoryID: Int?, coordinator: UUID?, pairing: UUID, storageID: UUID? = nil) {
        self.initial = initial
        self.repositoryID = repositoryID
        self.coordinator = coordinator
        self.pairing = pairing
        self.storageID = storageID
    }

    static func load(in installation: HostInstallation) throws -> Self? {
        do {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: installation.hostRoot.appending(path: "public-vm.json")))
        } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    static func capacity(memory: UInt64) -> Int {
        guard memory > 0 else { return 0 }
        return Int(min(2, ProcessInfo.processInfo.physicalMemory / memory))
    }

    static func storageRecord(_ initial: URL, repositoryID: Int?, pairing: UUID, storageID: UUID? = nil, installation: HostInstallation) -> URL {
        let key = storageID?.uuidString ?? SHA256.hash(data: Data(initial.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let mode = repositoryID.map(String.init) ?? "pool"
        return installation.hostRoot.appending(path: "vm-\(pairing)-\(mode)-\(key).json")
    }

    static func identity(for coordinator: UUID?, localID: UUID?, previous: Self?) -> UUID {
        if let coordinator { return coordinator }
        if let previous, previous.coordinator == nil { return previous.pairing }
        return localID ?? UUID()
    }

    static func attach(_ initial: URL, repositoryID: Int?) async throws {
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
        guard record?.coordinator?.needsPairing != true else { throw HostLinkError.rejected }
        let coordinator = record?.coordinator?.id
        let pool = HostExecutionPool(directory: installation.poolDirectory)
        let previous = try load(in: installation)
        let pairing = identity(for: coordinator, localID: record?.hostID, previous: previous)
        let reattaching = previous?.initial.path == initial.path && previous?.repositoryID == repositoryID &&
            previous?.pairing == pairing
        let deployment = Self(initial: initial, repositoryID: repositoryID, coordinator: coordinator,
                              pairing: pairing, storageID: reattaching ? previous?.storageID : UUID())
        let path = storageRecord(initial, repositoryID: repositoryID, pairing: deployment.pairing, storageID: deployment.storageID, installation: installation)
        let storage = try VMStorage(initial: reattaching ? nil : initial, record: path)
        try storage.checkActive()
        guard storage.pending == nil else { throw HostSettingsError("Finish moving VM storage first.") }
        let image = try VMImage(root: storage.directory)
        try await VMWorker.verify(image)
        try storage.pin()
        do {
            try await pool.configureHosted(.init(vmCount: 0), defaultMaximum: HostInstallation.defaultMaximumConcurrentJobs)
        } catch let failure as HostExecutionPool.ConfigurationCleanupFailure {
            FileHandle.standardError.write(Data("Limits saved. Simulator cleanup needs attention: \(failure.localizedDescription)\n".utf8))
        }
        try JSONEncoder().encode(deployment).write(to: file, options: .atomic)
        print("Attached \(storage.directory.path). Public VM limit: 0.")
    }

    static func monitor(_ settings: HostSettingsModel) async {
        let installation = settings.installation
        let file = installation.hostRoot.appending(path: "public-vm.json")
        while !Task.isCancelled {
            do {
                guard let saved = try load(in: installation) else {
                    await waitForSetup(settings, file: file)
                    continue
                }
                try settings.management.restorePairingsIfNeeded()
                let coordinator = settings.management.coordinator
                guard coordinator?.id == saved.coordinator else {
                    throw HostSettingsError("The coordinator changed. Reattach the VM image to confirm the new pairing.")
                }
                let path = storageRecord(saved.initial, repositoryID: saved.repositoryID, pairing: saved.pairing, storageID: saved.storageID, installation: installation)
                let storage = try VMStorage(record: path)
                try await VMImage.serve(storage: storage, repositoryID: saved.repositoryID, coordinator: coordinator,
                                        pairing: saved.pairing, settings: settings, deployment: saved)
            } catch {
                if Task.isCancelled { return }
                settings.vmError = error.localizedDescription
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }
}
#endif
