import Darwin
import Foundation
import Observation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// The service command identifies the installation. The selected disks can move independently of it.
@MainActor @Observable
final class VMStorage {
    struct Location: Codable, Equatable, Sendable {
        let directory: URL
        let volume: String
        let inode: UInt64?

        init(_ url: URL, new: Bool = false) throws {
            directory = new ? url.standardizedFileURL : url.standardizedFileURL.resolvingSymlinksInPath()
            let existing = new ? directory.deletingLastPathComponent() : directory
            do { volume = try HostInstallation.Storage.protectedVolume(containing: existing) }
            catch let error as HostInstallation.ConfigurationError { throw HostSettingsError(error.localizedDescription) }
            if new { inode = nil }
            else {
                var identity = stat()
                guard lstat(directory.path, &identity) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                inode = identity.st_ino
            }
        }

        func check(new: Bool = false) throws {
            let current = try Self(directory, new: new)
            guard current.volume == volume, inode == nil || current.inode == inode else {
                throw HostSettingsError("The selected folder or volume for \(directory.path) is no longer mounted.")
            }
        }

        func removeDirectory() throws {
            try check()
            try FileManager.default.removeItem(at: directory)
        }
    }

    private struct Selection: Codable {
        var active: Location
        var pending: Location?
        var failure: String?
        var copyInode: UInt64?
        var vmCount: Int?
    }

    private let file: URL
    private var selection: Selection
    var vmCount: Int { selection.vmCount ?? 1 }
    func setVMCount(_ count: Int) throws {
        guard PublicRunnerStatus.supportedVMCounts.contains(count) else {
            throw HostSettingsError("Choose one or two VMs.")
        }
        var next = selection
        next.vmCount = count
        try save(next)
    }

    var directory: URL { selection.active.directory }
    var pending: URL? { selection.pending?.directory }
    private(set) var isCopying = false
    private(set) var saveFailure: String?

    init(initial: URL? = nil, record: URL) throws {
        file = record
        do {
            selection = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: record))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard let initial else { throw error }
            selection = try Selection(active: Location(initial))
            // Only a saved setting pins the initial image across service launches.
        }
    }

    func status(volumes: [RunnerVolume]?) -> PublicRunnerStatus.Storage {
        .init(directory: directory, pending: pending, volumes: volumes, copying: isCopying, error: saveFailure ?? selection.failure)
    }

    func pin() throws { try selection.active.check(); try save(selection) }

    func checkActive() throws { try selection.active.check() }

    private static func newDirectory(_ url: URL) -> URL {
        let requested = url.standardizedFileURL
        let parent = requested.deletingLastPathComponent().resolvingSymlinksInPath()
        return parent.appending(component: requested.lastPathComponent, directoryHint: .isDirectory)
    }

    static func createImageDirectory(at path: String?, storage: URL?, excluding active: URL? = nil) throws -> URL {
        if let path { return try createImageDirectory(URL(filePath: path, directoryHint: .isDirectory), excluding: active) }
        guard let storage else { throw HostSettingsError("Wait for runner storage or choose an image folder.") }
        return try createImageDirectory(storage.appending(path: "PublicVM-\(UUID()).noindex"), excluding: active)
    }

    @discardableResult
    static func createImageDirectory(_ url: URL, excluding active: URL? = nil) throws -> URL {
        let destination = try Location(newDirectory(url), new: true)
        if let active {
            var relationship: FileManager.URLRelationship = .other
            try FileManager.default.getRelationship(&relationship, ofDirectoryAt: active,
                                                    toItemAt: destination.directory.deletingLastPathComponent())
            guard relationship == .other else { throw overlappingImages() }
        }
        guard mkdir(destination.directory.path, 0o700) == 0 else {
            if errno == EEXIST { throw HostSettingsError("Choose a new folder. The runner keeps existing files intact.") }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return destination.directory
    }

    // Images own their trees, including disposable guests and eventual removal after retirement.
    static func existingImageDirectory(at path: String, replacing active: URL?) throws -> URL? {
        let directory = URL(filePath: path, directoryHint: .isDirectory).resolvingSymlinksInPath()
        if let active, try checkImageLocation(directory, against: active) == .same { return nil }
        return directory
    }

    static func checkImageLocation(_ directory: URL, against active: URL) throws -> FileManager.URLRelationship {
        var relationship: FileManager.URLRelationship = .other
        try FileManager.default.getRelationship(&relationship, ofDirectoryAt: active, toItemAt: directory)
        if relationship == .same { return .same }
        guard relationship == .other else { throw overlappingImages() }
        try FileManager.default.getRelationship(&relationship, ofDirectoryAt: directory, toItemAt: active)
        guard relationship == .other else { throw overlappingImages() }
        return .other
    }

    private static func overlappingImages() -> HostSettingsError {
        HostSettingsError("Choose an image folder that does not contain, or lie inside, the active image.")
    }

    static func createTemporaryDirectory() throws -> Location {
        let directory = URL.temporaryDirectory.appending(path: "XHRProvision-\(UUID()).noindex")
        return try Location(createImageDirectory(directory))
    }

    func request(_ path: String) throws {
        guard pending == nil else { throw HostSettingsError("A VM storage change is already in progress.") }
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw HostSettingsError("Enter an absolute folder path on the runner.") }
        let requested = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
        guard requested.path != directory.path else { return }
        let url = Self.newDirectory(requested)
        let destination = try Location(url, new: true)
        try checkDestination(destination)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw HostSettingsError("Choose a new folder. The runner keeps existing files intact.")
        }
        try save(Selection(active: selection.active, pending: destination, vmCount: selection.vmCount))
    }

    private func checkDestination(_ destination: Location) throws {
        guard destination.volume == selection.active.volume else { return }
        var relationship: FileManager.URLRelationship = .other
        try FileManager.default.getRelationship(&relationship, ofDirectoryAt: directory.resolvingSymlinksInPath(),
                                                toItemAt: destination.directory.deletingLastPathComponent().resolvingSymlinksInPath())
        guard relationship == .other else { throw HostSettingsError("Choose a folder outside the active VM folder.") }
    }

    private func save(_ next: Selection) throws {
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        selection = next
        saveFailure = nil
    }

    /// Called once every listener has closed its session and discarded its overlays.
    @discardableResult
    func moveIfNeeded<Result>(
        prepare: () throws -> Void = {},
        discardInterruptedGuest: (URL, Int) throws -> Void = { root, slot in
            try VMFiles.discardGuest(at: root.appending(path: VMGuestInfo.directoryName(slot)))
        },
        verify: (URL, FileHandle) async throws -> Result
    ) async -> Result? {
        guard let target = selection.pending, !isCopying else { return nil }
        isCopying = true
        defer { isCopying = false }
        var madeDirectory = false
        var imageLock: FileHandle?
        defer { withExtendedLifetime(imageLock) {} }
        var created: FileHandle?
        let destination = target.directory
        func checkCopy() throws {
            try target.check()
            var original = stat()
            var current = stat()
            guard let created, fstat(created.fileDescriptor, &original) == 0, lstat(destination.path, &current) == 0,
                  original.st_dev == current.st_dev, original.st_ino == current.st_ino else {
                throw HostSettingsError("The destination folder changed during the move.")
            }
        }
        do {
            try checkActive()
            try prepare()
            try target.check(new: true)
            try checkDestination(target)
            if selection.copyInode == nil, mkdir(destination.path, 0o700) != 0 {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            madeDirectory = selection.copyInode == nil
            let fd = open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var attributes = stat()
            guard fstat(fd, &attributes) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            if let inode = selection.copyInode {
                guard inode == attributes.st_ino else { throw HostSettingsError("The incomplete copy was replaced.") }
            }
            let lock = try VMFiles.lock(destination)
            imageLock = lock
            created = handle
            try checkCopy()
            if selection.copyInode != nil {
                // Verification can leave its own disposable disks behind after an interrupted boot.
                try discardInterruptedGuest(destination, 1)
                // Only this volume and APFS file ID belong to the interrupted request.
                for name in Self.template {
                    if unlinkat(fd, name, 0) != 0, errno != ENOENT { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                }
            }
            var copying = selection
            copying.copyInode = attributes.st_ino
            try save(copying)
            try await Self.copyTemplate(from: directory, to: fd)
            try checkCopy()
            let verified = try await verify(destination, lock)
            try Task.checkCancellation()
            try checkCopy()
            try save(Selection(active: Location(destination), vmCount: selection.vmCount))
            return verified
        } catch {
            var message = "Could not move VM storage to \(destination.path). \(error.localizedDescription)"
            if let created {
                do {
                    try checkCopy()
                    for name in Self.template + ["VM.lock"] {
                        if unlinkat(created.fileDescriptor, name, 0) != 0, errno != ENOENT {
                            throw POSIXError(.init(rawValue: errno) ?? .EIO)
                        }
                    }
                    guard rmdir(destination.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                } catch {
                    message += " Removing the incomplete copy failed: \(error.localizedDescription)"
                }
            } else if madeDirectory, rmdir(destination.path) != 0 {
                // No lock was acquired. Only an empty directory is safe to remove.
                message += " Could not remove the new folder: \(String(cString: strerror(errno)))"
            }
            let previous = Selection(active: selection.active, failure: message, vmCount: selection.vmCount)
            do { try save(previous) }
            catch {
                selection = previous
                saveFailure = "\(message) Could not clear the saved request: \(error.localizedDescription)"
            }
            return nil
        }
    }

    private nonisolated static let template = ["HardwareModel", "MachineID", "BootstrapMAC", "AuxiliaryStorage", "Cache.asif", "System.asif"]

    @concurrent private static func copyTemplate(from source: URL, to directory: Int32) async throws {
        // Do not copy session state, locks or disks written by a workflow. Stream ASIFs across volumes.
        for name in template {
            let url = source.appending(path: name)
            let input: FileHandle
            do { input = try FileHandle(forReadingFrom: url) }
            catch CocoaError.fileNoSuchFile where name == "BootstrapMAC" { continue }
            defer { try? input.close() }
            let fd = openat(directory, name, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o400)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            while true {
                try Task.checkCancellation()
                let finished = try autoreleasepool {
                    guard let chunk = try input.read(upToCount: 8 * 1024 * 1024) else { return true }
                    try output.write(contentsOf: chunk)
                    return false
                }
                if finished { break }
            }
            try output.synchronize()
            try output.close()
        }
    }
}
