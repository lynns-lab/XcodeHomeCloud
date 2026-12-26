import Darwin
import Foundation
import XcodeRunnerHostProtocol

extension HostInstallation {
    private var requestedStorageRecord: URL { hostRoot.appending(path: "requested-storage-directory") }
    private var migrationRecord: URL { hostRoot.appending(path: "storage-migration.json") }

    func requestedStorage() throws -> Storage? {
        try readStorage(from: requestedStorageRecord)
    }

    package func requestedStorageDirectory() throws -> URL? { try requestedStorage()?.directory }

    @concurrent package func requestStorageDirectory(_ directory: URL) async throws -> URL {
        guard try !isUpdatingHost() else { throw HostSettingsError("The host is being updated. Retry the storage change when it returns.") }
        let resolved = directory.resolvingSymlinksInPath()
        guard try resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw StorageMigrationError("Choose an existing folder for storage.")
        }
        let physical = try resolved.compilerCanonicalURL()
        try await withStorageLock {
            let active = try activeStorageForChange()
            var target = Storage(directory: physical)
            if active?.volumeUUID != nil {
                let expected = active?.directory.path == physical.path ? active?.volumeUUID : nil
                let uuid = try Storage.protectedVolume(containing: physical, expected: expected)
                target = Storage(directory: physical, volumeUUID: uuid)
                try target.checkSelectedVolume()
            }
            if let active, physical != active.directory {
                // A request can be saved while the selected disk is offline. Migration repeats the check at launch.
                if try active.volumeUUID == nil || migrationItemExists(at: active.directory) {
                    _ = try migrationSources(from: active, to: target)
                } else {
                    try validateDestination(target, from: active)
                }
            }
            guard try !isUpdatingHost() else { throw HostSettingsError("The host is being updated. Retry the storage change when it returns.") }
            try save(target, to: requestedStorageRecord)
        }
        return physical
    }

    // The service calls this only after obtaining ownership of its runners, before starting services.
    @concurrent package func prepareStorageForLaunch() async throws -> Storage {
        try await withStorageLock { try prepareStorageWhileLocked(requested: requestedStorage()) }
    }

    @concurrent package func waitForStorageForLaunch(
        beforeMigration: @Sendable (Storage) async throws -> Void = { _ in },
        onRetry: @Sendable () async -> Void = {},
        onUnavailable: @Sendable (any Error) async -> Void
    ) async throws -> Storage {
        let requested = try await withStorageLock { try requestedStorage() }
        while true {
            do {
                if let requested, let active = try activeStorageForChange(), requested.directory.path != active.directory.path {
                    try active.requireAvailableParent()
                    try await beforeMigration(active)
                }
                // Ejection may return before the disk image driver releases its lock.
                let deadline = ContinuousClock.now + .seconds(5)
                while true {
                    do { return try await withStorageLock { try prepareStorageWhileLocked(requested: requested) } }
                    catch is JobImageBusy where .now < deadline { try await Task.sleep(for: .milliseconds(50)) }
                }
            } catch {
                switch error {
                case let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile:
                    break
                case ConfigurationError.wrongVolume:
                    break
                case let error as POSIXError where error.code == .ENOENT:
                    break
                default:
                    throw error
                }
                await onUnavailable(error)
                try await Task.sleep(for: .seconds(2))
                await onRetry()
            }
        }
    }

    private func activeStorageForChange() throws -> Storage? {
        do { return try storage() }
        catch {
            throw StorageMigrationError("Could not read the current storage configuration. Restore the original storage-directory record or its read access before changing folders: \(error.localizedDescription)")
        }
    }

    private func prepareStorageWhileLocked(requested: Storage?) throws -> Storage {
        let active = try activeStorageForChange()
        if let journal = try readMigrationJournal() {
            try Storage(directory: journal.target, volumeUUID: journal.targetVolume).checkSelectedVolume()
            if active?.directory == journal.target {
                try cleanCommittedMigration(journal)
            } else {
                try active?.checkSelectedVolume()
                do { try rollBack(journal) }
                catch {
                    throw StorageMigrationError("The previous storage change was interrupted and could not be restored: \(error.localizedDescription). Runner services remain stopped.")
                }
                throw StorageMigrationError("The previous storage change was interrupted. The original storage and runner settings have been restored. Save a storage folder and restart XcodeHomeRunner to try again.")
            }
        }
        try Task.checkCancellation()
        if let active, let requested, requested.directory != active.directory {
            let migrated = try migrateStorage(from: active, to: requested)
            try validateHostedWorkDirectories(storage: migrated)
            return migrated
        }
        let prepared: Storage
        if active == nil, let requested {
            prepared = try commitStorageDirectory(requested.directory, creatingParent: false,
                                                  volumeUUID: requested.volumeUUID, initialSetup: true)
        } else {
            prepared = try prepareStorageDirectory(at: nil, creatingParent: requested == nil)
        }
        try validateHostedWorkDirectories(storage: prepared)
        return prepared
    }

    private struct RegistrationBackup: Codable {
        let file: URL
        let data: Data
    }

    private struct MigrationJournal: Codable {
        let source: URL
        let target: URL
        let targetVolume: String?
        let staging: URL
        let token: String
        let registrations: [RegistrationBackup]
        static let directoryNames = ["Work", "CompilationCache", "Build"]
        var ownershipName: String { ".xcode-runner-migration-\(token)" }
    }

    private func readMigrationJournal() throws -> MigrationJournal? {
        let data: Data
        do { data = try Data(contentsOf: migrationRecord) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        return try JSONDecoder().decode(MigrationJournal.self, from: data)
    }

    // Check the selection without touching runner data. Re-read the sources at launch before copying them.
    private func validateDestination(_ target: Storage, from source: Storage) throws {
        if target.directory.resolvingSymlinksInPath().pathComponents.starts(with: macOSJobMount.pathComponents) {
            throw StorageMigrationError("Choose a storage folder outside the macOS job disk.")
        }
        for name in MigrationJournal.directoryNames {
            let destination = target.directory.appending(path: name)
            if try migrationItemExists(at: destination) {
                throw StorageMigrationError("The chosen folder already contains \(name). Choose a different folder so existing files are preserved.")
            }
        }
        // Runners stay in their folder when the storage changes. A target that shares a runner folder with
        // earlier storage would leave the service with runners it cannot start, so refuse it before the commit.
        let targetRunners = runnersRoot(for: target)
        if targetRunners.path(percentEncoded: false) != runnersRoot(for: source).path(percentEncoded: false) {
            do { _ = try hostedRegistrationBackups(storage: target) } catch {
                throw StorageMigrationError(
                    "\(targetRunners.path(percentEncoded: false)) holds runners from earlier storage. "
                        + "Remove them before choosing this folder. \(error.localizedDescription)")
            }
        }
    }

    private func migrationSources(from source: Storage, to target: Storage) throws -> (
        registrations: [RegistrationBackup], directories: [URL?], runnerWorkCopies: [(name: String, source: URL)]
    ) {
        try validateDestination(target, from: source)
        let registrations = try hostedRegistrationBackups(storage: source, changingStorage: true)
        let physicalSources = try MigrationJournal.directoryNames.map { name in
            try copySource(at: source.directory.appending(path: name))?.directory
        }
        let runnerWorkCopies = try registrations.compactMap { registration -> (name: String, source: URL)? in
            let name = registration.file.deletingLastPathComponent().lastPathComponent
            let work = source.workDirectory.appending(path: name)
            guard let source = try copySource(at: work), source.isSymbolicLink else { return nil }
            return (name, source.directory)
        }
        for copiedDirectory in physicalSources.compactMap({ $0 }) + runnerWorkCopies.map({ $0.source }) {
            var relationship = FileManager.URLRelationship.other
            try FileManager.default.getRelationship(
                &relationship, ofDirectoryAt: copiedDirectory, toItemAt: target.directory
            )
            guard relationship == .other else {
                throw StorageMigrationError("Choose a storage folder outside the work, cache, and build folders being copied.")
            }
        }
        return (registrations, physicalSources, runnerWorkCopies)
    }

    private func migrateStorage(from source: Storage, to requested: Storage) throws -> Storage {
        let manager = FileManager.default
        // A new folder can be saved while the service waits for the original volume to return.
        try source.requireAvailableParent()
        try requested.checkSelectedVolume()
        let target = Storage(directory: try requested.directory.resolvingSymlinksInPath().compilerCanonicalURL(),
                             volumeUUID: requested.volumeUUID)
        let (registrations, physicalSources, runnerWorkCopies) = try migrationSources(from: source, to: target)
        // The disk image driver locks the backing file regardless of the mount point.
        // Keep it locked throughout the copy so the image cannot be attached midway.
        var image: Int32?
        if try source.hasJobImage() {
            let descriptor = open(source.macOSJobImage.path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard descriptor >= 0 else {
                guard errno == EWOULDBLOCK else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                throw JobImageBusy()
            }
            image = descriptor
        }
        defer { if let image { close(image) } }
        let token = UUID().uuidString
        let journal = MigrationJournal(
            source: source.directory, target: target.directory, targetVolume: target.volumeUUID,
            staging: target.directory.appending(path: ".xcode-runner-migration-\(token)"),
            token: token, registrations: registrations
        )
        try JSONEncoder().encode(journal).write(to: migrationRecord, options: .atomic)
        var didCommit = false
        do {
            try manager.createDirectory(at: journal.staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for (name, physical) in zip(MigrationJournal.directoryNames, physicalSources) {
                try Task.checkCancellation()
                let staged = journal.staging.appending(path: name)
                if let physical {
                    if name == "CompilationCache" {
                        try CompilationCacheMaintenance.copyCache(from: physical, to: staged)
                    } else {
                        try manager.copyItem(at: physical, to: staged)
                    }
                    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staged.path(percentEncoded: false))
                    if name == "Work" {
                        for work in runnerWorkCopies {
                            let copiedWork = staged.appending(path: work.name)
                            try manager.removeItem(at: copiedWork)
                            try manager.copyItem(at: work.source, to: copiedWork)
                        }
                    }
                } else {
                    try manager.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
                try Data(token.utf8).write(to: staged.appending(path: journal.ownershipName), options: .withoutOverwriting)
                try manager.moveItem(at: staged, to: target.directory.appending(path: name))
            }
            try source.checkSelectedVolume()
            try target.checkSelectedVolume()
            let workDirectory = try target.workDirectory.compilerCanonicalURL()
            for registration in registrations {
                try Task.checkCancellation()
                var object = try registrationObject(registration.data)
                let name = registration.file.deletingLastPathComponent().lastPathComponent
                object["workFolder"] = workDirectory.appending(path: name).path(percentEncoded: false)
                var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
                if registration.data.starts(with: [0xEF, 0xBB, 0xBF]) { data = Data([0xEF, 0xBB, 0xBF]) + data }
                try data.write(to: registration.file, options: .atomic)
            }
            try Task.checkCancellation()
            let committed: Storage
            do { committed = try commitStorageDirectory(target.directory, creatingParent: false, volumeUUID: target.volumeUUID) }
            catch {
                // An atomic write can report failure after replacement. Read back before restoring runners.
                let saved: Storage?
                do { saved = try storage() }
                catch {
                    throw StorageCommitStateError("Could not confirm whether the storage change was saved: \(error.localizedDescription). Runner services remain stopped.")
                }
                if saved?.directory == target.directory { committed = target }
                else if saved?.directory == source.directory { throw error }
                else {
                    throw StorageCommitStateError("The saved storage folder changed during migration. Runner services remain stopped.")
                }
            }
            didCommit = true
            // Commit is complete. Cleanup may be retried on the next launch without reverting active storage.
            try cleanCommittedMigration(journal)
            return committed
        } catch let error as StorageCommitStateError {
            throw error
        } catch {
            if didCommit {
                throw StorageMigrationError("The new storage folder was saved, but migration cleanup failed: \(error.localizedDescription). Restart XcodeHomeRunner to finish cleanup before runner services start.")
            }
            do {
                try source.checkSelectedVolume()
                try target.checkSelectedVolume()
                try rollBack(journal)
            } catch let rollbackError {
                throw StorageMigrationError("Could not change the storage folder: \(error.localizedDescription). Restoring the original settings also failed: \(rollbackError.localizedDescription). Runner services remain stopped.")
            }
            throw StorageMigrationError("Could not change the storage folder: \(error.localizedDescription). The original storage and runner settings have been preserved.")
        }
    }

    private func copySource(at location: URL) throws -> (directory: URL, isSymbolicLink: Bool)? {
        let values: URLResourceValues
        do { values = try location.resourceValues(forKeys: [.isSymbolicLinkKey]) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let physical = location.resolvingSymlinksInPath()
        guard try physical.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw StorageMigrationError("A work, cache, or build folder could not be accessed. Restore access to the original folder before changing storage.")
        }
        return (try physical.compilerCanonicalURL(), values.isSymbolicLink == true)
    }

    private func registrationObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StorageMigrationError("A runner registration could not be read.")
        }
        return object
    }

    private func hostedRegistrationBackups(storage: Storage, changingStorage: Bool = false) throws -> [RegistrationBackup] {
        let scan = try runnerDirectories(for: storage)
        // A runner whose folder cannot be read might use this storage, so it stops the change.
        if let unreadable = scan.unreadable.first { throw unreadable.error }
        var backups: [RegistrationBackup] = []
        for runner in scan.directories {
            let directory = runner.url
            let hosted = try runner.isHosted()
            let individual = try runner.hasIndividualService()
            guard hosted || individual else { continue }
            if individual && !changingStorage { continue }
            guard try runner.hasRegistration() else { continue }
            // Keep the original bytes: rewriting preserves unknown keys and a BOM, and rollback restores them.
            let file = runner.registrationFile
            let data = try Data(contentsOf: file)
            let object = try registrationObject(data)
            if individual {
                if hosted {
                    throw StorageMigrationError("\(directory.lastPathComponent) still has an individual runner service. Remove that service before changing the storage folder.")
                }
                if let path = object["workFolder"] as? String {
                    let managed = normalizedPathComponents(of: storage.workDirectory)
                    let work = path.hasPrefix("/") ? URL(filePath: path) : directory.appending(path: path)
                    let individual = normalizedPathComponents(of: work)
                    if individual.starts(with: managed) {
                        throw StorageMigrationError("An individual runner service uses the current storage folder. Stop and remove that service before changing the storage folder.")
                    }
                }
                continue
            }
            guard let path = object["workFolder"] as? String, path.hasPrefix("/") else {
                throw StorageMigrationError("\(directory.lastPathComponent) uses a different work folder from the one XcodeHomeRunner expects. Correct its registration before starting runner services.")
            }
            let expected = normalizedPathComponents(of: storage.workDirectory.appending(path: directory.lastPathComponent))
            let registered = normalizedPathComponents(of: URL(filePath: path))
            guard expected == registered else {
                throw StorageMigrationError("\(directory.lastPathComponent) uses a different work folder from the one XcodeHomeRunner expects. Correct its registration before starting runner services.")
            }
            backups.append(RegistrationBackup(file: file, data: data))
        }
        return backups
    }

    private func normalizedPathComponents(of url: URL) -> [String] {
        // Resolve existing prefixes before appending a missing work-folder suffix.
        url.standardizedFileURL.pathComponents.dropFirst().reduce(URL(filePath: "/")) {
            $0.appending(path: $1).resolvingSymlinksInPath()
        }.pathComponents
    }

    func validateHostedWorkDirectories(storage: Storage) throws {
        _ = try hostedRegistrationBackups(storage: storage)
    }

    private func rollBack(_ journal: MigrationJournal) throws {
        var failures: [String] = []
        for registration in journal.registrations {
            do {
                if try Data(contentsOf: registration.file) != registration.data {
                    try registration.data.write(to: registration.file, options: .atomic)
                }
            }
            catch { failures.append(error.localizedDescription) }
        }
        for name in MigrationJournal.directoryNames {
            let directory = journal.target.appending(path: name)
            do {
                guard try migrationItemExists(at: directory) else { continue }
                let token = try String(contentsOf: directory.appending(path: journal.ownershipName), encoding: .utf8)
                guard token == journal.token else {
                    throw StorageMigrationError("The destination \(name) folder could not be identified as a copy made by this installation.")
                }
                // A restart can remove a parked copy even if its marker was deleted during interrupted cleanup.
                try parkRollbackCopy(directory, in: journal.staging)
            } catch { failures.append(error.localizedDescription) }
        }
        do {
            if try migrationItemExists(at: journal.staging) { try removeOwnedCopy(at: journal.staging) }
        } catch { failures.append(error.localizedDescription) }
        do { try Storage(directory: journal.target).requireAvailableParent() }
        catch { failures.append(error.localizedDescription) }
        guard failures.isEmpty else { throw StorageMigrationError(failures.joined(separator: " ")) }
        try FileManager.default.removeItem(at: migrationRecord)
    }

    private func parkRollbackCopy(_ directory: URL, in staging: URL) throws {
        let path = staging.path(percentEncoded: false)
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: staging])
        }
        let stagingDescriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stagingDescriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: staging])
        }
        defer { close(stagingDescriptor) }
        guard renameat(AT_FDCWD, directory.path(percentEncoded: false), stagingDescriptor,
                       "rollback-\(directory.lastPathComponent)") == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: directory])
        }
    }

    private func migrationItemExists(at location: URL) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: location.path(percentEncoded: false))
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
    }

    private func removeOwnedCopy(at directory: URL) throws {
        let manager = FileManager.default
        func makeDirectoriesRemovable(at location: URL) throws {
            let values = try location.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink == false, values.isDirectory == true else { return }
            let path = location.path(percentEncoded: false)
            guard let permissions = try manager.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber else {
                throw StorageMigrationError("A copied folder's permissions could not be read for cleanup.")
            }
            try manager.setAttributes([.posixPermissions: permissions.intValue | 0o300], ofItemAtPath: path)
            for child in try manager.contentsOfDirectory(at: location, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]) {
                try makeDirectoriesRemovable(at: child)
            }
        }
        try makeDirectoriesRemovable(at: directory)
        try manager.removeItem(at: directory)
    }

    private func cleanCommittedMigration(_ journal: MigrationJournal) throws {
        for name in MigrationJournal.directoryNames {
            let token = journal.target.appending(path: name).appending(path: journal.ownershipName)
            do { try FileManager.default.removeItem(at: token) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
        }
        if try migrationItemExists(at: journal.staging) {
            try FileManager.default.removeItem(at: journal.staging)
        }
        try Storage(directory: journal.target).requireAvailableParent()
        try FileManager.default.removeItem(at: migrationRecord)
    }
}

private struct JobImageBusy: LocalizedError {
    var errorDescription: String? {
        "The macOS job disk is still in use. Close any tools using it, eject it and restart XcodeHomeRunner to move storage."
    }
}

private struct StorageMigrationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private struct StorageCommitStateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
