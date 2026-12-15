import Foundation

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
            return try db.query(
                """
                SELECT s.session_id, s.started_at, s.last_transcript_at, s.transcript_count, t.title
                FROM session_summaries s
                LEFT JOIN session_titles t ON t.session_id = s.session_id
                ORDER BY s.last_transcript_at DESC, s.session_id
                LIMIT ?
                """,
                [.int(limit)],
                map: Self.session(from:)
            )
        }
    }

    /// Recomputes and stores exact summaries for `sessionIDs` (or removes sessions with no remaining ambient rows).
    /// Caller holds the lock and an open write transaction.
    static func refresh(_ db: SQLiteConnection, sessionIDs: [String]) throws {
        guard !sessionIDs.isEmpty else { return }
        try db.withStatement("SELECT MIN(started_at), MAX(started_at + end_seconds), COUNT(*) FROM transcripts WHERE mode = 'ambient' AND session_id = ?") { select in
            try db.withStatement("""
                INSERT INTO session_summaries(session_id, started_at, last_transcript_at, transcript_count, dirty)
                VALUES(?, ?, ?, ?, 0)
                ON CONFLICT(session_id) DO UPDATE SET
                  started_at = excluded.started_at,
                  last_transcript_at = excluded.last_transcript_at,
                  transcript_count = excluded.transcript_count,
                  dirty = 0
                """) { upsert in
                try db.withStatement("DELETE FROM session_summaries WHERE session_id = ?") { remove in
                    for id in Set(sessionIDs) {
                        guard let aggregate = try select.queryOne([.text(id)], map: { row in
                            (startedAt: try row.optionalDouble(0), lastAt: try row.optionalDouble(1), count: try row.int64(2))
                        }) else {
                            throw StoreError.database("Could not recompute session summary")
                        }
                        if aggregate.count == 0 {
                            try remove.run([.text(id)])
                        } else if let startedAt = aggregate.startedAt, let lastAt = aggregate.lastAt {
                            try upsert.run([.text(id), .double(startedAt), .double(lastAt), .int(aggregate.count)])
                        }
                    }
                }
            }
        }
    }

    /// Reference full-SQL aggregate query over `transcripts` for parity verification in tests.
    static func fullSQLSessions(_ db: SQLiteConnection, limit: Int) throws -> [TranscriptSession] {
        try db.locked {
            try db.query(
                "\(fullSessionSelect) GROUP BY t.session_id ORDER BY MAX(t.started_at + t.end_seconds) DESC, t.session_id LIMIT ?",
                [.int(limit)],
                map: Self.session(from:)
            )
        }
    }

    /// Reference full-SQL aggregate query for one session, for parity verification in tests.
    static func fullSQLSummary(_ db: SQLiteConnection, id: String) throws -> TranscriptSession? {
        try db.locked {
            try db.queryOne(
                "\(fullSessionSelect) AND t.session_id = ? GROUP BY t.session_id",
                [.text(id)],
                map: Self.session(from:)
            )
        }
    }

    private static let fullSessionSelect = "SELECT t.session_id, MIN(t.started_at), MAX(t.started_at + t.end_seconds), COUNT(*), s.title FROM transcripts t LEFT JOIN session_titles s ON s.session_id = t.session_id WHERE t.mode = 'ambient'"

    private static func readRow(_ db: SQLiteConnection, id: String) throws -> (session: TranscriptSession, dirty: Bool)? {
        try db.queryOne(
            """
            SELECT s.session_id, s.started_at, s.last_transcript_at, s.transcript_count, t.title, s.dirty
            FROM session_summaries s
            LEFT JOIN session_titles t ON t.session_id = s.session_id
            WHERE s.session_id = ?
            """,
            [.text(id)]
        ) { row in
            (try Self.session(from: row), try row.bool(5))
        }
    }

    private static func dirtySessionIDs(_ db: SQLiteConnection) throws -> [String] {
        try db.query("SELECT session_id FROM session_summaries WHERE dirty = 1") { try $0.string(0) }
    }

    private static func session(from row: SQLiteRow) throws -> TranscriptSession {
        TranscriptSession(
            sessionID: try row.string(0),
            startedAt: try row.date(1),
            lastTranscriptAt: try row.date(2),
            transcriptCount: try row.int(3),
            title: try row.optionalString(4)
        )
    }
}
