import Foundation

package enum VMFiles {
    /// Files cloned for each job. Setup-only files and host registrations stay in the trusted directory.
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
        let fd = open(root.appending(path: "VM.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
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
