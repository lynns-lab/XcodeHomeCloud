import Foundation

package enum VMFiles {
    package struct InputFileState: Equatable, Sendable {
        package let url: URL
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let changedSeconds: Int
        let changedNanoseconds: Int
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        package init(_ path: String) throws {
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

        package func check() throws {
            guard self == (try Self(url.path)) else {
                throw HostSettingsError("A verified VM input changed: \(url.path). Prepare or verify the image again.")
            }
        }

        package func checkIdentity() throws {
            let current = try Self(url.path)
            guard device == current.device, inode == current.inode else {
                throw HostSettingsError("The owned VM input was replaced. Its current file has been preserved: \(url.path)")
            }
        }

        package func remove() throws {
            do { try checkIdentity() }
            catch let error as POSIXError where error.code == .ENOENT { return }
            try FileManager.default.removeItem(at: url)
        }
    }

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
                try check(directory)
                return directory
            } catch {
                directory.stopAccessingSecurityScopedResource()
                throw error
            }
        }

        package func check(_ directory: URL) throws {
            let info = try Self.attributes(directory)
            guard info.st_dev == device, info.st_ino == inode else {
                throw HostSettingsError("The guest folder changed.")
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
