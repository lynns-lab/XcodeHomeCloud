import CompilerCacheKit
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
        let folder = storage.compilationCacheDirectory.appending(component: "Shared").appending(component: scope.folder)
        let file = folder.appending(component: "Entries.sqlite")
        if write {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } else if !FileManager.default.fileExists(atPath: file.path) { return nil }
        let base = storage.compilationCacheDirectory.resolvingSymlinksInPath()
        guard folder.resolvingSymlinksInPath().path == base.appending(path: "Shared/\(scope.folder)").path else {
            throw HostSettingsError("The shared compiler cache must stay under CompilationCache.")
        }
        var connection: OpaquePointer?
        let flags = (write ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOFOLLOW
        let code = sqlite3_open_v2(file.path, &connection, flags, nil)
        defer { sqlite3_close(connection) }
        guard code == SQLITE_OK, let connection else { throw HostSettingsError("Cannot open the shared compiler cache (\(code)).") }
        sqlite3_busy_timeout(connection, 500)
        if write {
            try execute(connection, """
                CREATE TABLE IF NOT EXISTS entries (
                    owner INTEGER, repository INTEGER, kind INTEGER, digest BLOB, payload BLOB, inserted INTEGER,
                    PRIMARY KEY(owner,repository,kind,digest)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS usage (
                    owner INTEGER, repository INTEGER, bytes INTEGER, updated INTEGER, PRIMARY KEY(owner,repository)
                ) WITHOUT ROWID;
                """)
        }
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
        try database(scope, write: false) { db -> Data? in
            try statement(db, "SELECT payload FROM entries WHERE owner=? AND repository=? AND kind=? AND digest=?") { query in
                try bind(query, scope: scope, key: key)
                guard sqlite3_step(query) == SQLITE_ROW, let pointer = sqlite3_column_blob(query, 0) else { return nil }
                let value = Data(bytes: pointer, count: Int(sqlite3_column_bytes(query, 0)))
                return key.accepts(value) ? value : nil
            }
        } ?? nil
    }

    func missing(_ keys: Set<CacheKey>, in scope: CompilerScope) throws -> Set<CacheKey> {
        try database(scope, write: false) { db in
            try statement(db, "SELECT 1 FROM entries WHERE owner=? AND repository=? AND kind=? AND digest=?") { query in
                try keys.filter { key in
                    try bind(query, scope: scope, key: key)
                    return sqlite3_step(query) != SQLITE_ROW
                }
            }
        } ?? keys
    }

    func commit(_ entries: [CacheKey: Data], expecting manifest: Set<CacheKey>, in scope: CompilerScope) throws {
        guard !entries.isEmpty else { return }
        guard entries.allSatisfy({ manifest.contains($0.key) && $0.key.accepts($0.value) }) else {
            throw HostSettingsError("Rejected a damaged compiler cache entry.")
        }
        try database(scope, write: true) { db in
            try execute(db, "BEGIN IMMEDIATE")
            // SQLite rolls back an unfinished transaction when the connection closes.
            var added: Int64 = 0
            try statement(db, "INSERT OR IGNORE INTO entries VALUES (?,?,?,?,?,unixepoch())") { query in
                for (key, data) in entries {
                    try Task.checkCancellation()
                    try bind(query, scope: scope, key: key)
                    guard data.withUnsafeBytes({ sqlite3_bind_blob(query, 5, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK,
                          sqlite3_step(query) == SQLITE_DONE else { throw failure(db) }
                    if sqlite3_changes(db) == 1 { added += Int64(data.count + key.digest.count) }
                }
            }
            // A concurrent eviction during upload must not leave lookup keys pointing at missing objects.
            try statement(db, "SELECT 1 FROM entries WHERE owner=? AND repository=? AND kind=? AND digest=?") { query in
                for key in manifest where entries[key] == nil {
                    try bind(query, scope: scope, key: key)
                    guard sqlite3_step(query) == SQLITE_ROW else { throw HostSettingsError("The compiler cache rotated during upload.") }
                }
            }
            if added > 0 {
                try execute(db, """
                    INSERT INTO usage VALUES (\(scope.owner),\(scope.repository),\(added),unixepoch())
                    ON CONFLICT(owner,repository) DO UPDATE SET bytes=bytes+excluded.bytes, updated=excluded.updated;
                    """)
                // Compiler values are opaque. Evict entire repositories, never an individual referenced object.
                while let victim = try statement(db, """
                    SELECT owner,repository FROM usage WHERE (SELECT SUM(bytes) FROM usage) > \(quota)
                    ORDER BY updated,owner,repository LIMIT 1
                    """, { query -> (Int64, Int64)? in
                        guard sqlite3_step(query) == SQLITE_ROW else { return nil }
                        return (sqlite3_column_int64(query, 0), sqlite3_column_int64(query, 1))
                    }) {
                    let whereClause = "WHERE owner=\(victim.0) AND repository=\(victim.1)"
                    try execute(db, "DELETE FROM entries \(whereClause); DELETE FROM usage \(whereClause)")
                }
            }
            try execute(db, "COMMIT")
        }
    }
}
