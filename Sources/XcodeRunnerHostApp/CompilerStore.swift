import CompilerCacheKit
import CryptoKit
import Darwin
import Foundation
import SQLite3
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// Scope is fixed by the manager before a job receives its cache socket.
struct CompilerScope: Codable, Hashable, Sendable {
    let repository: Int
    let owner: Int
    let isPublic: Bool
    var folder: String { isPublic ? "Public" : "Private" }
}

/// One database per visibility. Each transaction makes a set of compiler outputs and their lookup keys visible together.
actor CompilerStore {
    private let storage: HostInstallation.Storage
    private let quota: Int64
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(storage: HostInstallation.Storage, quota: Int64 = 8 * 1024 * 1024 * 1024) {
        self.storage = storage
        self.quota = quota
    }

    private func database<T>(_ scope: CompilerScope, write: Bool, _ body: (OpaquePointer) throws -> T) throws -> T? {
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
        for component in ["Shared", scope.folder] {
            folder.append(component: component)
            if write, mkdir(folder.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            var info = stat()
            guard lstat(folder.path, &info) == 0 else {
                if !write && errno == ENOENT { return nil }
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw HostSettingsError("Unexpected link inside CompilationCache.") }
        }
        let file = folder.appending(component: "Entries.sqlite")
        if !write && !FileManager.default.fileExists(atPath: file.path) { return nil }
        var connection: OpaquePointer?
        // The first lookup after a crash may have to roll back SQLite's hot journal.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | (write ? SQLITE_OPEN_CREATE : 0)
        let code = sqlite3_open_v2(file.path, &connection, flags, nil)
        defer { sqlite3_close(connection) }
        guard code == SQLITE_OK, let connection else { throw HostSettingsError("Cannot open the shared compiler cache (\(code)).") }
        sqlite3_busy_timeout(connection, 500)
        // Configure a new database before creating any tables. Evictions then release
        // unused pages at commit without a separate full database rewrite.
        try execute(connection, """
            PRAGMA auto_vacuum=FULL;
            CREATE TABLE IF NOT EXISTS entries (
                owner INTEGER, repository INTEGER, kind INTEGER, digest BLOB, payload BLOB, inserted INTEGER,
                PRIMARY KEY(owner,repository,kind,digest)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS usage (
                owner INTEGER, repository INTEGER, bytes INTEGER, updated INTEGER, PRIMARY KEY(owner,repository)
            ) WITHOUT ROWID;
            """)
        return try body(connection)
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure(db) }
    }

    private func failure(_ db: OpaquePointer) -> HostSettingsError {
        HostSettingsError("Shared compiler cache I/O failed (\(sqlite3_errcode(db))).")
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
        // as for quota eviction, so a rebuilt action can point to a different object.
        try database(scope, write: true) { db in
            try execute(db, "BEGIN IMMEDIATE")
            try evict(db, owner: Int64(scope.owner), repository: Int64(scope.repository))
            try execute(db, "COMMIT")
        }
        return nil
    }

    private func evict(_ db: OpaquePointer, owner: Int64, repository: Int64) throws {
        let filter = "WHERE owner=\(owner) AND repository=\(repository)"
        try execute(db, "DELETE FROM entries \(filter); DELETE FROM usage \(filter)")
    }

    func missing(_ keys: Set<CacheKey>, in scope: CompilerScope) throws -> Set<CacheKey> {
        try database(scope, write: false) { db in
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
    func commit(_ entries: [CacheKey: Data], jobs: [CompilerManifest], in scope: CompilerScope) throws -> Int {
        let keys = jobs.reduce(into: Set<CacheKey>()) { $0.formUnion($1.keys) }
        do {
            try commit(entries.filter { keys.contains($0.key) }, expecting: keys, in: scope)
            return 0
        } catch is Incomplete {
            if jobs.count == 1 { return 1 }
            var rejected = 0
            for job in jobs {
                try Task.checkCancellation()
                var values: [CacheKey: Data] = [:]
                for key in job.keys { values[key] = entries[key] }
                do { try commit(values, expecting: job.keys, in: scope) }
                catch is Incomplete { rejected += 1 }
            }
            return rejected
        }
    }

    func commit(_ entries: [CacheKey: Data], expecting manifest: Set<CacheKey>, in scope: CompilerScope) throws {
        guard !entries.isEmpty else { return }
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
            var added: Int64 = 0
            try statement(db, "INSERT OR IGNORE INTO entries VALUES (?,?,?,?,?,unixepoch())") { query in
                for (key, payload) in entries {
                    try Task.checkCancellation()
                    let data = key.kind == .action ? Data(SHA256.hash(data: payload)) + payload : payload
                    try bind(query, scope: scope, key: key)
                    guard data.withUnsafeBytes({ sqlite3_bind_blob(query, 5, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK,
                          sqlite3_step(query) == SQLITE_DONE else { throw failure(db) }
                    if sqlite3_changes(db) == 1 { added += Int64(data.count + key.digest.count) }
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
            if added > 0 {
                try execute(db, """
                    INSERT INTO usage VALUES (\(scope.owner),\(scope.repository),\(added),unixepoch())
                    ON CONFLICT(owner,repository) DO UPDATE SET bytes=bytes+excluded.bytes, updated=excluded.updated;
                    """)
                // Compiler values are opaque. Evict entire repositories, never an individual referenced object.
                while let victim = try statement(db, """
                    SELECT owner,repository FROM usage
                    WHERE (SELECT (page_count - freelist_count) * page_size
                           FROM pragma_page_count, pragma_freelist_count, pragma_page_size) > \(quota)
                    ORDER BY (bytes > \(quota)) DESC, updated, owner, repository LIMIT 1
                    """, { query -> (Int64, Int64)? in
                        let step = sqlite3_step(query)
                        if step == SQLITE_DONE { return nil }
                        guard step == SQLITE_ROW else { throw failure(db) }
                        return (sqlite3_column_int64(query, 0), sqlite3_column_int64(query, 1))
                    }) {
                    try evict(db, owner: victim.0, repository: victim.1)
                }
            }
            try execute(db, "COMMIT")
        }
    }
}
