import CoreServices
import Darwin
import Dispatch
import Foundation
import OSLog
import Synchronization

package struct CacheVolume: Sendable {
    package static let minimumIdleTime: TimeInterval = 24 * 60 * 60
    package let available: Int64
    package let total: Int64

    package init(available: Int64, total: Int64) {
        self.available = available
        self.total = total
    }

    package static func read(_ directory: URL) throws -> CacheVolume {
        var folder = directory
        folder.removeAllCachedResourceValues()
        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        guard let available = values.volumeAvailableCapacity, let total = values.volumeTotalCapacity, total > 0 else {
            throw POSIXError(.EIO)
        }
        return CacheVolume(available: Int64(available), total: Int64(total))
    }

    package var needsCleanup: Bool { Double(available) < Double(total) * 0.30 }
    package var aboveTarget: Bool { Double(available) < Double(total) * 0.50 }
}

/// Moves retired LLVM CAS generations to a persistent queue on the same volume.
package struct CompilationCacheMaintenance: Sendable {
    private enum Store: String, CaseIterable {
        case builtin, plugin
    }

    private static let queueName = ".obsolete-generations"
    private static let deleteLock = ".maintenance-delete.lock"
    private static let logger = Logger(subsystem: "lynnpd.xcodehomerunner", category: "Compilation cache")

    let directory: URL
    private let storage: HostInstallation.Storage?
    private let report: @Sendable (String) -> Void

    package init(directory: URL, storage: HostInstallation.Storage? = nil, report: @escaping @Sendable (String) -> Void = CompilationCacheMaintenance.log) {
        self.directory = directory
        self.storage = storage
        self.report = report
    }

    package static func log(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    package func stageBeforeBuild(_ cache: URL) async {
        let namespace = cache.lastPathComponent
        guard Self.isManagedNamespace(namespace) else { return }
        let (completion, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let work = Task {
            while !Task.isCancelled {
                let completed = await withCheckedContinuation { attempt in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let root = resolvedDirectory
                        guard Self.physicalDirectory(cache.deletingLastPathComponent()).path == root.path else {
                            attempt.resume(returning: true)
                            return
                        }
                        attempt.resume(returning: stage(namespace, in: root, reportContention: false))
                    }
                }
                if completed {
                    continuation.yield(())
                    return
                }
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            }
        }
        let deadline = DispatchSource.makeTimerSource(queue: .global())
        deadline.schedule(deadline: .now() + .seconds(1))
        deadline.setEventHandler {
            report("Staging in \(namespace) did not finish within one second (1 cache). The build can proceed.")
            continuation.yield(())
        }
        deadline.resume()
        defer {
            deadline.cancel()
            work.cancel()
            continuation.finish()
        }
        var iterator = completion.makeAsyncIterator()
        _ = await iterator.next()
    }

    /// Keep the namespace leased through xcodebuild, including builds that hit every cached task.
    package func beginBuild(in cache: URL) throws -> (handle: FileHandle, finish: @Sendable () -> Void)? {
        let lease = try reserve(cache)
        lease?.recordUse()
        return lease.map { ($0.handle, $0.recordUse) }
    }

    /// A GitHub listener can run a job that never compiles or selects a different cache.
    package func reserve(_ cache: URL) throws -> (handle: FileHandle, recordUse: @Sendable () -> Void)? {
        guard Self.isManagedNamespace(cache.lastPathComponent),
              Self.physicalDirectory(cache.deletingLastPathComponent()).path == resolvedDirectory.path,
              let location = try Directory.open(cache.path, allowNonDirectory: false) else { return nil }
        while flock(location.fd, LOCK_SH) != 0 {
            if errno != EINTR { throw fileError(cache.lastPathComponent) }
        }
        let handle = location.handle
        let recordUse: @Sendable () -> Void = {
            if futimens(handle.fileDescriptor, nil) != 0 {
                report("Could not record compiler cache use: \(fileError(cache.lastPathComponent)).")
            }
        }
        return (handle, recordUse)
    }

    private static func isManagedNamespace(_ name: String) -> Bool {
        if name == "remote" { return true }
        if let id = Int(name), id > 0, name == String(id) { return true }
        let key = name.dropFirst("remote-".count)
        return name.hasPrefix("remote-") && key.utf8.count == 16
            && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // Services can have a cache root linked to another volume. Links inside that
    // configured root are unrelated to the cache layout and are not traversed.
    private var resolvedDirectory: URL { Self.physicalDirectory(directory) }

    private static func physicalDirectory(_ directory: URL) -> URL {
        // FSEvents sends physical paths, including /private for system aliases.
        guard let path = realpath(directory.path, nil) else { return directory.standardizedFileURL }
        defer { free(path) }
        return URL(filePath: String(cString: path), directoryHint: .isDirectory)
    }

    private func namespaces(in directory: URL) throws -> [String] {
        guard let root = try Directory.open(directory.path) else { return [] }
        return try root.directories().filter(Self.isManagedNamespace)
    }

    /// Watch the cache tree with one stream regardless of how many repositories the service serves.
    @concurrent package func watchForObsoleteGenerations() async {
        enum Event: Hashable, Sendable {
            case rescan
            case rootChanged
            case changed(String)
            case retry(String, Int)
        }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let pending = Mutex(Set<Event>())
        @Sendable func enqueue(_ event: Event) {
            _ = pending.withLock { $0.insert(event) }
            continuation.yield(())
        }
        let notifications = DispatchQueue(label: "lynnpd.xcodehomerunner.compilation-cache", qos: .userInitiated)
        let timer = DispatchSource.makeTimerSource(queue: notifications)
        timer.schedule(deadline: .now(), repeating: .seconds(30), leeway: .seconds(1))
        timer.setEventHandler { enqueue(.rescan) }
        timer.resume()
        var stream: FSEventStreamRef?
        var watchedDirectory: URL?
        var retrying: Set<String> = []
        let retryDelays = [10, 50, 250]

        func stopWatching() {
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
            stream = nil
        }

        defer {
            timer.cancel()
            stopWatching()
            continuation.finish()
        }

        func stageAfterChange(_ name: String, attempt: Int = 0) {
            // Recovery can notify us while it still holds its exclusive locks.
            guard !retrying.contains(name) else { return }
            let completed = withWatchdog("Staging in \(name) has taken over five minutes (1 cache).") {
                stage(name, reportContention: attempt == retryDelays.count)
            }
            guard !completed, attempt < retryDelays.count else { return }
            retrying.insert(name)
            notifications.asyncAfter(deadline: .now() + .milliseconds(retryDelays[attempt])) {
                enqueue(.retry(name, attempt + 1))
            }
        }

        func rescan() throws {
            try storage?.checkSelectedVolume()
            let directory = resolvedDirectory
            if stream == nil || watchedDirectory != directory {
                stopWatching()
                watchedDirectory = directory
                if try Directory.open(directory.path) != nil {
                    let prefix = directory.path + "/"
                    stream = CacheDirectoryEvents.observe(directory, queue: notifications) { path, flags in
                        if flags & UInt32(kFSEventStreamEventFlagRootChanged) != 0 {
                            enqueue(.rootChanged)
                        } else if flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 || path == directory.path {
                            enqueue(.rescan)
                        } else if path.hasPrefix(prefix) {
                            let parts = path.dropFirst(prefix.count).split(separator: "/", maxSplits: 3)
                            guard let part = parts.first else { return }
                            let name = String(part)
                            guard Self.isManagedNamespace(name) else { return }
                            if parts.count == 1 {
                                enqueue(.changed(name))
                            } else if Store(rawValue: String(parts[1])) != nil {
                                // Directory-level events can name either the CAS root or
                                // the generation that was just renamed.
                                if parts.count == 2 || (parts.count == 3 && Self.isGeneration(String(parts[2]))) {
                                    enqueue(.changed(name))
                                }
                            }
                        }
                    }
                    if stream == nil { report("Could not watch the compilation cache tree (1 error).") }
                }
            }
            for name in try namespaces(in: directory) { stageAfterChange(name) }
        }

        for await _ in events {
            if Task.isCancelled { break }
            let batch = pending.withLock { events in
                let batch = events
                events = []
                return batch
            }
            for event in batch {
                switch event {
                case .rescan, .rootChanged: break
                case .changed(let name):
                    stageAfterChange(name)
                case .retry(let name, let attempt):
                    retrying.remove(name)
                    stageAfterChange(name, attempt: attempt)
                }
            }
            if batch.contains(.rootChanged) { stopWatching() }
            if batch.contains(.rescan) || batch.contains(.rootChanged) {
                do { try rescan() }
                catch { report("Could not scan the compilation cache (1 error): \(error.localizedDescription).") }
            }
        }
    }

    /// Returns false when a lock is busy and an obsolete generation may still be present.
    @discardableResult
    package func stage(_ namespace: String, reportContention: Bool = true) -> Bool {
        guard Self.isManagedNamespace(namespace) else { return true }
        return stage(namespace, in: resolvedDirectory, reportContention: reportContention)
    }

    private func stage(_ namespace: String, in directory: URL, reportContention: Bool) -> Bool {
        var staged = 0
        var failures: [String] = []
        defer {
            if staged > 0 { report("Staged \(staged) obsolete generation(s) in \(namespace).") }
            if !failures.isEmpty {
                report("Staging in \(namespace) failed (\(failures.count) error(s)): \(failures.joined(separator: ", ")).")
            }
        }
        do {
            try storage?.checkSelectedVolume()
            guard let root = try Directory.open(directory.path),
                  let location = try root.open(namespace) else { return true }
            var completed = true
            for store in Store.allCases {
                do {
                    guard let cas = try location.open(store.rawValue),
                          !Self.obsolete(try cas.directories()).isEmpty else { continue }
                    try root.withDirectoryLock(LOCK_SH | LOCK_NB) {
                        try cas.withStoreLock(store, O_SHLOCK) {
                            let obsolete = Self.obsolete(try cas.directories())
                            guard !obsolete.isEmpty else { return }
                            try stage(obsolete, in: location, from: cas, retiring: true, staged: &staged, failures: &failures)
                        }
                    }
                } catch LockBusy.busy {
                    completed = false
                } catch {
                    failures.append("\(store.rawValue): \(error.localizedDescription)")
                }
            }
            if !completed, reportContention { report("Staging deferred in \(namespace) (1 cache with a busy lock).") }
            return completed
        } catch {
            failures.append(error.localizedDescription)
            return true
        }
    }

    private func stage(_ names: [String], in location: Directory, from cas: Directory, retiring: Bool = false,
                       staged: inout Int, failures: inout [String]) throws {
        if try location.open(Self.queueName, allowNonDirectory: false) == nil {
            try location.createQueue(leasedExclusively: !retiring)
        }
        guard let queue = try location.open(Self.queueName, allowNonDirectory: false) else { throw fileError(Self.queueName, code: EINVAL) }
        for name in names {
            // Rotation can retire a generation just used by a build. Start its retention period here.
            if retiring {
                do {
                    guard let generation = try cas.open(name) else { continue }
                    if futimens(generation.fd, nil) != 0 { throw fileError(name) }
                } catch {
                    failures.append(error.localizedDescription)
                    continue
                }
            }
            if renameatx_np(cas.fd, name, queue.fd, UUID().uuidString, UInt32(RENAME_EXCL)) == 0 { staged += 1 }
            else if errno != ENOENT { failures.append(fileError(name).localizedDescription) }
        }
    }

    /// The service calls this in its deletion helper, which can be interrupted between or during removals.
    /// Returns true if the coordinator should continue the same cleanup pass in the shared store.
    @discardableResult
    package func deleteStaged(reclaimIfNeeded: Bool = false,
                              volume: (URL) throws -> CacheVolume = CacheVolume.read, now: Date = .now) throws -> Bool {
        try storage?.checkSelectedVolume()
        guard let root = try Directory.open(resolvedDirectory.path) else { return false }
        do {
            return try root.withDirectoryLock(LOCK_SH | LOCK_NB) {
                try root.withLock(Self.deleteLock, O_EXLOCK) {
                    let underPressure = try reclaimIfNeeded && volume(resolvedDirectory).needsCleanup
                    let namespaces = try root.directories().filter(Self.isManagedNamespace)
                    for namespace in namespaces {
                        do {
                            guard let location = try root.open(namespace),
                                  let queue = try location.open(Self.queueName, allowNonDirectory: false) else { continue }
                            try delete(in: queue, namespace: namespace, now: now)
                        } catch {
                            report("Deletion in \(namespace) failed (1 error): \(error.localizedDescription).")
                        }
                    }
                    guard underPressure, try volume(resolvedDirectory).aboveTarget else { return false }
                    try reclaim(namespaces, in: root, volume: volume, now: now)
                    return try volume(resolvedDirectory).aboveTarget
                }
            }
        } catch LockBusy.busy {
            report("Deletion deferred (1 cache root with a busy delete lock).")
            return false
        }
    }

    private func reclaim(_ namespaces: [String], in root: Directory,
                         volume: (URL) throws -> CacheVolume, now: Date) throws {
        // Do not discard a cache between two steps of a job. Existing generations
        // may have been written more recently than the namespace was created.
        let cutoff = now.addingTimeInterval(-CacheVolume.minimumIdleTime)
        func lastUse(_ location: Directory, _ cas: Directory) throws -> Date? {
            let generations = try cas.directories().filter(Self.isGeneration)
            guard !generations.isEmpty else { return nil }
            var latest = try location.modified()
            for name in generations {
                if let generation = try cas.open(name) {
                    latest = max(latest, try generation.modified())
                }
            }
            return latest
        }
        var candidates: [(name: String, store: Store, last: Date)] = []
        for name in namespaces {
            for store in Store.allCases {
                do {
                    guard let location = try root.open(name), let cas = try location.reclaimableStore(store),
                          let last = try lastUse(location, cas), last <= cutoff else { continue }
                    candidates.append((name, store, last))
                } catch { report("Could not inspect compiler cache \(name)/\(store.rawValue): \(error.localizedDescription)") }
            }
        }
        for (name, store, _) in candidates.sorted(by: { $0.last < $1.last }) {
            guard try volume(resolvedDirectory).aboveTarget else { break }
            do {
                guard let location = try root.open(name), let cas = try location.reclaimableStore(store) else { continue }
                try location.withDirectoryLock(LOCK_EX | LOCK_NB) {
                    try cas.withStoreLock(store, O_EXLOCK) {
                        guard let last = try lastUse(location, cas), last <= cutoff else { return }
                        var failures: [String] = []
                        var staged = 0
                        try stage(cas.directories().filter(Self.isGeneration), in: location,
                                  from: cas, staged: &staged, failures: &failures)
                        if !failures.isEmpty { report("Could not stage \(failures.count) generations in \(name): \(failures.joined(separator: ", "))") }
                    }
                }
                if let queue = try location.open(Self.queueName, allowNonDirectory: false) {
                    try delete(in: queue, namespace: name, now: now)
                }
            } catch LockBusy.busy {
                continue
            } catch { report("Could not reclaim compiler cache \(name)/\(store.rawValue): \(error.localizedDescription)") }
        }
    }

    private func delete(in queue: Directory, namespace: String, now: Date) throws {
        let device = try Directory.info(queue.fd).st_dev
        var deleted = 0
        var failures = DeletionFailures()
        for entry in try queue.directories() {
            let previousFailures = failures.count
            do {
                // Removing a child changes its parent's mtime. Record eligibility in the
                // queued name before the first unlink so an interrupted deletion can resume.
                let prefix = "deleting-"
                let started = entry.hasPrefix(prefix)
                let id = started ? String(entry.dropFirst(prefix.count)) : entry
                guard UUID(uuidString: id)?.uuidString == id else { continue }
                let name = prefix + id
                if !started {
                    guard let item = try queue.open(entry),
                          try now.timeIntervalSince(item.modified()) >= CacheVolume.minimumIdleTime else { continue }
                    if renameatx_np(queue.fd, entry, queue.fd, name, UInt32(RENAME_EXCL)) != 0 {
                        if errno == ENOENT { continue }
                        throw fileError(entry)
                    }
                }
                try withWatchdog("Deletion in \(namespace) has taken over five minutes (1 generation, \(name)).") {
                    try name.withCString {
                        try Directory.removeTree($0, in: queue.fd, device: device, failures: &failures)
                    }
                }
            } catch {
                failures.record(error)
            }
            if failures.count == previousFailures { deleted += 1 }
        }
        if deleted > 0 { report("Deleted \(deleted) obsolete generation(s) in \(namespace).") }
        if let first = failures.first {
            report("Deletion in \(namespace) failed (\(failures.count) error(s)). First error: \(first.localizedDescription).")
        }
    }

    private struct DeletionFailures {
        private(set) var count = 0
        private(set) var first: Error?

        mutating func record(_ error: Error) {
            count += 1
            if first == nil { first = error }
        }
    }

    private func withWatchdog<Result>(_ message: String, _ body: () throws -> Result) rethrows -> Result {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + .seconds(300))
        timer.setEventHandler { report(message) }
        timer.resume()
        defer { timer.cancel() }
        return try body()
    }

    /// Storage is prepared before the new service starts maintenance. Also fence a CLI
    /// or deletion helper that was still running after the old service stopped.
    package static func copyCache(from source: URL, to destination: URL) throws {
        guard let root = try Directory.open(source.path) else { throw fileError("CompilationCache", code: ENOENT) }
        try root.withDirectoryLock(LOCK_EX) {
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    private static func obsolete(_ names: [String]) -> [String] {
        let generations = names.compactMap { name in
            generationNumber(name).map { (number: $0, name: name) }
        }.sorted { $0.number < $1.number }
        return generations.dropLast(2).map(\.name) + names.filter(isCorruptGeneration)
    }

    private static func isGeneration(_ name: String) -> Bool {
        generationNumber(name) != nil || isCorruptGeneration(name)
    }

    private static func isCorruptGeneration(_ name: String) -> Bool {
        let parts = name.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "corrupt",
              let attempt = UInt(parts[1]), attempt < 100, parts[1] == String(attempt) else { return false }
        return generationNumber(String(parts[2])) != nil
    }

    private static func generationNumber(_ name: String) -> UInt64? {
        guard name.hasPrefix("v1."), let number = UInt64(name.dropFirst(3)), name == "v1.\(number)" else { return nil }
        return number
    }

    private enum LockBusy: Error { case busy }

    // Resolve each folder from its open parent so a symlink cannot redirect maintenance.
    private struct Directory {
        let handle: FileHandle
        var fd: Int32 { handle.fileDescriptor }

        static func open(_ name: String, in parent: Int32 = AT_FDCWD, allowNonDirectory: Bool = true) throws -> Directory? {
            let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if descriptor < 0 {
                let code = errno
                if code == ENOENT || (allowNonDirectory && (code == ENOTDIR || code == ELOOP)) { return nil }
                throw fileError(name, code: code)
            }
            return Directory(handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
        }

        func open(_ name: String, allowNonDirectory: Bool = true) throws -> Directory? {
            try Self.open(name, in: fd, allowNonDirectory: allowNonDirectory)
        }

        func directories() throws -> [String] {
            var names: [String] = []
            try Self.withEntries(in: fd) { name, _ in
                guard let name = String(validatingCString: name) else { return }
                var info = stat()
                if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    if info.st_mode & S_IFMT == S_IFDIR { names.append(name) }
                } else if errno != ENOENT {
                    throw fileError("directory entry")
                }
            }
            return names
        }

        func modified() throws -> Date {
            let time = try Self.info(fd).st_mtimespec
            return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        }

        static func info(_ descriptor: Int32) throws -> stat {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw fileError("directory") }
            return info
        }

        // Keep every lookup relative to an open parent and stream entries so a
        // flat generation with millions of files uses bounded memory.
        static func removeTree(_ name: UnsafePointer<CChar>, in parent: Int32, device: dev_t,
                               failures: inout DeletionFailures) throws {
            let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else {
                if errno == ENOENT { return }
                throw fileError("staged directory")
            }
            defer { close(descriptor) }
            let opened = try info(descriptor)
            guard opened.st_dev == device else { throw fileError("staged directory", code: EXDEV) }
            let previousFailures = failures.count
            try withEntries(in: descriptor) { child, type in
                do {
                    if try isDirectory(child, type: type, in: descriptor) {
                        try removeTree(child, in: descriptor, device: device, failures: &failures)
                    } else if unlinkat(descriptor, child, 0) != 0, errno != ENOENT {
                        throw fileError("staged entry")
                    }
                } catch {
                    failures.record(error)
                }
            }
            guard failures.count == previousFailures else { return }
            var current = stat()
            if fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return }
                throw fileError("staged directory")
            }
            guard current.st_dev == opened.st_dev, current.st_ino == opened.st_ino else {
                throw fileError("staged directory", code: ESTALE)
            }
            if unlinkat(parent, name, AT_REMOVEDIR) != 0, errno != ENOENT {
                throw fileError("staged directory")
            }
        }

        private static func isDirectory(_ name: UnsafePointer<CChar>, type: UInt8, in parent: Int32) throws -> Bool {
            if type != DT_UNKNOWN { return type == DT_DIR }
            var info = stat()
            if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                return info.st_mode & S_IFMT == S_IFDIR
            }
            if errno == ENOENT { return false }
            throw fileError("staged entry")
        }

        private static func withEntries(in descriptor: Int32, _ visit: (UnsafePointer<CChar>, UInt8) throws -> Void) throws {
            // Use a fresh descriptor so each scan starts at the beginning.
            let scan = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard scan >= 0 else { throw fileError("directory") }
            guard let stream = fdopendir(scan) else {
                let error = fileError("directory")
                close(scan)
                throw error
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw fileError("directory") }
                    return
                }
                try withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                    guard let name = bytes.bindMemory(to: CChar.self).baseAddress,
                          strcmp(name, ".") != 0, strcmp(name, "..") != 0 else { return }
                    try visit(name, entry.pointee.d_type)
                }
            }
        }

        func withDirectoryLock<Result>(_ operation: Int32, _ body: () throws -> Result) throws -> Result {
            while flock(fd, operation) != 0 {
                let code = errno
                if code == EWOULDBLOCK { throw LockBusy.busy }
                if code != EINTR { throw fileError("CompilationCache", code: code) }
            }
            defer { flock(fd, LOCK_UN) }
            return try body()
        }

        // The namespace mtime records the last build. Only restore it while
        // holding the exclusive lease so we never undo a concurrent recordUse().
        func createQueue(leasedExclusively: Bool) throws {
            func create(preserveAge: Bool) throws {
                let original = preserveAge ? try Self.info(fd) : nil
                guard mkdirat(fd, CompilationCacheMaintenance.queueName, 0o700) == 0 else {
                    if errno == EEXIST { return }
                    throw fileError(CompilationCacheMaintenance.queueName)
                }
                if let original, futimens(fd, [original.st_atimespec, original.st_mtimespec]) != 0 {
                    throw fileError(CompilationCacheMaintenance.queueName)
                }
            }
            if leasedExclusively { return try create(preserveAge: true) }
            do {
                try withDirectoryLock(LOCK_EX | LOCK_NB) { try create(preserveAge: true) }
            } catch LockBusy.busy {
                try withDirectoryLock(LOCK_SH | LOCK_NB) { try create(preserveAge: false) }
            }
        }

        func reclaimableStore(_ store: Store) throws -> Directory? {
            guard let cas = try open(store.rawValue), try cas.hasMarker("lock") else { return nil }
            if store == .builtin, try !cas.hasMarker("v1.validation") { return nil }
            return cas
        }

        private func hasMarker(_ name: String) throws -> Bool {
            var info = stat()
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return false }
                throw fileError(name)
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw fileError(name, code: EINVAL) }
            return true
        }

        // LLVM recovery takes validation before the CAS lock. A remote plugin store
        // can have only the CAS lock. Do not create a validation marker there.
        func withStoreLock(_ store: Store, _ kind: Int32, _ body: () throws -> Void) throws {
            if store == .plugin {
                guard try hasMarker("lock") else { return }
                if try !hasMarker("v1.validation") {
                    try withLock("lock", kind, body)
                    return
                }
            }
            try withLock("v1.validation", kind) {
                try withLock("lock", kind, body)
            }
        }

        func withLock<Result>(_ name: String, _ kind: Int32, _ body: () throws -> Result) throws -> Result {
            let flags = O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | kind
            let descriptor = openat(fd, name, flags, 0o600)
            if descriptor < 0, errno == EWOULDBLOCK { throw LockBusy.busy }
            guard descriptor >= 0 else { throw fileError(name) }
            defer {
                // A concurrent process launch can retain the open file description until exec.
                flock(descriptor, LOCK_UN)
                close(descriptor)
            }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw fileError(name) }
            guard info.st_mode & S_IFMT == S_IFREG else { throw fileError(name, code: EINVAL) }
            return try body()
        }
    }
}

private final class CacheDirectoryEvents {
    let receive: @Sendable (String, FSEventStreamEventFlags) -> Void

    init(receive: @escaping @Sendable (String, FSEventStreamEventFlags) -> Void) {
        self.receive = receive
    }

    static func observe(_ directory: URL, queue: DispatchQueue,
                        receive: @escaping @Sendable (String, FSEventStreamEventFlags) -> Void) -> FSEventStreamRef? {
        let events = CacheDirectoryEvents(receive: receive)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(events).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                return UnsafeRawPointer(Unmanaged<CacheDirectoryEvents>.fromOpaque(pointer).retain().toOpaque())
            },
            release: { pointer in
                if let pointer { Unmanaged<CacheDirectoryEvents>.fromOpaque(pointer).release() }
            },
            copyDescription: nil
        )
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let events = Unmanaged<CacheDirectoryEvents>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue()
            for index in 0..<count {
                if let path = paths[index] as? String { events.receive(path, flags[index]) }
            }
        }
        let stream = withExtendedLifetime(events) {
            FSEventStreamCreate(nil, callback, &context, [directory.path] as CFArray, UInt64(kFSEventStreamEventIdSinceNow), 0.02, flags)
        }
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return stream
    }
}

private func fileError(_ name: String, code: Int32 = errno) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: name])
}
