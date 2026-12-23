import CompilerCacheKit
import CryptoKit
import Darwin
import Foundation
import OSLog
import SQLite3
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
    static let batchInterval: TimeInterval = 600
    private let storage: HostInstallation.Storage
    private let volume: @Sendable (URL) throws -> CacheVolume
    private var lastUse: [String: Date] = [:]
    private static let applicationID: Int32 = 0x58484343 // XHCC
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(storage: HostInstallation.Storage, volume: @escaping @Sendable (URL) throws -> CacheVolume = CacheVolume.read) {
        self.storage = storage
        self.volume = volume
    }

    private func folder(_ visibility: String, write: Bool) throws -> URL? {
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
        for component in ["Shared", visibility] {
            folder.append(component: component)
            if write, mkdir(folder.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            var info = stat()
            guard lstat(folder.path, &info) == 0 else {
                if !write && errno == ENOENT { return nil }
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw HostSettingsError("Unexpected link inside CompilationCache.") }
        }
        return folder
    }

    private func database<T>(_ scope: CompilerScope, write: Bool, _ body: (OpaquePointer) throws -> T) throws -> T? {
        guard let directory = try folder(scope.folder, write: write) else { return nil }
        let file = directory.appending(component: scope.filename)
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

    private func discard(_ file: URL) throws {
        // Recheck the database marker before unlinking. The actor serializes this with every lookup and upload.
        try storage.checkSelectedVolume()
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

    func cleanIfNeeded(at now: Date = Date(), continuing: Bool = false) throws {
        let folders = try ["Public", "Private"].compactMap { try folder($0, write: false) }
        var candidates: [(URL, Date)] = []
        var reclaiming = continuing
        for directory in folders {
            let space = try volume(directory)
            if space.needsCleanup { reclaiming = true }
            guard (reclaiming && space.aboveTarget) || space.available < RunnerStorageSample.lowSpaceBytes else { continue }
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in urls where file.lastPathComponent.wholeMatch(of: /[0-9]+-[0-9]+\.sqlite/) != nil {
                var info = stat()
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else { continue }
                let date = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
                let last = max(lastUse[file.path] ?? date, date)
                if now.timeIntervalSince(last) >= CacheVolume.minimumIdleTime {
                    candidates.append((file, last))
                }
            }
        }
        for (file, _) in candidates.sorted(by: { $0.1 < $1.1 }) {
            try Task.checkCancellation()
            let directory = file.deletingLastPathComponent()
            let space = try volume(directory)
            guard (reclaiming && space.aboveTarget) || space.available < RunnerStorageSample.lowSpaceBytes else { continue }
            do { try discard(file) }
            catch { Self.log.notice("Could not reclaim a shared compiler cache. Will retry on the next storage check.") }
        }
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

    func read(_ key: CacheKey, in scope: CompilerScope) throws -> Data? {
        let value = try database(scope, write: false) { db -> Data? in
            try statement(db, "SELECT payload FROM entries WHERE owner=? AND repository=? AND kind=? AND digest=?") { query in
                try bind(query, scope: scope, key: key)
                let step = sqlite3_step(query)
                if step == SQLITE_DONE { return nil }
                guard step == SQLITE_ROW else { throw failure(db) }
                guard let pointer = sqlite3_column_blob(query, 0) else { return Data() }
                return Data(bytes: pointer, count: Int(sqlite3_column_bytes(query, 0)))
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
        if let directory = try folder(scope.folder, write: false) {
            try discard(directory.appending(component: scope.filename))
        }
        return nil
    }

    func missing(_ keys: Set<CacheKey>, in scope: CompilerScope) throws -> Set<CacheKey> {
        guard !keys.isEmpty else { return [] }
        // Check before requesting any bytes from the runner. Commit checks again after the transfer.
        guard let directory = try folder(scope.folder, write: true),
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
            try statement(db, "INSERT OR IGNORE INTO entries VALUES (?,?,?,?,?,unixepoch())") { query in
                for (key, payload) in entries {
                    try Task.checkCancellation()
                    let data = key.kind == .action ? Data(SHA256.hash(data: payload)) + payload : payload
                    try bind(query, scope: scope, key: key)
                    guard data.withUnsafeBytes({ sqlite3_bind_blob(query, 5, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK,
                          sqlite3_step(query) == SQLITE_DONE else { throw failure(db) }
                }
            }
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
}
