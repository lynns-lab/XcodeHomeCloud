import Foundation

package enum VMFiles {
    /// A bookmark passed once to the embedded worker. The sandbox can mark a fresh home-relative
    /// bookmark stale even when it resolves to the original folder. Check the folder itself on both sides.
    package struct GuestFolder: Codable, Sendable {
        private let bookmark: Data
        private let device: dev_t
        private let inode: ino_t

        package init(_ directory: URL) throws {
            let info = try Self.attributes(directory)
            device = info.st_dev
            inode = info.st_ino
            bookmark = try directory.bookmarkData(options: [])
        }

        package func resolve() throws -> URL {
            var stale = false
            let directory = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], bookmarkDataIsStale: &stale)
            do {
                let info = try Self.attributes(directory)
                guard info.st_dev == device, info.st_ino == inode else {
                    throw HostSettingsError("The guest folder changed.")
                }
                return directory
            } catch {
                directory.stopAccessingSecurityScopedResource()
                throw error
            }
        }

        private static func attributes(_ directory: URL) throws -> stat {
            var info = stat()
            guard lstat(directory.path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw HostSettingsError("Expected a guest folder.") }
            return info
        }
    }

    /// Files cloned for each job. Setup-only files and runner registrations stay in the trusted directory.
    package static func guestSources(in directory: URL) throws -> [URL] {
        try ["HardwareModel", "AuxiliaryStorage", "Cache.asif", "System.asif"].map { name in
            let source = directory.appending(path: name)
            var attrs = stat()
            guard lstat(source.path, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFREG else {
                throw HostSettingsError("Missing trusted VM file: \(name)")
            }
            return source
        }
    }

    package static func lock(_ root: URL) throws -> FileHandle {
        // No child process uses this lock. One that is starting would otherwise hold a copy until it runs its
        // program, and the image would still be in use right after its release.
        let fd = open(root.appending(path: "VM.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_CLOFORK | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw HostSettingsError("This VM image is already in use.") }
        return lock
    }

    package static func discardGuest(at directory: URL) throws {
        do { try FileManager.default.removeItem(at: directory) }
        catch CocoaError.fileNoSuchFile {}
    }
}
