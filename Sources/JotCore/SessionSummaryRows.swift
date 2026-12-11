import Foundation
import SQLCipher

/// Materialized ambient session aggregates maintained atomically by SQLite triggers on `transcripts`.
/// Appends update the active session in O(1); deletes and time-changing updates mark only the affected
/// session dirty so the next summary read recomputes that session once and clears the dirty flag.
enum SessionSummaryRows {
    static let schema = """
        CREATE TABLE IF NOT EXISTS session_summaries (session_id TEXT PRIMARY KEY, started_at REAL NOT NULL, last_transcript_at REAL NOT NULL, transcript_count INTEGER NOT NULL CHECK(transcript_count >= 0), dirty INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS session_summary_order ON session_summaries(last_transcript_at DESC, session_id);
        CREATE INDEX IF NOT EXISTS session_summary_dirty ON session_summaries(session_id) WHERE dirty = 1;
        CREATE TRIGGER IF NOT EXISTS session_summary_insert AFTER INSERT ON transcripts WHEN NEW.mode = 'ambient' BEGIN
          INSERT INTO session_summaries(session_id, started_at, last_transcript_at, transcript_count, dirty)
          VALUES(NEW.session_id, NEW.started_at, NEW.started_at + NEW.end_seconds, 1, 0)
          ON CONFLICT(session_id) DO UPDATE SET
            started_at = CASE WHEN dirty = 0 THEN min(started_at, excluded.started_at) ELSE started_at END,
            last_transcript_at = CASE WHEN dirty = 0 THEN max(last_transcript_at, excluded.last_transcript_at) ELSE last_transcript_at END,
            transcript_count = CASE WHEN dirty = 0 THEN transcript_count + 1 ELSE transcript_count END; END;
        CREATE TRIGGER IF NOT EXISTS session_summary_delete AFTER DELETE ON transcripts WHEN OLD.mode = 'ambient' BEGIN
          UPDATE session_summaries SET dirty = 1 WHERE session_id = OLD.session_id AND dirty = 0; END;
        CREATE TRIGGER IF NOT EXISTS session_summary_update AFTER UPDATE ON transcripts
          WHEN OLD.mode IS NOT NEW.mode OR OLD.session_id IS NOT NEW.session_id
            OR (NEW.mode = 'ambient' AND (OLD.started_at IS NOT NEW.started_at OR OLD.end_seconds IS NOT NEW.end_seconds)) BEGIN
          INSERT INTO session_summaries(session_id, started_at, last_transcript_at, transcript_count, dirty)
            SELECT OLD.session_id, 0, 0, 0, 1 WHERE OLD.mode = 'ambient'
            ON CONFLICT(session_id) DO UPDATE SET dirty = 1;
          INSERT INTO session_summaries(session_id, started_at, last_transcript_at, transcript_count, dirty)
            SELECT NEW.session_id, 0, 0, 0, 1 WHERE NEW.mode = 'ambient'
            ON CONFLICT(session_id) DO UPDATE SET dirty = 1; END;
        """

    /// Creates the table, indexes and triggers, and backfills existing ambient sessions once when upgrading an older database.
    /// Caller holds the lock and an open transaction.
    static func prepare(_ db: SQLiteConnection) throws {
        let existed = try db.integer("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'session_summaries'") > 0
        try db.execute(schema)
        if !existed {
            try db.execute("""
                INSERT INTO session_summaries(session_id, started_at, last_transcript_at, transcript_count, dirty)
                SELECT session_id, MIN(started_at), MAX(started_at + end_seconds), COUNT(*), 0
                FROM transcripts WHERE mode = 'ambient' GROUP BY session_id
                """)
        }
    }

    /// Reads one ambient session's summary in O(1) via primary key, recomputing only if marked dirty.
    static func summary(_ db: SQLiteConnection, id: String) throws -> TranscriptSession? {
        try db.locked {
            guard let row = try readRow(db, id: id) else { return nil }
            if !row.dirty { return row.session }
            try db.transaction { try refresh(db, sessionIDs: [id]) }
            return try readRow(db, id: id)?.session
        }
    }

    /// Reads the newest `limit` ambient sessions using `session_summary_order`, refreshing only dirty sessions first.
    static func sessions(_ db: SQLiteConnection, limit: Int) throws -> [TranscriptSession] {
        try db.locked {
            let dirty = try dirtySessionIDs(db)
            if !dirty.isEmpty {
                try db.transaction { try refresh(db, sessionIDs: dirty) }
            }
            let stmt = try db.prepare("""
                SELECT s.session_id, s.started_at, s.last_transcript_at, s.transcript_count, t.title
                FROM session_summaries s
                LEFT JOIN session_titles t ON t.session_id = s.session_id
                ORDER BY s.last_transcript_at DESC, s.session_id
                LIMIT ?
                """)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(limit))
            var result: [TranscriptSession] = []
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw db.error() }
                result.append(session(from: stmt, db: db))
            }
            return result
        }
    }

    /// Recomputes and stores exact summaries for `sessionIDs` (or removes sessions with no remaining ambient rows).
    /// Caller holds the lock and an open write transaction.
    static func refresh(_ db: SQLiteConnection, sessionIDs: [String]) throws {
        guard !sessionIDs.isEmpty else { return }
        let select = try db.prepare("SELECT MIN(started_at), MAX(started_at + end_seconds), COUNT(*) FROM transcripts WHERE mode = 'ambient' AND session_id = ?")
        defer { sqlite3_finalize(select) }
        let upsert = try db.prepare("""
            INSERT INTO session_summaries(session_id, started_at, last_transcript_at, transcript_count, dirty)
            VALUES(?, ?, ?, ?, 0)
            ON CONFLICT(session_id) DO UPDATE SET
              started_at = excluded.started_at,
              last_transcript_at = excluded.last_transcript_at,
              transcript_count = excluded.transcript_count,
              dirty = 0
            """)
        defer { sqlite3_finalize(upsert) }
        let remove = try db.prepare("DELETE FROM session_summaries WHERE session_id = ?")
        defer { sqlite3_finalize(remove) }

        for id in Set(sessionIDs) {
            sqlite3_reset(select)
            db.bind(id, to: 1, in: select)
            guard sqlite3_step(select) == SQLITE_ROW else { throw db.error() }
            let count = sqlite3_column_int64(select, 2)
            if count == 0 {
                sqlite3_reset(remove)
                db.bind(id, to: 1, in: remove)
                try db.finish(remove)
            } else {
                let startedAt = sqlite3_column_double(select, 0)
                let lastAt = sqlite3_column_double(select, 1)
                sqlite3_reset(upsert)
                db.bind(id, to: 1, in: upsert)
                sqlite3_bind_double(upsert, 2, startedAt)
                sqlite3_bind_double(upsert, 3, lastAt)
                sqlite3_bind_int64(upsert, 4, count)
                try db.finish(upsert)
            }
        }
    }

    /// Reference full-SQL aggregate query over `transcripts` for parity verification in tests.
    static func fullSQLSessions(_ db: SQLiteConnection, limit: Int) throws -> [TranscriptSession] {
        try db.locked {
            let stmt = try db.prepare("\(fullSessionSelect) GROUP BY t.session_id ORDER BY MAX(t.started_at + t.end_seconds) DESC, t.session_id LIMIT ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(limit))
            var result: [TranscriptSession] = []
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw db.error() }
                result.append(session(from: stmt, db: db))
            }
            return result
        }
    }

    /// Reference full-SQL aggregate query for one session, for parity verification in tests.
    static func fullSQLSummary(_ db: SQLiteConnection, id: String) throws -> TranscriptSession? {
        try db.locked {
            let stmt = try db.prepare("\(fullSessionSelect) AND t.session_id = ? GROUP BY t.session_id")
            defer { sqlite3_finalize(stmt) }
            db.bind(id, to: 1, in: stmt)
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW else { throw db.error() }
            return session(from: stmt, db: db)
        }
    }

    private static let fullSessionSelect = "SELECT t.session_id, MIN(t.started_at), MAX(t.started_at + t.end_seconds), COUNT(*), s.title FROM transcripts t LEFT JOIN session_titles s ON s.session_id = t.session_id WHERE t.mode = 'ambient'"

    private static func readRow(_ db: SQLiteConnection, id: String) throws -> (session: TranscriptSession, dirty: Bool)? {
        let stmt = try db.prepare("""
            SELECT s.session_id, s.started_at, s.last_transcript_at, s.transcript_count, t.title, s.dirty
            FROM session_summaries s
            LEFT JOIN session_titles t ON t.session_id = s.session_id
            WHERE s.session_id = ?
            """)
        defer { sqlite3_finalize(stmt) }
        db.bind(id, to: 1, in: stmt)
        let status = sqlite3_step(stmt)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw db.error() }
        return (session(from: stmt, db: db), sqlite3_column_int(stmt, 5) != 0)
    }

    private static func dirtySessionIDs(_ db: SQLiteConnection) throws -> [String] {
        let stmt = try db.prepare("SELECT session_id FROM session_summaries WHERE dirty = 1")
        defer { sqlite3_finalize(stmt) }
        var ids: [String] = []
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw db.error() }
            ids.append(db.column(stmt, 0)!)
        }
        return ids
    }

    private static func session(from stmt: OpaquePointer, db: SQLiteConnection) -> TranscriptSession {
        TranscriptSession(
            sessionID: db.column(stmt, 0)!,
            startedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
            lastTranscriptAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
            transcriptCount: Int(sqlite3_column_int64(stmt, 3)),
            title: db.column(stmt, 4)
        )
    }
}
