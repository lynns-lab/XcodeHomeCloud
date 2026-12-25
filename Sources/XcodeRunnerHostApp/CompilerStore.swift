import CompilerCacheKit
import CryptoKit
import Darwin
import Foundation
import OSLog
import SQLite3
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// Scope is fixed by the coordinator before a job receives its cache socket.
struct CompilerScope: Codable, Hashable, Sendable {
    let repository: Int
    let owner: Int
    let isPublic: Bool
    var folder: String { isPublic ? "Public" : "Private" }
    var filename: String { "\(owner)-\(repository).sqlite" }
}

/// One database per repository lets cleanup release space without rewriting live compiler objects
/// or creating a large rollback journal on a nearly full disk.
actor CompilerStore {
    static let log = Logger(subsystem: "lynnpd.xcodehomerunner", category: "Shared compiler cache")
    @TaskLocal static var lookupStartedAt: ContinuousClock.Instant?
    static let lookupTimeout = CompilerService.lookupTimeout
    static let coordinatorTimeout = CompilerService.coordinatorTimeout
    static let diskTimeout = (lookupTimeout - coordinatorTimeout) / 2
    private let storage: HostInstallation.Storage
    private let volume: @Sendable (URL) throws -> CacheVolume
    private var lastUse: [String: Date] = [:]
    private static let applicationID: Int32 = 0x58484343 // XHCC
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(storage: HostInstallation.Storage, volume: @escaping @Sendable (URL) throws -> CacheVolume = CacheVolume.read) {
        self.storage = storage
        self.volume = volume
    }

    private func folder(_ visibility: String, write: Bool, in location: HostInstallation.Storage? = nil) throws -> (url: URL, device: dev_t)? {
        let storage = location ?? self.storage
        try storage.checkSelectedVolume()
        // An installation may link its cache root to another volume. Do not follow links below that root.
        let root = storage.compilationCacheDirectory
        if write, mkdir(root.path, 0o700) != 0 && errno != EEXIST {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        guard let resolved = realpath(root.path, nil) else {
            if !write && errno == ENOENT { return nil }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { free(resolved) }
        var folder = URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
        var info = stat()
        for component in ["Shared", visibility] {
            folder.append(component: component)
            if write, mkdir(folder.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            guard lstat(folder.path, &info) == 0 else {
                if !write && errno == ENOENT { return nil }
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw HostSettingsError("Unexpected link inside CompilationCache.") }
        }
        return (folder, info.st_dev)
    }

    private func file(for scope: CompilerScope, from pairing: UUID?, write: Bool) throws -> URL? {
        let directory = try folder(scope.folder, write: write)?.url
        // A runner can change coordinators or become a coordinator itself. Its local copies
        // must never turn into authoritative databases or follow a new pairing.
        let prefix = pairing.map { $0.uuidString + "." } ?? ""
        return directory?.appending(component: prefix + scope.filename)
    }

    private func database<T>(_ scope: CompilerScope, from pairing: UUID? = nil, write: Bool,
                             _ body: (OpaquePointer) throws -> T) throws -> T? {
        guard let file = try file(for: scope, from: pairing, write: write) else { return nil }
        let directory = file.deletingLastPathComponent()
        var info = stat()
        let exists = lstat(file.path, &info) == 0
        if !exists {
            guard errno == ENOENT else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            if !write { return nil }
        }
        if exists {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
                throw HostSettingsError("Unexpected shared cache file.")
            }
        }
        if write, try volume(directory).available < RunnerStorageSample.lowSpaceBytes { throw POSIXError(.ENOSPC) }
        if !exists { try createDatabase(at: file) }
        do {
            let result = try connected(to: file, create: false) { db in
                guard try isCache(db) else { throw HostSettingsError("Unexpected file in the shared compiler cache.") }
                return try body(db)
            }
            // A read-only hit must also survive a restart in the eviction order.
            if utimensat(AT_FDCWD, file.path, nil, AT_SYMLINK_NOFOLLOW) != 0 {
                lastUse[file.path] = Date()
                Self.log.notice("Could not persist the last use of a shared compiler cache.")
            }
            return result
        } catch is CorruptDatabase {
            // Only SQLite's explicit corruption result warrants retiring a marked cache.
            try discard(file)
            Self.log.notice("Retired a damaged shared compiler database.")
            if write { throw Incomplete() }
            return nil
        }
    }

    private func createDatabase(at file: URL) throws {
        // A partial schema or an unmarked file must never occupy a repository's live path.
        let files = FileManager.default
        let temporary = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true)
        defer {
            do { try files.removeItem(at: temporary) }
            catch { Self.log.notice("Failed to clean up the temporary compiler database directory.") }
        }
        // The replacement directory can use /var while SQLite refuses to traverse symlinks.
        guard let physical = realpath(temporary.path, nil) else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { free(physical) }
        let staged = URL(filePath: String(cString: physical), directoryHint: .isDirectory).appending(component: file.lastPathComponent)
        try connected(to: staged, create: true) { db in
            try execute(db, """
                PRAGMA application_id=\(Self.applicationID);
                CREATE TABLE entries (
                    owner INTEGER, repository INTEGER, kind INTEGER, digest BLOB, payload BLOB, inserted INTEGER,
                    PRIMARY KEY(owner,repository,kind,digest)
                ) WITHOUT ROWID;
                """)
        }
        guard renamex_np(staged.path, file.path, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    private func connected<T>(to file: URL, create: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        var connection: OpaquePointer?
        // The first lookup after a crash may have to roll back SQLite's hot journal.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | (create ? SQLITE_OPEN_CREATE : 0)
        let code = sqlite3_open_v2(file.path, &connection, flags, nil)
        defer { sqlite3_close(connection) }
        guard code == SQLITE_OK, let connection else { throw HostSettingsError("Cannot open the shared compiler cache (\(code)).") }
        sqlite3_busy_timeout(connection, 500)
        return try body(connection)
    }

    private func isCache(_ db: OpaquePointer) throws -> Bool {
        try statement(db, "PRAGMA application_id") { query in
            sqlite3_step(query) == SQLITE_ROW && sqlite3_column_int(query, 0) == Self.applicationID
        }
    }

    private func discard(_ file: URL, in location: HostInstallation.Storage? = nil) throws {
        // Recheck the database marker before unlinking. The actor serializes this with every lookup and upload.
        try (location ?? storage).checkSelectedVolume()
        var db: OpaquePointer?
        let code = sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard code == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw HostSettingsError("Could not reopen the compiler cache (\(code)).")
        }
        let managed: Bool
        do {
            defer { sqlite3_close(db) }
            managed = try isCache(db)
        }
        guard managed else { return }
        guard unlink(file.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        lastUse[file.path] = nil
    }

    func cleanIfNeeded(at now: Date = Date(), continuing: Bool = false, copiesOnly: Bool = false,
                       standalone: HostInstallation.Storage? = nil) throws {
        var candidates: [(file: URL, last: Date, storage: HostInstallation.Storage, device: dev_t)] = []
        var reclaiming = Set<dev_t>()
        func collect(in location: HostInstallation.Storage, copiesOnly: Bool, continuing: Bool) throws {
            try Task.checkCancellation()
            try location.checkSelectedVolume()
            if continuing {
                var root = stat()
                guard stat(location.compilationCacheDirectory.path, &root) == 0 else {
                    if errno == ENOENT { return }
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
                reclaiming.insert(root.st_dev)
            }
            for visibility in copiesOnly ? ["Public"] : ["Public", "Private"] {
                guard let (directory, device) = try folder(visibility, write: false, in: location) else { continue }
                let space = try volume(directory)
                if space.needsCleanup { reclaiming.insert(device) }
                guard (reclaiming.contains(device) && space.aboveTarget)
                    || space.available < RunnerStorageSample.lowSpaceBytes else { continue }
                let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                for file in urls {
                    try Task.checkCancellation()
                    let parts = file.lastPathComponent.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
                    let copy = visibility == "Public" && parts.count == 2 && UUID(uuidString: String(parts[0])) != nil
                    let name = copy ? String(parts[1]) : file.lastPathComponent
                    guard (!copiesOnly || copy), name.wholeMatch(of: /[0-9]+-[0-9]+\.sqlite/) != nil else { continue }
                    var info = stat()
                    guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else { continue }
                    let date = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
                    let last = max(lastUse[file.path] ?? date, date)
                    if now.timeIntervalSince(last) >= CacheVolume.minimumIdleTime {
                        candidates.append((file, last, location, device))
                    }
                }
            }
        }

        // Standalone VM service can precede the selection of a build volume. Reclaim
        // the oldest entries across both locations, checking the target on each disk.
        var failure: (any Error)?
        do { try collect(in: storage, copiesOnly: copiesOnly, continuing: continuing) }
        catch is CancellationError { throw CancellationError() }
        catch { failure = error }
        if let standalone, standalone.directory.path != storage.directory.path {
            do { try collect(in: standalone, copiesOnly: true, continuing: false) }
            catch is CancellationError { throw CancellationError() }
            catch { failure = failure ?? error }
        }
        for entry in candidates.sorted(by: { $0.last < $1.last }) {
            try Task.checkCancellation()
            do {
                let space = try volume(entry.file.deletingLastPathComponent())
                guard (reclaiming.contains(entry.device) && space.aboveTarget)
                    || space.available < RunnerStorageSample.lowSpaceBytes else { continue }
                try Task.checkCancellation()
                try discard(entry.file, in: entry.storage)
            } catch is CancellationError { throw CancellationError() }
            catch {
                Self.log.notice("Could not reclaim a shared compiler cache. Will retry on the next storage check.")
            }
        }
        if let failure { throw failure }
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure(db) }
    }

    private struct CorruptDatabase: Error {}

    private func failure(_ db: OpaquePointer) -> any Error {
        if sqlite3_errcode(db) == SQLITE_CORRUPT { return CorruptDatabase() }
        return HostSettingsError("Shared compiler cache I/O failed (\(sqlite3_errcode(db))).")
    }

    private func statement<T>(_ db: OpaquePointer, _ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var raw: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &raw, nil) == SQLITE_OK, let raw else { throw failure(db) }
        defer { sqlite3_finalize(raw) }
        return try body(raw)
    }

    private func bind(_ query: OpaquePointer, scope: CompilerScope, key: CacheKey) throws {
        sqlite3_reset(query)
        sqlite3_bind_int64(query, 1, Int64(scope.owner))
        sqlite3_bind_int64(query, 2, Int64(scope.repository))
        sqlite3_bind_int(query, 3, key.kind == .object ? 1 : 0)
        guard key.digest.withUnsafeBytes({ sqlite3_bind_blob(query, 4, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK else {
            throw POSIXError(.ENOMEM)
        }
    }

    func read(_ key: CacheKey, in scope: CompilerScope, from pairing: UUID? = nil) throws -> Data? {
        try Task.checkCancellation()
        let value = try database(scope, from: pairing, write: false) { db -> Data? in
            try statement(db, "SELECT payload FROM entries WHERE owner=? AND repository=? AND kind=? AND digest=?") { query -> Data? in
                func payload(_ key: CacheKey) throws -> Data? {
                    try bind(query, scope: scope, key: key)
                    let step = sqlite3_step(query)
                    if step == SQLITE_DONE { return nil }
                    guard step == SQLITE_ROW else { throw failure(db) }
                    guard let pointer = sqlite3_column_blob(query, 0) else { return Data() }
                    return Data(bytes: pointer, count: Int(sqlite3_column_bytes(query, 0)))
                }
                guard let value = try payload(key) else { return nil }
                // A previous guest may have stopped after fetching the action but before
                // fetching all its outputs. Ask the coordinator for its current action in that case.
                if pairing != nil, key.kind == .action {
                    guard var needed = try? key.references(in: Data(value.dropFirst(SHA256.byteCount))) else {
                        throw CorruptDatabase()
                    }
                    var seen = Set<CacheKey>()
                    while let object = needed.popLast() {
                        try Task.checkCancellation()
                        guard seen.insert(object).inserted else { continue }
                        guard let data = try payload(object) else { return nil }
                        guard object.accepts(data), let children = try? object.references(in: data) else {
                            throw CorruptDatabase()
                        }
                        needed.append(contentsOf: children)
                    }
                }
                return value
            }
        } ?? nil
        guard let value else { return nil }
        switch key.kind {
        case .object:
            if key.accepts(value) { return value }
        case .action:
            // Action keys identify inputs, so the result needs its own integrity check.
            let payload = Data(value.dropFirst(SHA256.byteCount))
            if key.accepts(payload), SHA256.hash(data: payload).elementsEqual(value.prefix(SHA256.byteCount)) {
                return payload
            }
        }
        // Objects can have transitive dependants. Retire the affected repository together,
        // so a rebuilt action can point to a different object.
        if let file = try file(for: scope, from: pairing, write: false) {
            try discard(file)
        }
        return nil
    }

    func readForRunner(_ key: CacheKey, in scope: CompilerScope, hasObject: Bool?) throws -> CompilerReply {
        let data = try read(key, in: scope)
        // Only a verified object is identified by its bytes. Action keys
        // identify inputs, so they always need the coordinator's result.
        if hasObject == true, key.kind == .object, data != nil { return .objectPresent }
        return .data(data)
    }

    /// Only replies from the coordinator enter this Mac's copy. Each guest has its own
    /// overlay and still needs a new grant. Missing objects are fetched independently.
    nonisolated func publicReader(in scope: CompilerScope, from pairing: UUID, canContribute: Bool = false,
                                  fetch: @escaping @Sendable (CacheKey, Data?) async throws -> Data?) -> @Sendable (CacheKey) async throws -> Data? {
        guard scope.isPublic else { return { try await fetch($0, nil) } }
        // The store actor serializes the disk work for a group. Bypass the
        // local copy only while an earlier operation has overrun its deadline.
        let access = Mutex((pending: [UUID: ContinuousClock.Instant](), read: true, write: true))
        @Sendable func local(
            until deadline: ContinuousClock.Instant, write: Bool,
            _ operation: @escaping @Sendable (isolated CompilerStore) throws -> Data?
        ) async throws -> Data? {
            try Task.checkCancellation()
            let id = UUID()
            let now = HostLink.clock.now
            guard now < deadline, access.withLock({ state in
                guard state.read, !write || state.write,
                      !state.pending.values.contains(where: { $0 <= now }) else { return false }
                state.pending[id] = deadline
                return true
            }) else { return nil }
            do {
                return try await self.onDisk(until: deadline) { store in
                    defer { access.withLock { $0.pending[id] = nil } }
                    try Task.checkCancellation()
                    return try operation(store)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as POSIXError where error.code == .ETIMEDOUT {
                return nil
            } catch {
                try Task.checkCancellation()
                access.withLock { state in
                    if write { state.write = false } else { state.read = false }
                }
                Self.log.notice("Public runner cache \(write ? "write" : "read") failed. Using the coordinator for this job.")
                return nil
            }
        }
        return { key in
            // Budget reads before the coordinator request and writes after its
            // response. Both share the time already spent waiting for admission.
            let started = Self.lookupStartedAt ?? HostLink.clock.now
            // A contributor must see coordinator misses even when this Mac has a copy.
            // Only content-addressed objects can be confirmed without transferring them.
            let copy: Data?
            if !canContribute || key.kind == .object {
                copy = try await local(until: started + Self.diskTimeout, write: false) { store in
                    try store.read(key, in: scope, from: pairing)
                }
                if !canContribute, let copy { return copy }
            } else { copy = nil }
            try Task.checkCancellation()
            guard let value = try await fetch(key, copy) else { return nil }
            if let copy, copy == value { return copy }
            guard key.accepts(value) else { return nil }
            let writeDeadline = min(HostLink.clock.now + Self.diskTimeout, started + Self.lookupTimeout - Self.diskTimeout)
            _ = try await local(until: writeDeadline, write: true) { store in
                try store.saveCopy(value, for: key, in: scope, from: pairing)
                return nil
            }
            return value
        }
    }

    // Synchronous disk I/O can hold the store actor even after cancellation. A task
    // group would delay both coordinator lookups and shutdown during cleanup.
    nonisolated func onDisk<Value: Sendable>(
        until deadline: ContinuousClock.Instant? = nil, _ operation: @escaping @Sendable (isolated CompilerStore) throws -> Value
    ) async throws -> Value {
        let (result, reply) = AsyncThrowingStream<Value, any Error>.makeStream()
        let work = Task {
            do {
                reply.yield(try await operation(self))
                reply.finish()
            } catch { reply.finish(throwing: error) }
        }
        let timeout = deadline.map { limit in
            Task {
                do { try await HostLink.clock.sleep(until: limit, tolerance: nil) } catch { return }
                reply.finish(throwing: POSIXError(.ETIMEDOUT))
            }
        }
        defer {
            work.cancel()
            timeout?.cancel()
        }
        for try await value in result { return value }
        throw CancellationError()
    }

    private func saveCopy(_ value: Data, for key: CacheKey, in scope: CompilerScope, from pairing: UUID) throws {
        try Task.checkCancellation()
        try database(scope, from: pairing, write: true) { db in
            try insert([key: value], into: db, in: scope, replacing: true)
        }
    }

    func missing(_ keys: Set<CacheKey>, in scope: CompilerScope) throws -> Set<CacheKey> {
        guard !keys.isEmpty else { return [] }
        // Check before requesting any bytes from the runner. Commit checks again after the transfer.
        guard let directory = try folder(scope.folder, write: true)?.url,
              try volume(directory).available >= RunnerStorageSample.lowSpaceBytes else { throw POSIXError(.ENOSPC) }
        return try database(scope, write: false) { db in
            try statement(db, "SELECT 1 FROM entries WHERE owner=? AND repository=? AND kind=? AND digest=?") { query in
                try keys.filter { key in
                    try bind(query, scope: scope, key: key)
                    let step = sqlite3_step(query)
                    guard step == SQLITE_ROW || step == SQLITE_DONE else { throw failure(db) }
                    return step == SQLITE_DONE
                }
            }
        } ?? keys
    }

    private struct Incomplete: Error {}

    /// Normally the batch costs one transaction. Split it only if a contribution cannot be materialized.
    func commit(_ entries: [CacheKey: Data], jobs: [Set<CacheKey>], in scope: CompilerScope) throws -> Int {
        let keys = jobs.reduce(into: Set<CacheKey>()) { $0.formUnion($1) }
        do {
            try commit(entries.filter { keys.contains($0.key) }, expecting: keys, in: scope)
            return 0
        } catch is Incomplete {
            if jobs.count == 1 { return 1 }
            var rejected = 0
            for job in jobs {
                try Task.checkCancellation()
                var values: [CacheKey: Data] = [:]
                for key in job { values[key] = entries[key] }
                do { try commit(values, expecting: job, in: scope) }
                catch is Incomplete { rejected += 1 }
            }
            return rejected
        }
    }

    func commit(_ entries: [CacheKey: Data], expecting manifest: Set<CacheKey>, in scope: CompilerScope) throws {
        if entries.isEmpty {
            guard try missing(manifest, in: scope).isEmpty else { throw Incomplete() }
            return
        }
        guard entries.allSatisfy({ manifest.contains($0.key) && $0.key.accepts($0.value) }) else {
            throw Incomplete()
        }
        var required = manifest
        do {
            for (key, bytes) in entries { required.formUnion(try key.references(in: bytes)) }
        } catch {
            throw Incomplete()
        }
        try database(scope, write: true) { db in
            try execute(db, "BEGIN IMMEDIATE")
            // SQLite rolls back an unfinished transaction when the connection closes.
            try insert(entries, into: db, in: scope)
            // A concurrent eviction during upload must not leave lookup keys pointing at missing objects.
            try statement(db, "SELECT 1 FROM entries WHERE owner=? AND repository=? AND kind=? AND digest=?") { query in
                for key in required where entries[key] == nil {
                    try bind(query, scope: scope, key: key)
                    let result = sqlite3_step(query)
                    if result == SQLITE_DONE { throw Incomplete() }
                    guard result == SQLITE_ROW else { throw failure(db) }
                }
            }
            try execute(db, "COMMIT")
        }
    }

    private func insert(_ entries: [CacheKey: Data], into db: OpaquePointer, in scope: CompilerScope, replacing: Bool = false) throws {
        let conflict = replacing ? """
            DO UPDATE SET payload=excluded.payload, inserted=excluded.inserted
            WHERE entries.payload IS NOT excluded.payload
            """ : "DO NOTHING"
        let sql = "INSERT INTO entries VALUES (?,?,?,?,?,unixepoch()) ON CONFLICT(owner,repository,kind,digest) \(conflict)"
        try statement(db, sql) { query in
            for (key, payload) in entries {
                try Task.checkCancellation()
                let data = key.kind == .action ? Data(SHA256.hash(data: payload)) + payload : payload
                try bind(query, scope: scope, key: key)
                guard data.withUnsafeBytes({ sqlite3_bind_blob(query, 5, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK,
                      sqlite3_step(query) == SQLITE_DONE else { throw failure(db) }
            }
        }
    }
}
