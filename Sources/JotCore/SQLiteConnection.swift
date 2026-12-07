import Foundation
import SQLCipher

/// One connection to Jot's database file and the statement helpers TranscriptStore, SpeakerPassStore and PeopleStore share. WAL mode lets several connections use the file at once. Each connection serializes its own use through `locked`.
/// The key goes first on every connection: SQLCipher reads nothing before it, and a wrong one fails on the first read with "file is not a database". A nil key opens a plaintext file, which only the one-time migration does.
final class SQLiteConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Mutable connections create a user-only file and enable WAL. Inspection connections
    /// read the current database, including committed WAL frames, without writable pragmas.
    init(url: URL, key: StoreKey?, readOnly: Bool = false) throws {
        var db: OpaquePointer?
        let access = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(url.path, &db, access | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open transcript database"
            sqlite3_close(db)
            throw StoreError.database(message)
        }
        handle = db
        do {
            sqlite3_busy_timeout(db, 5_000)
            if let key { try execute(key.keyStatement) }
            if !readOnly {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                try execute("PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON; PRAGMA foreign_keys=ON")
            }
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    /// Safe to call twice; every later statement fails.
    func close() {
        sqlite3_close(handle)
        handle = nil
    }

    func locked<T>(_ work: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try work()
    }

    /// One write transaction, rolled back when the body throws. Caller holds the lock.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func error() -> StoreError { .database(String(cString: sqlite3_errmsg(handle))) }

    func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error() }
        return stmt
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    func finish(_ stmt: OpaquePointer) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    /// The first column of a one-row query, such as a PRAGMA or a COUNT.
    func integer(_ sql: String) throws -> Int64 {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw error() }
        return sqlite3_column_int64(stmt, 0)
    }

    /// Rows the last statement changed.
    var changes: Int32 { sqlite3_changes(handle) }

    func bind(_ value: String?, to index: Int32, in stmt: OpaquePointer) {
        if let value { sqlite3_bind_text(stmt, index, value, -1, transient) } else { sqlite3_bind_null(stmt, index) }
    }

    func bind(_ blob: Data, to index: Int32, in stmt: OpaquePointer) {
        blob.withUnsafeBytes { _ = sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32(blob.count), transient) }
    }

    func column(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let bytes = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: bytes)
    }

    func blob(_ stmt: OpaquePointer, _ index: Int32) -> Data {
        sqlite3_column_blob(stmt, index).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, index))) } ?? Data()
    }
}
