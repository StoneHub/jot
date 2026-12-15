import Foundation
import SQLCipher

/// SQLite statement, row, and VM-step counters captured while query metrics tracing is active.
/// Tracing is off by default and imposes zero overhead until `beginQueryMetrics()` is called.
public struct SQLiteQueryMetrics: Sendable, Equatable {
    public var statements: Int64 = 0
    public var rowsReturned: Int64 = 0
    public var fullscanSteps: Int64 = 0
    public var vmSteps: Int64 = 0
    public var sqlNanoseconds: Int64 = 0

    public init(statements: Int64 = 0, rowsReturned: Int64 = 0, fullscanSteps: Int64 = 0, vmSteps: Int64 = 0, sqlNanoseconds: Int64 = 0) {
        self.statements = statements
        self.rowsReturned = rowsReturned
        self.fullscanSteps = fullscanSteps
        self.vmSteps = vmSteps
        self.sqlNanoseconds = sqlNanoseconds
    }
}

private final class QueryMetricsBox {
    var metrics = SQLiteQueryMetrics()
}

/// Typed SQLite parameter value bound by `SQLiteStatement`.
enum SQLiteValue: Sendable {
    case null
    case integer(Int64)
    case double(Double)
    case text(String)
    case blob(Data)

    static func int<T: BinaryInteger>(_ value: T) -> SQLiteValue { .integer(Int64(value)) }
    static func bool(_ value: Bool) -> SQLiteValue { .integer(value ? 1 : 0) }
    static func date(_ value: Date) -> SQLiteValue { .double(value.timeIntervalSince1970) }
    static func optionalText(_ value: String?) -> SQLiteValue { value.map(Self.text) ?? .null }
    static func optionalDouble(_ value: Double?) -> SQLiteValue { value.map(Self.double) ?? .null }
    static func optionalDate(_ value: Date?) -> SQLiteValue { value.map(Self.date) ?? .null }
}

/// Scoped, typed view of the current row during a `SQLiteStatement` step.
/// Valid only while its owning `SQLiteStatement` remains on the exact step that created it;
/// reading an escaped row after the step advances, resets, or finalizes throws `StoreError.database`.
struct SQLiteRow {
    private let statement: SQLiteStatement
    private let epoch: UInt64

    fileprivate init(statement: SQLiteStatement, epoch: UInt64) {
        self.statement = statement
        self.epoch = epoch
    }

    func isNull(_ index: Int32) throws -> Bool {
        let stmt = try activeHandle(for: index)
        return sqlite3_column_type(stmt, index) == SQLITE_NULL
    }

    func string(_ index: Int32) throws -> String {
        guard let value = try optionalString(index) else {
            throw StoreError.database("Unexpected NULL text at column \(index)")
        }
        return value
    }

    func optionalString(_ index: Int32) throws -> String? {
        let stmt = try activeHandle(for: index)
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let bytes = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: bytes)
    }

    func int64(_ index: Int32) throws -> Int64 {
        guard let value = try optionalInt64(index) else {
            throw StoreError.database("Unexpected NULL integer at column \(index)")
        }
        return value
    }

    func optionalInt64(_ index: Int32) throws -> Int64? {
        let stmt = try activeHandle(for: index)
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    func int(_ index: Int32) throws -> Int {
        Int(try int64(index))
    }

    func bool(_ index: Int32) throws -> Bool {
        try int64(index) != 0
    }

    func double(_ index: Int32) throws -> Double {
        guard let value = try optionalDouble(index) else {
            throw StoreError.database("Unexpected NULL real at column \(index)")
        }
        return value
    }

    func optionalDouble(_ index: Int32) throws -> Double? {
        let stmt = try activeHandle(for: index)
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    func date(_ index: Int32) throws -> Date {
        Date(timeIntervalSince1970: try double(index))
    }

    func optionalDate(_ index: Int32) throws -> Date? {
        try optionalDouble(index).map(Date.init(timeIntervalSince1970:))
    }

    func blob(_ index: Int32) throws -> Data {
        guard let value = try optionalBlob(index) else {
            throw StoreError.database("Unexpected NULL blob at column \(index)")
        }
        return value
    }

    func optionalBlob(_ index: Int32) throws -> Data? {
        let stmt = try activeHandle(for: index)
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let bytes = sqlite3_column_blob(stmt, index) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    private func activeHandle(for index: Int32) throws -> OpaquePointer {
        let stmt = try statement.validHandle(for: epoch)
        guard index >= 0, index < sqlite3_column_count(stmt) else {
            throw StoreError.database("SQLite column index \(index) out of range")
        }
        return stmt
    }
}

/// Prepared SQLite statement with deterministic finalization, automatic reset/binding cleanup,
/// and step-scoped `SQLiteRow` lifetimes. Caller must hold the owning connection's lock.
final class SQLiteStatement {
    private let connection: SQLiteConnection
    private var handle: OpaquePointer?
    private var stepEpoch: UInt64 = 0

    fileprivate init(connection: SQLiteConnection, handle: OpaquePointer) {
        self.connection = connection
        self.handle = handle
    }

    deinit { finalize() }

    func finalize() {
        stepEpoch &+= 1
        if let handle {
            sqlite3_finalize(handle)
            self.handle = nil
        }
    }

    func reset() {
        stepEpoch &+= 1
        if let handle {
            sqlite3_reset(handle)
            sqlite3_clear_bindings(handle)
        }
    }

    /// Executes a non-row statement (INSERT/UPDATE/DELETE/ATTACH) and resets bindings afterward.
    func run(_ values: [SQLiteValue] = []) throws {
        let stmt = try openHandle()
        reset()
        defer { reset() }
        try bind(values, in: stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw connection.error() }
    }

    /// Executes a query and maps each row inside a step-scoped `SQLiteRow`.
    func query<T>(_ values: [SQLiteValue] = [], map: (SQLiteRow) throws -> T) throws -> [T] {
        var results: [T] = []
        try forEach(values) { row in
            results.append(try map(row))
        }
        return results
    }

    /// Executes a query and maps at most the first row, then resets immediately so transactions can commit.
    func queryOne<T>(_ values: [SQLiteValue] = [], map: (SQLiteRow) throws -> T) throws -> T? {
        let stmt = try openHandle()
        reset()
        defer { reset() }
        try bind(values, in: stmt)
        let status = sqlite3_step(stmt)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw connection.error() }
        stepEpoch &+= 1
        defer { stepEpoch &+= 1 }
        return try map(SQLiteRow(statement: self, epoch: stepEpoch))
    }

    /// Streams each row to `body` with a `SQLiteRow` valid only during that call.
    func forEach(_ values: [SQLiteValue] = [], body: (SQLiteRow) throws -> Void) throws {
        let stmt = try openHandle()
        reset()
        defer { reset() }
        try bind(values, in: stmt)
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw connection.error() }
            stepEpoch &+= 1
            let row = SQLiteRow(statement: self, epoch: stepEpoch)
            do {
                try body(row)
            } catch {
                stepEpoch &+= 1
                throw error
            }
            stepEpoch &+= 1
        }
    }

    fileprivate func validHandle(for epoch: UInt64) throws -> OpaquePointer {
        guard epoch == stepEpoch, let handle else {
            throw StoreError.database("Attempted to read SQLite row after its step ended")
        }
        return handle
    }

    private func openHandle() throws -> OpaquePointer {
        guard let handle else {
            throw StoreError.database("Attempted to use finalized SQLite statement")
        }
        return handle
    }

    private func bind(_ values: [SQLiteValue], in stmt: OpaquePointer) throws {
        let expected = Int(sqlite3_bind_parameter_count(stmt))
        guard values.count == expected else {
            throw StoreError.database("SQLite statement expected \(expected) parameters, got \(values.count)")
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value {
            case .null:
                status = sqlite3_bind_null(stmt, index)
            case .integer(let intValue):
                status = sqlite3_bind_int64(stmt, index, intValue)
            case .double(let doubleValue):
                status = sqlite3_bind_double(stmt, index, doubleValue)
            case .text(let textValue):
                status = sqlite3_bind_text(stmt, index, textValue, -1, SQLiteConnection.transient)
            case .blob(let data):
                if data.isEmpty {
                    status = sqlite3_bind_zeroblob(stmt, index, 0)
                } else {
                    status = data.withUnsafeBytes {
                        sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32(data.count), SQLiteConnection.transient)
                    }
                }
            }
            guard status == SQLITE_OK else { throw connection.error() }
        }
    }
}

/// One connection to Jot's database file shared by `TranscriptStore`, `SpeakerPassStore`, `PeopleStore` and `UserVoiceStore`.
/// All access through a connection is serialized by `locked`.
/// The key goes first on every connection: SQLCipher reads nothing before it, and a wrong one fails on the first read with "file is not a database". A nil key opens a plaintext file, which only the one-time migration does.
final class SQLiteConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var metricsBox: QueryMetricsBox?
    fileprivate static var transient: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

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
        if let handle { sqlite3_trace_v2(handle, 0, nil, nil) }
        metricsBox = nil
        sqlite3_close(handle)
        handle = nil
    }

    func beginQueryMetrics() {
        locked {
            guard let handle else { return }
            let box = QueryMetricsBox()
            metricsBox = box
            let mask = UInt32(SQLITE_TRACE_PROFILE | SQLITE_TRACE_ROW)
            let context = Unmanaged.passUnretained(box).toOpaque()
            sqlite3_trace_v2(handle, mask, { event, context, p, x in
                guard let context else { return 0 }
                let box = Unmanaged<QueryMetricsBox>.fromOpaque(context).takeUnretainedValue()
                if event == UInt32(SQLITE_TRACE_ROW) {
                    box.metrics.rowsReturned += 1
                } else if event == UInt32(SQLITE_TRACE_PROFILE) {
                    box.metrics.statements += 1
                    if let p {
                        let stmt = OpaquePointer(p)
                        box.metrics.fullscanSteps += Int64(sqlite3_stmt_status(stmt, SQLITE_STMTSTATUS_FULLSCAN_STEP, 1))
                        box.metrics.vmSteps += Int64(sqlite3_stmt_status(stmt, SQLITE_STMTSTATUS_VM_STEP, 1))
                    }
                    if let x {
                        box.metrics.sqlNanoseconds += x.assumingMemoryBound(to: Int64.self).pointee
                    }
                }
                return 0
            }, context)
        }
    }

    func endQueryMetrics() -> SQLiteQueryMetrics {
        locked {
            if let handle { sqlite3_trace_v2(handle, 0, nil, nil) }
            let result = metricsBox?.metrics ?? SQLiteQueryMetrics()
            metricsBox = nil
            return result
        }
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

    func error() -> StoreError {
        guard let handle else { return .database("Database connection is closed") }
        return .database(String(cString: sqlite3_errmsg(handle)))
    }

    /// Prepares a statement for `body` and finalizes it deterministically on exit. Caller holds the lock.
    func withStatement<T>(_ sql: String, _ body: (SQLiteStatement) throws -> T) throws -> T {
        let statement = SQLiteStatement(connection: self, handle: try prepare(sql))
        defer { statement.finalize() }
        return try body(statement)
    }

    /// Runs a single write/DML statement with typed parameters. Caller holds the lock.
    func run(_ sql: String, _ params: [SQLiteValue] = []) throws {
        try withStatement(sql) { try $0.run(params) }
    }

    /// Runs a query and maps each step-scoped row. Caller holds the lock.
    func query<T>(_ sql: String, _ params: [SQLiteValue] = [], map: (SQLiteRow) throws -> T) throws -> [T] {
        try withStatement(sql) { try $0.query(params, map: map) }
    }

    /// Runs a query and maps at most the first row. Caller holds the lock.
    func queryOne<T>(_ sql: String, _ params: [SQLiteValue] = [], map: (SQLiteRow) throws -> T) throws -> T? {
        try withStatement(sql) { try $0.queryOne(params, map: map) }
    }

    /// Streams each row to `body` with a step-scoped `SQLiteRow`. Caller holds the lock.
    func forEach(_ sql: String, _ params: [SQLiteValue] = [], body: (SQLiteRow) throws -> Void) throws {
        try withStatement(sql) { try $0.forEach(params, body: body) }
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    /// The first column of a one-row query, such as a PRAGMA or a COUNT.
    func integer(_ sql: String, _ params: [SQLiteValue] = []) throws -> Int64 {
        guard let value = try queryOne(sql, params, map: { try $0.int64(0) }) else {
            throw StoreError.database("Expected a single integer row")
        }
        return value
    }

    /// Rows the last statement changed.
    var changes: Int32 { handle.map(sqlite3_changes) ?? 0 }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error() }
        return stmt
    }
}
