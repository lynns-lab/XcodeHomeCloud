import Darwin
import Foundation
import XcodeRunnerHostProtocol

extension URL {
    /// The physical path the compiler sees. Storage records keep this form so that
    /// compilation cache prefix mappings match paths under the job-data folder.
    func compilerCanonicalURL() throws -> URL {
        // resolvingSymlinksInPath removes /private, unlike compiler filesystem paths.
        guard let path = try resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: self])
        }
        return URL(filePath: path)
    }
}

package struct HostInstallation: Sendable {
    package let homeDirectory: URL

    package static var defaultHomeDirectory: URL {
        ProcessInfo.processInfo.environment["HOME"].map { URL(filePath: $0) } ?? .homeDirectory
    }

    package init(homeDirectory: URL = Self.defaultHomeDirectory) {
        self.homeDirectory = homeDirectory.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// The limit a service's pool starts with until its settings change it.
    package static let defaultMaximumConcurrentJobs = 4
    package static let workflowEngineVersion = "act-0.2.98-xrk9"

    package var hostRoot: URL { homeDirectory.appending(path: "Library/Application Support/XcodeRunnerKit.noindex") }
    /// Runner installations of storage folders whose path contains whitespace.
    package var legacyRunnersRoot: URL { homeDirectory.appending(path: "Library/XcodeRunnerKit.noindex/runners") }
    // Disk Arbitration checks the owner of a custom mount point. On a disk
    // that ignores ownership diskutil can ask for admin access on every attach.
    package var macOSJobMount: URL { homeDirectory.appending(path: "Library/XcodeRunnerKit.noindex/JobVolume") }

    package func prepareJobMount() throws {
        let mount = macOSJobMount
        let parent = mount.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try Storage.protectedVolume(containing: parent)
        var info = stat()
        if lstat(mount.path, &info) != 0 {
            if errno == ENOENT { return }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              try mount.resourceValues(forKeys: [.volumeURLKey]).volume?.path != mount.path,
              try FileManager.default.contentsOfDirectory(atPath: mount.path).isEmpty else {
            throw ConfigurationError.unsafeStorage("Another item occupies the macOS job mount point at \(mount.path).")
        }
    }

    package var toolsDirectory: URL { hostRoot.appending(path: "bin") }
    package var poolDirectory: URL { Self.poolDirectory(hostRoot: hostRoot) }
    package var logsDirectory: URL { hostRoot.appending(path: "logs/runners") }
    package var applicationsDirectory: URL { homeDirectory.appending(path: "Applications") }
    /// The running service and its runner service helpers hold this lock. It stays outside storage,
    /// so that the service can own its runners while it waits for a storage volume.
    package var ownershipLock: URL { hostRoot.appending(path: "runner-host.lock") }
    package var updateHandoffLock: URL { hostRoot.appending(path: "host-update-handoff.lock") }

    package enum UpdateHandoffState: Equatable, Sendable {
        case idle
        case preparing(UUID)
        case committed(UUID)
    }

    package func updateHandoffState() throws -> UpdateHandoffState {
        let descriptor = open(updateHandoffLock.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ENOENT { return .idle }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        return try Self.updateHandoffState(descriptor)
    }

    package func isUpdatingHost() throws -> Bool {
        if case .committed = try updateHandoffState() { return true }
        return false
    }

    private static func updateHandoffState(_ descriptor: Int32) throws -> UpdateHandoffState {
        var query = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        guard fcntl(descriptor, F_GETLK, &query) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard query.l_type == F_WRLCK else { return .idle }
        let contents = try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd() ?? Data()
        guard let id = UUID(uuidString: String(decoding: contents.dropFirst(), as: UTF8.self)) else {
            throw HostSettingsError("The host update handoff record is invalid.")
        }
        switch contents.first {
        case 0x50: return .preparing(id)
        case 0x41: return .committed(id)
        default: throw HostSettingsError("The host update handoff phase is invalid.")
        }
    }

    /// Wait on the receiver's lease without polling or blocking the actor's executor.
    package func waitForUpdateHandoffRelease() async throws {
        let path = updateHandoffLock.path
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .utility).async {
                let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                guard descriptor >= 0 else {
                    if errno == ENOENT { continuation.resume(); return }
                    continuation.resume(throwing: POSIXError(.init(rawValue: errno) ?? .EIO))
                    return
                }
                defer { close(descriptor) }
                while flock(descriptor, LOCK_SH) != 0 {
                    if errno == EINTR { continue }
                    continuation.resume(throwing: POSIXError(.init(rawValue: errno) ?? .EIO))
                    return
                }
                continuation.resume()
            }
        }
    }

    /// Called by the service under its actor and storage lock after its final idle decision.
    package func commitUpdateHandoff(_ id: UUID) throws {
        let descriptor = open(updateHandoffLock.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        let state = try Self.updateHandoffState(descriptor)
        if state == .committed(id) { return }
        guard state == .preparing(id) else { throw HostSettingsError("The update receiver no longer owns this handoff.") }
        // Keep the locked inode. One byte changes the phase without an intermediate unlocked record.
        var phase: UInt8 = 0x41
        while true {
            let written = pwrite(descriptor, &phase, 1, 0)
            if written == 1 { return }
            if written == -1 && errno == EINTR { continue }
            throw POSIXError(.init(rawValue: written == -1 ? errno : EIO) ?? .EIO)
        }
    }

    /// The storage that the service uses when none was chosen.
    package var defaultStorageDirectory: URL { hostRoot.appending(path: "Storage") }

    /// Where the runner installations of a storage live.
    ///
    /// The storage folder holds them with the other job data. The official runner cannot run from a
    /// path that contains whitespace, so the runners of such a folder, including the default storage in
    /// Application Support, stay in the legacy folder.
    ///
    /// The storage record holds the physical path, so this reads nothing from the storage volume.
    package func runnersRoot(for storage: Storage) -> URL {
        storage.directory.path(percentEncoded: false).contains(where: \.isWhitespace) ? legacyRunnersRoot : storage.runnersDirectory
    }

    /// The runner installations of the saved storage, or the legacy folder before storage is configured.
    package func runnersRoot() throws -> URL {
        guard let storage = try storage() else { return legacyRunnersRoot }
        try storage.checkSelectedVolume()
        return runnersRoot(for: storage)
    }

    /// The runner folders of the saved storage.
    package func runnerDirectories() throws -> RunnerDirectoryScan {
        try RunnerDirectory.scan(runnersRoot())
    }

    /// The runner folders of a storage.
    package func runnerDirectories(for storage: Storage) throws -> RunnerDirectoryScan {
        try storage.checkSelectedVolume()
        return try RunnerDirectory.scan(runnersRoot(for: storage))
    }
    private var storageRecord: URL { hostRoot.appending(path: "storage-directory") }
    private var buildServiceRecord: URL { hostRoot.appending(path: "build-service-path") }
    private var developerDirectoryRecord: URL { Self.developerDirectoryRecord(hostRoot: hostRoot) }

    /// The Xcode that jobs use when they name none, as its `Contents/Developer` directory.
    package func developerDirectory() throws -> URL? {
        try Self.developerDirectory(hostRoot: hostRoot)
    }

    private static func developerDirectoryRecord(hostRoot: URL) -> URL { hostRoot.appending(path: "developer-directory") }

    static func developerDirectory(hostRoot: URL) throws -> URL? {
        let record = developerDirectoryRecord(hostRoot: hostRoot)
        let data: Data
        do { data = try Data(contentsOf: record) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        guard let path = String(data: data, encoding: .utf8), !path.isEmpty, path.hasPrefix("/") else {
            throw ConfigurationError.invalidDeveloperDirectoryRecord(record)
        }
        return URL(filePath: path, directoryHint: .notDirectory)
    }

    /// - Parameter url: The Xcode's `Contents/Developer` directory, or `nil` for the Xcode that `xcode-select` names.
    @discardableResult
    package func saveDeveloperDirectory(_ url: URL?) throws -> URL? {
        guard let url else {
            do { try FileManager.default.removeItem(at: developerDirectoryRecord) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            return nil
        }
        // One spelling, without a trailing slash, so that a saved directory compares with a listed Xcode's.
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        try Data(path.utf8).write(to: developerDirectoryRecord, options: .atomic)
        return URL(filePath: path, directoryHint: .notDirectory)
    }

    /// The labels that this Mac's runners get besides `xcode-runnerkit`, so that a workflow can choose this Mac.
    package func runnerLabels() throws -> [String] { try labels(at: hostRoot.appending(path: "runner-labels")) }

    package func saveRunnerLabels(_ labels: [String]) throws {
        try save(labels, at: hostRoot.appending(path: "runner-labels"))
    }

    /// The labels of earlier lists that a service put on this Mac's runners. It removes those that left the list.
    package func appliedRunnerLabels() throws -> [String] { try labels(at: hostRoot.appending(path: "applied-runner-labels")) }

    package func saveAppliedRunnerLabels(_ labels: [String]) throws {
        try save(labels, at: hostRoot.appending(path: "applied-runner-labels"))
    }

    private func labels(at record: URL) throws -> [String] {
        do {
            return try String(contentsOf: record, encoding: .utf8).split(separator: "\n").map(String.init)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private func save(_ labels: [String], at record: URL) throws {
        guard !labels.isEmpty else {
            do { try FileManager.default.removeItem(at: record) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            return
        }
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        try Data(labels.joined(separator: "\n").utf8).write(to: record, options: .atomic)
    }

    private var pausedRecord: URL { hostRoot.appending(path: "paused") }

    /// Whether the service takes no new jobs: it stops its runner services once their jobs finish, and starts none.
    package func isPaused() -> Bool {
        FileManager.default.fileExists(atPath: pausedRecord.path(percentEncoded: false)) ||
            FileManager.default.fileExists(atPath: updatePauseRecord.path)
    }

    private var updatePauseRecord: URL { hostRoot.appending(path: "host-update-pause") }

    package func updatePauseID() throws -> UUID? {
        let data: Data
        do { data = try Data(contentsOf: updatePauseRecord) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        guard let value = String(data: data, encoding: .utf8), let id = UUID(uuidString: value) else {
            throw HostSettingsError("The host update pause record is unreadable. Inspect \(updatePauseRecord.path).")
        }
        return id
    }

    package func pauseForUpdate(_ id: UUID) throws {
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        try Data(id.uuidString.utf8).write(to: updatePauseRecord, options: .atomic)
    }

    package func finishUpdate(_ id: UUID) throws {
        guard try updatePauseID() == id else { return }
        try FileManager.default.removeItem(at: updatePauseRecord)
    }

    package func savePaused(_ isPaused: Bool) throws {
        guard isPaused else {
            do { try FileManager.default.removeItem(at: pausedRecord) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            return
        }
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        try Data().write(to: pausedRecord)
    }

    package func buildServiceExecutableURL() throws -> URL? {
        try Self.buildServiceExecutableURL(hostRoot: hostRoot)
    }

    static func buildServiceExecutableURL(hostRoot: URL) throws -> URL? {
        let record = hostRoot.appending(path: "build-service-path")
        let data: Data
        do { data = try Data(contentsOf: record) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        guard let path = String(data: data, encoding: .utf8), !path.isEmpty, path.hasPrefix("/") else {
            throw ConfigurationError.invalidBuildServiceRecord(record)
        }
        return URL(filePath: path)
    }

    @discardableResult
    package func saveBuildServiceExecutableURL(_ url: URL?) throws -> URL? {
        guard let url else {
            do { try FileManager.default.removeItem(at: buildServiceRecord) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            return nil
        }
        let executable = url.standardizedFileURL
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        try Data(executable.path(percentEncoded: false).utf8).write(to: buildServiceRecord, options: .atomic)
        return executable
    }

    package struct Storage: Sendable {
        package let directory: URL

        package let volumeUUID: String?

        package init(directory: URL, volumeUUID: String? = nil) {
            self.directory = directory
            self.volumeUUID = volumeUUID
        }

        package var workDirectory: URL { directory.appending(path: "Work") }
        package var remotePackagesDirectory: URL { directory.appending(path: "RemotePackages") }
        package var compilationCacheDirectory: URL { directory.appending(path: "CompilationCache") }
        package var buildDirectory: URL { directory.appending(path: "Build") }
        package var macOSJobImage: URL { buildDirectory.appending(path: "XcodeHomeRunner.asif") }
        /// Runner installations, unless the path contains whitespace. See `HostInstallation.runnersRoot(for:)`.
        package var runnersDirectory: URL { directory.appending(path: "Runners") }

        package func jobDirectoriesAvailable() throws -> Bool {
            try checkSelectedVolume()
            // A mount point can remain on the startup disk after the job disk disconnects.
            return [workDirectory, buildDirectory].allSatisfy { url in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory)
                    && isDirectory.boolValue
            }
        }

        @concurrent package func archiveDirectory() async throws -> URL {
            guard try jobDirectoriesAvailable() else { throw ConfigurationError.wrongVolume(directory) }
            let folder = directory.appending(path: "Archives.noindex")
            try createManagedDirectory(folder)
            var info = stat()
            guard lstat(folder.path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            var parent = stat()
            guard stat(directory.path, &parent) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == parent.st_dev,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
                throw ConfigurationError.unsafeStorage("Choose a private folder for archives at \(folder.path).")
            }
            return folder
        }

        package static let jobImageAttribute = "com.xcodehomerunner.job-image"

        package func hasJobImage() throws -> Bool {
            var info = stat()
            if lstat(macOSJobImage.path, &info) != 0 {
                if errno == ENOENT { return false }
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFREG else { return false }
            if getxattr(macOSJobImage.path, Self.jobImageAttribute, nil, 0, 0, XATTR_NOFOLLOW) < 0 {
                if errno == ENOATTR || errno == ENOTSUP { return false }
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            guard info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
                throw ConfigurationError.unsafeStorage("Expected a private disk image at \(macOSJobImage.path).")
            }
            return true
        }

        package func requireMatchingDirectory(_ requested: URL) throws {
            let requested = requested.standardizedFileURL
            if requested.path == directory.path { return }
            guard requested.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path else {
                throw ConfigurationError.alreadyConfigured(directory)
            }
        }

        package func prepare(creatingParent: Bool) throws {
            if creatingParent {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                )
            }
            try requireAvailableParent()
            for location in [workDirectory, compilationCacheDirectory, buildDirectory] {
                try createManagedDirectory(location)
                let probe = location.appending(path: ".host-storage-\(UUID().uuidString)")
                try Data().write(to: probe, options: .withoutOverwriting)
                try FileManager.default.removeItem(at: probe)
            }
        }

        package static func protectedVolume(containing existing: URL, expected: String? = nil) throws -> String {
            // The service keeps the URL across disconnects. Do not reuse its cached volume metadata.
            let current = URL(filePath: existing.path, directoryHint: .isDirectory)
            let identity = try current.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            if let expected, expected != identity { throw ConfigurationError.wrongVolume(existing) }
            var info = statfs()
            guard statfs(existing.path, &info) == 0 else {
                throw ConfigurationError.unsafeStorage("Mount the disk and make sure \(existing.path) exists.")
            }
            let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if expected != nil, info.f_flags & UInt32(MNT_RDONLY) != 0 { throw POSIXError(.EROFS) }
            guard type == "apfs", info.f_flags & UInt32(MNT_LOCAL | MNT_IGNORE_OWNERSHIP) == UInt32(MNT_LOCAL),
                  let uuid = identity else {
                throw ConfigurationError.unsafeStorage("Choose a local APFS volume with ownership enabled.")
            }
            try requireProtectedAncestors(of: existing)
            return uuid
        }

        // Another account must not be able to replace the selected folder between jobs.
        private static func requireProtectedAncestors(of existing: URL) throws {
            var parent = existing.resolvingSymlinksInPath()
            while parent.path != "/" {
                var attributes = stat()
                guard lstat(parent.path, &attributes) == 0,
                      attributes.st_uid == geteuid() || attributes.st_uid == 0,
                      attributes.st_mode & 0o022 == 0 || attributes.st_mode & 0o1000 != 0 else {
                    throw ConfigurationError.unsafeStorage("Use a private folder. Other accounts can replace files in \(parent.path).")
                }
                parent.deleteLastPathComponent()
            }
        }

        package func checkVolumeIfUsed(by paths: [URL]) throws {
            let root = directory.standardizedFileURL.pathComponents
            for path in paths {
                var ancestor = path.standardizedFileURL
                if !ancestor.pathComponents.starts(with: root) {
                    while ancestor.path != "/", !FileManager.default.fileExists(atPath: ancestor.path) {
                        ancestor.deleteLastPathComponent()
                    }
                    let resolved = ancestor.resolvingSymlinksInPath()
                    guard let physical = try resolved.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath,
                          URL(filePath: physical).pathComponents.starts(with: root) else { continue }
                }
                try checkSelectedVolume()
                return
            }
        }

        package func checkSelectedVolume() throws {
            guard let volumeUUID else { return }
            // Report a missing disk separately so the service can wait for it to return.
            var root = stat()
            guard lstat(directory.path, &root) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            _ = try Self.protectedVolume(containing: directory, expected: volumeUUID)
            guard root.st_mode & S_IFMT == S_IFDIR, root.st_uid == geteuid() else {
                throw ConfigurationError.unsafeStorage("Use a folder owned by this account at \(directory.path).")
            }
            try checkJobFolders(on: root.st_dev, checkOwner: true)
        }

        package func checkJobFolders(on device: dev_t, checkOwner: Bool) throws {
            for location in [workDirectory, buildDirectory, compilationCacheDirectory, runnersDirectory, remotePackagesDirectory] {
                var info = stat()
                if lstat(location.path, &info) != 0 {
                    if errno == ENOENT { continue }
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device,
                      !checkOwner || info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
                    throw ConfigurationError.unsafeStorage("Use a private folder on the selected disk at \(location.path).")
                }
            }
        }

        package func requireAvailableParent() throws {
            try checkSelectedVolume()
            guard try directory.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR), userInfo: [NSURLErrorKey: directory])
            }
        }

        private func createManagedDirectory(_ location: URL) throws {
            if mkdir(location.path(percentEncoded: false), 0o700) != 0, errno != EEXIST {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: location])
            }
        }
    }

    private struct VolumeSelection: Codable {
        let path: String
        let uuid: String
    }

    @discardableResult
    @concurrent package func initializeStorage(on volumeUUID: String?, at directory: URL?) async throws -> Storage? {
        try await withStorageLock {
            let requested = try requestedStorage()
            if let requested, let directory { try requested.requireMatchingDirectory(directory) }
            if let existing = try storage() {
                if let directory { try existing.requireMatchingDirectory(directory) }
                return nil
            }
            if let saved = requested?.volumeUUID, let volumeUUID, saved != volumeUUID, let requested {
                throw ConfigurationError.wrongVolume(requested.directory)
            }
            return try commitStorageDirectory(directory ?? requested?.directory ?? defaultStorageDirectory,
                                              creatingParent: directory == nil && requested == nil,
                                              volumeUUID: requested?.volumeUUID ?? volumeUUID, initialSetup: true)
        }
    }

    /// Forget only the selection created by this failed setup. Keep the job folders intact.
    package func discardInitialSelection(_ created: Storage) throws {
        try withStorageLock {
            guard let saved = try storage(), saved.directory.path == created.directory.path,
                  saved.volumeUUID == created.volumeUUID else { return }
            try FileManager.default.removeItem(at: storageRecord)
        }
    }

    package func storage() throws -> Storage? { try readStorage(from: storageRecord) }

    func readStorage(from storageRecord: URL) throws -> Storage? {
        let data: Data
        do { data = try Data(contentsOf: storageRecord) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        if data.first == UInt8(ascii: "{") {
            let selection = try JSONDecoder().decode(VolumeSelection.self, from: data)
            guard selection.path.hasPrefix("/") else { throw ConfigurationError.invalidStorageRecord(storageRecord) }
            return Storage(directory: URL(filePath: selection.path), volumeUUID: selection.uuid)
        }
        guard let path = String(data: data, encoding: .utf8), !path.isEmpty, path.hasPrefix("/") else {
            throw ConfigurationError.invalidStorageRecord(storageRecord)
        }
        return Storage(directory: URL(filePath: path))
    }

    package func initializeStorage(at directory: URL? = nil, onCreate: () -> Void = {}) throws -> Storage {
        try withStorageLock { try prepareStorageDirectory(at: directory, creatingParent: true, onCreate: onCreate) }
    }

    // Call while holding storage.lock, including throughout startup migration.
    package func prepareStorageDirectory(at directory: URL?, creatingParent: Bool, onCreate: () -> Void = {}) throws -> Storage {
        if let existing = try storage() {
            if let directory { try existing.requireMatchingDirectory(directory) }
            try existing.prepare(creatingParent: false)
            return existing
        }
        let created = try commitStorageDirectory(directory ?? defaultStorageDirectory, creatingParent: creatingParent)
        onCreate()
        return created
    }

    // The service commits this active location only after its startup migration succeeds.
    package func saveStorageDirectory(_ directory: URL) throws -> Storage {
        try withStorageLock { try commitStorageDirectory(directory, creatingParent: false) }
    }

    package func commitStorageDirectory(_ directory: URL, creatingParent: Bool, volumeUUID: String? = nil,
                                initialSetup: Bool = false) throws -> Storage {
        let requested = Storage(directory: directory, volumeUUID: volumeUUID)
        try requested.prepare(creatingParent: creatingParent)
        let storage = Storage(directory: try requested.directory.resolvingSymlinksInPath().compilerCanonicalURL(), volumeUUID: volumeUUID)
        if initialSetup { try validateHostedWorkDirectories(storage: storage) }
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        try save(storage, to: storageRecord)
        return storage
    }

    func save(_ storage: Storage, to storageRecord: URL) throws {
        let path = storage.directory.path
        let data = try storage.volumeUUID.map { try JSONEncoder().encode(VolumeSelection(path: path, uuid: $0)) } ?? Data(path.utf8)
        try data.write(to: storageRecord, options: .atomic)
    }

    package func withStorageLock<Result>(_ operation: () throws -> Result) throws -> Result {
        let descriptors = try storageLockDescriptors()
        defer { close(descriptors.owned) }
        while flock(descriptors.locking, LOCK_EX) != 0 {
            if errno != EINTR { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        return try operation()
    }

    /// Try a synchronous critical section without blocking an actor on another process.
    package func withStorageLockIfAvailable<Result>(_ operation: () throws -> Result) throws -> Result? {
        let descriptors = try storageLockDescriptors()
        defer { close(descriptors.owned) }
        while flock(descriptors.locking, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            if code == EWOULDBLOCK { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        return try operation()
    }

    @concurrent package func withStorageLock<Result: Sendable>(
        _ operation: @Sendable () throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        let descriptors = try storageLockDescriptors()
        defer { close(descriptors.owned) }
        while flock(descriptors.locking, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        return try operation()
    }

    private func storageLockDescriptors() throws -> (owned: Int32, locking: Int32) {
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        let lock = hostRoot.appending(path: "storage.lock")
        let descriptor = open(lock.path(percentEncoded: false), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        do {
            if let inherited = ProcessInfo.processInfo.environment["XCODE_RUNNER_STORAGE_LOCK_DESCRIPTOR"] {
                // The installer holds this open file description across nested configure and opt-in calls.
                guard let inherited = Int32(inherited) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)) }
                var ownStatus = stat()
                var inheritedStatus = stat()
                guard fstat(descriptor, &ownStatus) == 0, fstat(inherited, &inheritedStatus) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard ownStatus.st_dev == inheritedStatus.st_dev, ownStatus.st_ino == inheritedStatus.st_ino else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
                }
                return (descriptor, inherited)
            }
            return (descriptor, descriptor)
        } catch {
            close(descriptor)
            throw error
        }
    }

    package var packageGitConfiguration: URL { hostRoot.appending(path: "github-packages.gitconfig") }

    package func configureGitTransport(in environment: inout [String: String]) {
        let helpers = hostRoot.appending(path: "package-git-core")
        let active = FileManager.default.fileExists(atPath: packageGitConfiguration.path)
        let front = hostRoot.appending(path: "package-git-bin").path(percentEncoded: false)
        for prefix in ["", "TEST_RUNNER_"] where ProcessInfo.processInfo.environment[prefix + "GIT_EXEC_PATH"] == nil {
            environment[prefix + "GIT_EXEC_PATH"] = active ? helpers.path(percentEncoded: false) : nil
            let path = ProcessInfo.processInfo.environment[prefix + "PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            environment[prefix + "PATH"] = active ? front + ":" + path : nil
        }
    }

    package func environment(for storage: Storage, hostExecutable: URL? = nil, cacheStorage: Storage? = nil) -> [String: String] {
        var values = [
            "XCODE_RUNNER_HOST_STORAGE_DIRECTORY": storage.directory.path(percentEncoded: false),
            "XCODE_RUNNER_HOST_ROOT": hostRoot.path(percentEncoded: false),
        ]
        values["XCODE_RUNNER_HOST_STORAGE_UUID"] = storage.volumeUUID
        if let cacheStorage, cacheStorage.directory != storage.directory {
            values["XCODE_RUNNER_HOST_CACHE_STORAGE_DIRECTORY"] = cacheStorage.directory.path(percentEncoded: false)
            values["XCODE_RUNNER_HOST_CACHE_STORAGE_UUID"] = cacheStorage.volumeUUID
        }
        values["XCODE_RUNNER_HOST_EXECUTABLE"] = hostExecutable?.path(percentEncoded: false)
        configureGitTransport(in: &values)
        return values
    }

    /// The pool a job uses. Unlike hostedConfiguration, this reads no saved settings.
    package static func hostedPoolDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL? {
        try hostedLocations(environment)?.poolDirectory
    }

    static func hostedLocations(_ environment: [String: String]) throws -> (storageDirectory: URL, hostRoot: URL, poolDirectory: URL, isWorkflow: Bool)? {
        let directory = environment["XCODE_RUNNER_HOST_STORAGE_DIRECTORY"]
        let root = environment["XCODE_RUNNER_HOST_ROOT"]
        guard directory != nil || root != nil else { return nil }
        guard let directory, let root, !directory.isEmpty, !root.isEmpty else {
            throw ConfigurationError.incompleteHostEnvironment
        }
        let storage = Storage(directory: URL(filePath: directory))
        let hostRoot = URL(filePath: root)
        // A workflow already owns a slot. Nested builds use its reservation and the service’s persistent Simulator pool.
        // Tools that start jobs for another storage must use that service's own pool and repository cache.
        if let path = environment["XCODE_RUNNER_WORKFLOW_DIRECTORY"] {
            let work = storage.workDirectory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            let workflow = URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL
            if workflow.pathComponents.starts(with: work), workflow.pathComponents.count > work.count {
                return (storage.directory, hostRoot, poolDirectory(hostRoot: hostRoot), true)
            }
        }
        return (storage.directory, hostRoot, poolDirectory(hostRoot: hostRoot), false)
    }

    static func poolDirectory(hostRoot: URL) -> URL { hostRoot.appending(path: "Pool") }

    package enum ConfigurationError: LocalizedError {
        case invalidStorageRecord(URL)
        case wrongVolume(URL)
        case unsafeStorage(String)
        case invalidBuildServiceRecord(URL)
        case invalidDeveloperDirectoryRecord(URL)
        case alreadyConfigured(URL)
        case incompleteHostEnvironment

        package var errorDescription: String? {
            switch self {
            case .unsafeStorage(let reason): reason
            case .wrongVolume(let url): "Reconnect the selected storage volume for \(url.path)."
            case .invalidStorageRecord(let url): "Invalid storage configuration at \(url.path(percentEncoded: false))."
            case .invalidBuildServiceRecord(let url): "Invalid build service configuration at \(url.path(percentEncoded: false))."
            case .invalidDeveloperDirectoryRecord(let url): "Invalid Xcode configuration at \(url.path(percentEncoded: false))."
            case .alreadyConfigured(let url): "Storage is already configured at \(url.path(percentEncoded: false)). Change the storage folder in XcodeHomeRunner settings."
            case .incompleteHostEnvironment: "XcodeHomeRunner must supply both its active storage directory and its installation root."
            }
        }
    }
}
