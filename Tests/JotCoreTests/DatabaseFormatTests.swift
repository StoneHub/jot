import XCTest
import SQLCipher
@testable import JotCore

/// Supported formats open with every row; unsupported databases are refused and their history is preserved. The fixtures are the plaintext files earlier builds wrote; opening one encrypts it in place, so a dump keys the file once its header is no longer SQLite's.
final class DatabaseFormatTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-format-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private var databaseURL: URL { directory.appendingPathComponent("transcripts.sqlite3") }

    // The statements the stores ran before the schema moved into TranscriptStore alone, copied verbatim. SQLite keeps each CREATE statement's text, so a file built from them is what an installed build wrote.
    /// What TranscriptStore ran on main at 407470f: its schema, then the change feed.
    private static let formerTranscriptSchema = "PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON; PRAGMA foreign_keys=ON; CREATE TABLE IF NOT EXISTS transcripts (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, started_at REAL NOT NULL, start_seconds REAL NOT NULL, end_seconds REAL NOT NULL, text TEXT NOT NULL, speaker_id TEXT, mode TEXT NOT NULL CHECK(mode IN ('ambient','dictation'))); CREATE INDEX IF NOT EXISTS transcript_absolute_time ON transcripts((started_at + start_seconds) DESC, id DESC); CREATE INDEX IF NOT EXISTS transcript_session_time ON transcripts(session_id, (started_at + start_seconds), id); CREATE TABLE IF NOT EXISTS speaker_labels (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY(session_id,speaker_id)); CREATE TABLE IF NOT EXISTS capture_events (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, timestamp REAL NOT NULL, kind TEXT NOT NULL, detail TEXT NOT NULL, duration_seconds REAL CHECK(duration_seconds >= 0)); CREATE INDEX IF NOT EXISTS capture_event_time ON capture_events(timestamp DESC,id DESC); CREATE INDEX IF NOT EXISTS capture_event_session_time ON capture_events(session_id,timestamp DESC,id DESC); CREATE TABLE IF NOT EXISTS session_titles (session_id TEXT PRIMARY KEY, title TEXT NOT NULL); CREATE TABLE IF NOT EXISTS transcript_readable (transcript_id TEXT PRIMARY KEY REFERENCES transcripts(id) ON DELETE CASCADE, text TEXT NOT NULL); CREATE TABLE IF NOT EXISTS session_speakers (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, embedding BLOB NOT NULL, duration_seconds REAL NOT NULL CHECK(duration_seconds >= 0), PRIMARY KEY(session_id, speaker_id)); CREATE TABLE IF NOT EXISTS session_segments (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, start_seconds REAL NOT NULL CHECK(start_seconds >= 0), end_seconds REAL NOT NULL CHECK(end_seconds >= start_seconds)); CREATE INDEX IF NOT EXISTS session_segment_time ON session_segments(session_id, start_seconds); CREATE TABLE IF NOT EXISTS transcript_words (transcript_id TEXT NOT NULL REFERENCES transcripts(id) ON DELETE CASCADE, position INTEGER NOT NULL, word TEXT NOT NULL, start_seconds REAL NOT NULL, end_seconds REAL NOT NULL, p1 REAL, p2 REAL, p3 REAL, p4 REAL, PRIMARY KEY(transcript_id, position)); CREATE TABLE IF NOT EXISTS dictation_attempts (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, started_at REAL NOT NULL, ended_at REAL, text TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('capturing','recognizing','ready','deliveryFailed','deliveryUnverified','delivered','discarded')), has_gap INTEGER NOT NULL DEFAULT 0, updated_at REAL NOT NULL); CREATE INDEX IF NOT EXISTS dictation_attempt_state_time ON dictation_attempts(state, updated_at DESC);"
    private static let formerChangeSchema = "CREATE TABLE IF NOT EXISTS transcript_changes (seq INTEGER PRIMARY KEY AUTOINCREMENT, transcript_id TEXT NOT NULL UNIQUE REFERENCES transcripts(id) ON DELETE CASCADE ON UPDATE CASCADE);\nCREATE TRIGGER IF NOT EXISTS transcript_change_insert AFTER INSERT ON transcripts BEGIN\n  DELETE FROM transcript_changes WHERE transcript_id = NEW.id; INSERT INTO transcript_changes(transcript_id) VALUES(NEW.id); END;\nCREATE TRIGGER IF NOT EXISTS transcript_change_update AFTER UPDATE ON transcripts\n  WHEN OLD.text IS NOT NEW.text OR OLD.speaker_id IS NOT NEW.speaker_id OR OLD.session_id IS NOT NEW.session_id OR OLD.started_at IS NOT NEW.started_at\n    OR OLD.start_seconds IS NOT NEW.start_seconds OR OLD.end_seconds IS NOT NEW.end_seconds OR OLD.mode IS NOT NEW.mode BEGIN\n  DELETE FROM transcript_changes WHERE transcript_id = NEW.id; INSERT INTO transcript_changes(transcript_id) VALUES(NEW.id); END;\nCREATE TRIGGER IF NOT EXISTS transcript_change_readable_insert AFTER INSERT ON transcript_readable BEGIN\n  DELETE FROM transcript_changes WHERE transcript_id = NEW.transcript_id; INSERT INTO transcript_changes(transcript_id) VALUES(NEW.transcript_id); END;\nCREATE TRIGGER IF NOT EXISTS transcript_change_readable_update AFTER UPDATE ON transcript_readable WHEN OLD.text IS NOT NEW.text BEGIN\n  DELETE FROM transcript_changes WHERE transcript_id = NEW.transcript_id; INSERT INTO transcript_changes(transcript_id) VALUES(NEW.transcript_id); END;"
    /// What SpeakerPassStore and PeopleStore then ran over their own connections.
    private static let formerSpeakerPassSchema = "PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS session_speakers (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, embedding BLOB NOT NULL, duration_seconds REAL NOT NULL CHECK(duration_seconds >= 0), PRIMARY KEY(session_id, speaker_id)); CREATE TABLE IF NOT EXISTS session_segments (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, start_seconds REAL NOT NULL CHECK(start_seconds >= 0), end_seconds REAL NOT NULL CHECK(end_seconds >= start_seconds)); CREATE INDEX IF NOT EXISTS session_segment_time ON session_segments(session_id, start_seconds);"
    private static let formerPeopleSchema = "PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS people (id TEXT PRIMARY KEY, name TEXT NOT NULL, embedding BLOB NOT NULL, sample_count INTEGER NOT NULL CHECK(sample_count >= 1), created_at REAL NOT NULL, updated_at REAL NOT NULL);"

    /// One of everything a user has: ambient rows with words and cleaned text, a named speaker, a title, an event, a dictation row and its failed attempt, a speaker pass, and a remembered voice.
    private static let rows = """
        INSERT INTO transcripts VALUES('a1','s1',100,0,2,'um hello there','speaker-1','ambient');
        INSERT INTO transcripts VALUES('a2','s1',100,3,5,'general kenobi','speaker-2','ambient');
        INSERT INTO transcripts VALUES('d1','d-session',200,0,1,'take a note',NULL,'dictation');
        INSERT INTO transcript_readable VALUES('a1','Hello there.');
        INSERT INTO transcript_words VALUES('a1',0,'um',0,0.4,0.9,0.05,0.05,0);
        INSERT INTO transcript_words VALUES('a1',1,'hello',0.5,1,0.9,0.05,0.05,0);
        INSERT INTO transcript_words VALUES('a1',2,'there',1.1,2,NULL,NULL,NULL,NULL);
        INSERT INTO transcript_words VALUES('a2',0,'general',3,4,0.1,0.8,0.1,0);
        INSERT INTO transcript_words VALUES('a2',1,'kenobi',4,5,0.1,0.8,0.1,0);
        INSERT INTO speaker_labels VALUES('s1','speaker-1','Gina');
        INSERT INTO session_titles VALUES('s1','Standup');
        INSERT INTO capture_events VALUES('e1','s1',100,'started','Ambient microphone capture started.',NULL);
        INSERT INTO dictation_attempts VALUES('attempt','d-session',200,201,'take a note','deliveryFailed',1,202);
        INSERT INTO session_speakers VALUES('s1','speaker-1',X'0000803F00000000',2.0);
        INSERT INTO session_segments VALUES('s1','speaker-1',0,2);
        INSERT INTO people VALUES('p1','Ada',X'000000000000803F',3,50,60);
        """

    /// Builds the file the way the former stores did: TranscriptStore's schema and change feed, then the speaker pass and people tables, each on its own connection.
    private func writeFormerDatabase(version: Int, rows: String = rows, at url: URL? = nil) {
        for sql in [Self.formerTranscriptSchema, Self.formerChangeSchema + "\nPRAGMA user_version=8;", Self.formerSpeakerPassSchema, Self.formerPeopleSchema,
                    rows + "PRAGMA user_version=\(version);"] {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open((url ?? databaseURL).path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
            sqlite3_close(db)
        }
    }

    /// Every object in the file, every row of every table, and the format, as text. Keyed for a file the store has encrypted; plain for one it has not touched.
    private func dump(_ url: URL? = nil) throws -> [String] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let path = (url ?? databaseURL).path
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw StoreError.database("open failed") }
        if try !StoreEncryption.isPlaintext(URL(fileURLWithPath: path)) {
            guard sqlite3_exec(db, StoreKey.scratch.keyStatement, nil, nil, nil) == SQLITE_OK else { throw StoreError.database("key failed") }
        }
        func rows(_ sql: String) throws -> [String] {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw StoreError.database(String(cString: sqlite3_errmsg(db))) }
            var result: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.append((0..<sqlite3_column_count(stmt)).map { index -> String in
                    switch sqlite3_column_type(stmt, index) {
                    case SQLITE_NULL: return "NULL"
                    case SQLITE_BLOB: return (sqlite3_column_blob(stmt, index).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, index))) } ?? Data()).map { String(format: "%02x", $0) }.joined()
                    default: return String(cString: sqlite3_column_text(stmt, index))
                    }
                }.joined(separator: "|"))
            }
            return result
        }
        var result = try rows("PRAGMA user_version")
        result += try rows("SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")
        for table in try rows("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name") {
            // Compare independently created stores without depending on their random identities.
            let columns = table == "transcript_feed_identity" ? "singleton, '<generation>'" : "*"
            result += try rows("SELECT '\(table)', \(columns) FROM \"\(table)\" ORDER BY rowid")
        }
        return result
    }

    func testDatabaseTheFormerStoresWroteOpensWithEveryRowAndNoRebuild() throws {
        writeFormerDatabase(version: 8)
        let before = try dump()
        XCTAssertEqual(before.first, "8")
        do {
            let store = try TranscriptStore(directory: directory, key: .scratch)
            let pass = try SpeakerPassStore(sharing: store)
            let people = try PeopleStore(sharing: store)
            XCTAssertEqual(try store.session(id: "s1").map(\.text), ["Hello there.", "general kenobi"])
            XCTAssertEqual(try store.session(id: "s1").map(\.speakerLabel), ["Gina", nil])
            XCTAssertEqual(try store.sessions().map(\.title), ["Standup"])
            XCTAssertEqual(try store.recent(mode: "dictation").map(\.id), ["d1"])
            XCTAssertEqual(try store.words(sessionID: "s1").map(\.word), ["um", "hello", "there", "general", "kenobi"])
            XCTAssertEqual(try store.words(sessionID: "s1").map(\.probabilities.count), [4, 4, 0, 4, 4])
            XCTAssertEqual(try store.events(sessionID: "s1").map(\.id), ["e1"])
            let attempt = try XCTUnwrap(store.latestRecoverableDictationAttempt())
            XCTAssertEqual(attempt.text, "take a note")
            XCTAssertTrue(attempt.hasGap)
            XCTAssertEqual(try store.changes(since: 0).rows.map(\.transcript.id), ["a2", "d1", "a1"], "The feed the former triggers kept, cleaned row last")
            XCTAssertEqual(try pass.speakers(sessionID: "s1"), [.init(speakerID: "speaker-1", embedding: [1, 0], durationSeconds: 2)])
            XCTAssertEqual(try pass.segments(sessionID: "s1"), [.init(speakerID: "speaker-1", start: 0, end: 2)])
            XCTAssertEqual(try people.list().map(\.name), ["Ada"])
            XCTAssertEqual(try people.list().first?.sampleCount, 3)
        }
        let after = try dump()
        XCTAssertEqual(after.first, "9", "The file is now encrypted, which is what format 9 means")
        XCTAssertFalse(try StoreEncryption.isPlaintext(databaseURL))
        XCTAssertEqual(Set(before.dropFirst()).subtracting(after), [], "Opening preserves every existing object, source row and feed sequence")
        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseURL.path + StoreEncryption.workSuffix), "The working copy is gone once it has replaced the plaintext file")
        _ = try TranscriptStore(directory: directory, key: .scratch)
        XCTAssertEqual(try dump(), after, "Reopening adds no metadata twice and changes no source rows")
    }

    /// What 0.2.6 ran, copied verbatim from its TranscriptStore, SpeakerPassStore and PeopleStore: format 7 has no change feed and still has the older session index.
    private static let release026Schemas = [
        "PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON; PRAGMA foreign_keys=ON; CREATE TABLE IF NOT EXISTS transcripts (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, started_at REAL NOT NULL, start_seconds REAL NOT NULL, end_seconds REAL NOT NULL, text TEXT NOT NULL, speaker_id TEXT, mode TEXT NOT NULL CHECK(mode IN ('ambient','dictation'))); CREATE INDEX IF NOT EXISTS transcript_absolute_time ON transcripts((started_at + start_seconds) DESC, id DESC); CREATE INDEX IF NOT EXISTS transcript_session ON transcripts(session_id); CREATE TABLE IF NOT EXISTS speaker_labels (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY(session_id,speaker_id)); CREATE TABLE IF NOT EXISTS capture_events (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, timestamp REAL NOT NULL, kind TEXT NOT NULL, detail TEXT NOT NULL, duration_seconds REAL CHECK(duration_seconds >= 0)); CREATE INDEX IF NOT EXISTS capture_event_time ON capture_events(timestamp DESC,id DESC); CREATE INDEX IF NOT EXISTS capture_event_session_time ON capture_events(session_id,timestamp DESC,id DESC); CREATE TABLE IF NOT EXISTS session_titles (session_id TEXT PRIMARY KEY, title TEXT NOT NULL); CREATE TABLE IF NOT EXISTS transcript_readable (transcript_id TEXT PRIMARY KEY REFERENCES transcripts(id) ON DELETE CASCADE, text TEXT NOT NULL); CREATE TABLE IF NOT EXISTS session_speakers (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, embedding BLOB NOT NULL, duration_seconds REAL NOT NULL CHECK(duration_seconds >= 0), PRIMARY KEY(session_id, speaker_id)); CREATE TABLE IF NOT EXISTS session_segments (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, start_seconds REAL NOT NULL CHECK(start_seconds >= 0), end_seconds REAL NOT NULL CHECK(end_seconds >= start_seconds)); CREATE INDEX IF NOT EXISTS session_segment_time ON session_segments(session_id, start_seconds); CREATE TABLE IF NOT EXISTS transcript_words (transcript_id TEXT NOT NULL REFERENCES transcripts(id) ON DELETE CASCADE, position INTEGER NOT NULL, word TEXT NOT NULL, start_seconds REAL NOT NULL, end_seconds REAL NOT NULL, p1 REAL, p2 REAL, p3 REAL, p4 REAL, PRIMARY KEY(transcript_id, position)); CREATE TABLE IF NOT EXISTS dictation_attempts (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, started_at REAL NOT NULL, ended_at REAL, text TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('capturing','recognizing','ready','deliveryFailed','deliveryUnverified','delivered','discarded')), has_gap INTEGER NOT NULL DEFAULT 0, updated_at REAL NOT NULL); CREATE INDEX IF NOT EXISTS dictation_attempt_state_time ON dictation_attempts(state, updated_at DESC); PRAGMA user_version=7;",
        "PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS session_speakers (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, embedding BLOB NOT NULL, duration_seconds REAL NOT NULL CHECK(duration_seconds >= 0), PRIMARY KEY(session_id, speaker_id)); CREATE TABLE IF NOT EXISTS session_segments (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, start_seconds REAL NOT NULL CHECK(start_seconds >= 0), end_seconds REAL NOT NULL CHECK(end_seconds >= start_seconds)); CREATE INDEX IF NOT EXISTS session_segment_time ON session_segments(session_id, start_seconds);",
        "PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS people (id TEXT PRIMARY KEY, name TEXT NOT NULL, embedding BLOB NOT NULL, sample_count INTEGER NOT NULL CHECK(sample_count >= 1), created_at REAL NOT NULL, updated_at REAL NOT NULL);",
    ]

    /// The installed 0.2.6 wrote format 7, so this is the file the first launch of this build opens.
    func testDatabaseRelease026WroteOpensWithEveryRowAndGainsOnlyTheChangeFeed() throws {
        for sql in Self.release026Schemas + [Self.rows + "PRAGMA user_version=7;"] {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
            sqlite3_close(db)
        }
        let before = try dump()
        XCTAssertEqual(before.first, "7")
        do {
            let store = try TranscriptStore(directory: directory, key: .scratch)
            let pass = try SpeakerPassStore(sharing: store)
            let people = try PeopleStore(sharing: store)
            XCTAssertEqual(try store.session(id: "s1").map(\.text), ["Hello there.", "general kenobi"])
            XCTAssertEqual(try store.session(id: "s1").map(\.speakerLabel), ["Gina", nil])
            XCTAssertEqual(try store.sessions().map(\.title), ["Standup"])
            XCTAssertEqual(try store.recent(mode: "dictation").map(\.id), ["d1"])
            XCTAssertEqual(try store.words(sessionID: "s1").map(\.word), ["um", "hello", "there", "general", "kenobi"])
            XCTAssertEqual(try store.events(sessionID: "s1").map(\.id), ["e1"])
            XCTAssertTrue(try XCTUnwrap(store.latestRecoverableDictationAttempt()).hasGap)
            XCTAssertEqual(try store.changes(since: 0).rows.map(\.transcript.id), ["a1", "a2", "d1"], "Saved rows join the feed once, in spoken order")
            XCTAssertEqual(try pass.speakers(sessionID: "s1"), [.init(speakerID: "speaker-1", embedding: [1, 0], durationSeconds: 2)])
            XCTAssertEqual(try pass.segments(sessionID: "s1"), [.init(speakerID: "speaker-1", start: 0, end: 2)])
            XCTAssertEqual(try people.list().map(\.name), ["Ada"])
        }
        let after = try dump()
        XCTAssertEqual(after.first, "9")
        XCTAssertEqual(Set(before.dropFirst()).subtracting(after), [], "Every object and row 0.2.6 wrote is still there, unchanged")
        _ = try TranscriptStore(directory: directory, key: .scratch)
        XCTAssertEqual(try dump(), after, "Reopening changes nothing and enqueues no row twice")
    }

    func testNewDatabasePreservesTheFormerSchemaAndAddsFeedMetadata() throws {
        let former = directory.appendingPathComponent("former.sqlite3")
        writeFormerDatabase(version: 8, rows: "", at: former)
        _ = try TranscriptStore(directory: directory, key: .scratch)
        XCTAssertEqual(Set(try dump(former).dropFirst()).subtracting(try dump()), [], "The source schema and original live feed remain intact")
    }

    /// A plaintext file cannot carry format 9 or later: nothing of this line wrote one, so it is refused like any unknown format.
    func testANewerFormatIsRefusedAndLeftAsItIs() throws {
        for version in [9, 10] {
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            writeFormerDatabase(version: version)
            let before = try dump()
            XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch)) { error in
                XCTAssertTrue(error.localizedDescription.contains("format \(version)"), error.localizedDescription)
            }
            XCTAssertEqual(try dump(), before, "A database written by a newer Jot is never deleted by an older one")
            XCTAssertTrue(try StoreEncryption.isPlaintext(databaseURL), "Refusal encrypts nothing")
            XCTAssertEqual(try dump().first, "\(version)")
        }
    }

    /// An encrypted file of a later format is refused the same way, and stays readable with its key.
    func testANewerEncryptedFormatIsRefusedAndLeftAsItIs() throws {
        _ = try TranscriptStore(directory: directory, key: .scratch)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_scratch(databaseURL.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version=10", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let before = try dump()
        XCTAssertEqual(before.first, "10")
        XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch)) { error in
            XCTAssertTrue(error.localizedDescription.contains("format 10"), error.localizedDescription)
        }
        XCTAssertEqual(try dump(), before)
    }

    func testUnsupportedFormatsAreRefusedWithoutChangingHistoryOrNeighbors() throws {
        for version in [0, 6, 9] {
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            writeFormerDatabase(version: version)
            // The refusal must precede switching an existing rollback-journal database to WAL.
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=DELETE", nil, nil, nil), SQLITE_OK)
            sqlite3_close(db)
            let neighbors = ["audio/s1.f32": Data("synthetic audio".utf8), "you.json": Data("synthetic voice".utf8),
                             "transcripts.sqlite3.bak": Data("backup".utf8), "notes.txt": Data("notes".utf8)]
            for (path, data) in neighbors {
                let url = directory.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            }
            let before = try dump()
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: databaseURL.path)
            let permissions = try FileManager.default.attributesOfItem(atPath: databaseURL.path)[.posixPermissions] as? NSNumber
            let bytes = try Data(contentsOf: databaseURL)
            let names = Set(try FileManager.default.subpathsOfDirectory(atPath: directory.path))
            XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch)) { error in
                XCTAssertTrue(error.localizedDescription.contains("format \(version)"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("preserved"), error.localizedDescription)
            }
            XCTAssertEqual(try Data(contentsOf: databaseURL), bytes, "Refusal must not rewrite the format or journal mode")
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: databaseURL.path)[.posixPermissions] as? NSNumber, permissions)
            XCTAssertEqual(Set(try FileManager.default.subpathsOfDirectory(atPath: directory.path)), names)
            XCTAssertEqual(try dump(), before, "Every source row and schema object survives refusal")
            for (path, data) in neighbors {
                XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(path)), data)
            }
        }
    }

    func testUnsupportedFormatWithCommittedWALIsRefusedWithoutCheckpointingOrDeletingIt() throws {
        writeFormerDatabase(version: 6)
        var holder: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &holder), SQLITE_OK)
        defer { sqlite3_close(holder) }
        XCTAssertEqual(sqlite3_exec(holder, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; INSERT INTO transcripts VALUES('wal-only','s1',100,6,7,'synthetic WAL words',NULL,'ambient'); PRAGMA user_version=0;", nil, nil, nil), SQLITE_OK)
        let wal = URL(fileURLWithPath: databaseURL.path + "-wal")
        let shm = URL(fileURLWithPath: databaseURL.path + "-shm")
        let mainBytes = try Data(contentsOf: databaseURL)
        let walBytes = try Data(contentsOf: wal)
        XCTAssertFalse(walBytes.isEmpty)
        XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch)) { error in
            XCTAssertTrue(error.localizedDescription.contains("format 0"), "Read the current format from WAL: \(error.localizedDescription)")
        }
        XCTAssertEqual(try Data(contentsOf: databaseURL), mainBytes)
        XCTAssertEqual(try Data(contentsOf: wal), walBytes, "Committed WAL history must not be checkpointed, rewritten or deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: shm.path))
        XCTAssertTrue(try dump().contains("transcripts|wal-only|s1|100.0|6.0|7.0|synthetic WAL words|NULL|ambient"))
    }

    /// An unreadable or locked file also fails to open without deleting history.
    func testAFileThatCannotBeReadIsNeverDeleted() throws {
        let garbage = Data("not a database, but maybe someone's history".utf8)
        try garbage.write(to: databaseURL)
        XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch))
        XCTAssertEqual(try Data(contentsOf: databaseURL), garbage)
        try FileManager.default.removeItem(at: databaseURL)

        // A connection holding the file exclusively keeps the format from being read at all.
        writeFormerDatabase(version: 6)
        let before = try dump()
        var holder: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &holder), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(holder, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(holder)))
        XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch))
        XCTAssertEqual(sqlite3_exec(holder, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        sqlite3_close(holder)
        XCTAssertEqual(try dump(), before, "A store that could not read the format deleted nothing")
    }

    /// Simulates opening an existing encrypted format-9 database written before `transcript_dictation_time`
    /// and `session_summaries` were added: both additive objects are created/backfilled cleanly while preserving
    /// every existing row, voice signature, feed generation, and `user_version = 9`.
    func testExistingEncryptedFormat9DatabaseGainsDictationPartialIndexAndSummariesWithoutDataLoss() throws {
        let originalGeneration: String
        let expectedChanges: [String]
        do {
            let store = try TranscriptStore(directory: directory, key: .scratch)
            let pass = try SpeakerPassStore(sharing: store)
            let people = try PeopleStore(sharing: store)
            let voice = try UserVoiceStore(sharing: store)
            originalGeneration = store.generation

            let a1 = Transcript(id: "a1", sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), startSeconds: 0, endSeconds: 2, text: "um hello", speakerID: "speaker-1", mode: "ambient")
            let a2 = Transcript(id: "a2", sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), startSeconds: 3, endSeconds: 5, text: "world", speakerID: "speaker-2", mode: "ambient")
            let d1 = Transcript(id: "d1", sessionID: "d-session", startedAt: Date(timeIntervalSince1970: 200), startSeconds: 0, endSeconds: 1, text: "take a note", mode: "dictation")
            for row in [a1, a2, d1] { try store.append(row) }
            XCTAssertTrue(try store.setReadablePhrase(["Hello."], for: [a1]))
            try store.appendWords([StoredWord(transcriptID: "a1", position: 0, word: "hello", startSeconds: 0, endSeconds: 1, probabilities: [0.9])])
            try store.label(sessionID: "s1", speakerID: "speaker-1", name: "Gina")
            try store.setTitle(sessionID: "s1", title: "Standup")
            try store.appendEvent(CaptureEvent(id: "e1", sessionID: "s1", timestamp: Date(timeIntervalSince1970: 100), kind: "started", detail: "Started"))
            try store.saveDictationAttempt(DictationAttempt(id: "att-1", sessionID: "d-session", startedAt: Date(timeIntervalSince1970: 200), text: "take a note", state: .deliveryFailed))
            try pass.replace(sessionID: "s1", result: SpeakerPassResult(segments: [(speaker: "speaker-1", start: 0, end: 2)], speakers: ["speaker-1": [1, 0]], durationSeconds: 2, processingSeconds: 0))
            _ = try people.add(name: "Ada", embedding: [0, 1], now: Date(timeIntervalSince1970: 400))
            _ = try voice.learn([1, 0], heldSeconds: 25, now: Date(timeIntervalSince1970: 500))
            expectedChanges = try store.changes(since: 0).rows.map(\.transcript.id)
        }

        // Strip additive format-9 objects to simulate an older format-9 release on disk.
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_scratch(databaseURL.path, &rawDB), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(rawDB, """
            DROP INDEX IF EXISTS transcript_dictation_time;
            DROP TRIGGER IF EXISTS session_summary_insert;
            DROP TRIGGER IF EXISTS session_summary_delete;
            DROP TRIGGER IF EXISTS session_summary_update;
            DROP TABLE IF EXISTS session_summaries;
            """, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(rawDB)))
        sqlite3_close(rawDB)

        let reopened = try TranscriptStore(directory: directory, key: .scratch)
        let pass = try SpeakerPassStore(sharing: reopened)
        let people = try PeopleStore(sharing: reopened)
        let voice = try UserVoiceStore(sharing: reopened)
        XCTAssertEqual(reopened.generation, originalGeneration)
        XCTAssertEqual(try reopened.session(id: "s1").map(\.text), ["Hello.", "world"])
        XCTAssertEqual(try reopened.session(id: "s1").map(\.speakerLabel), ["Gina", nil])
        XCTAssertEqual(try reopened.sessions(), try reopened.fullSQLSessions())
        XCTAssertEqual(try reopened.sessions().first?.title, "Standup")
        XCTAssertEqual(try reopened.sessions().first?.transcriptCount, 2)
        XCTAssertEqual(try reopened.count(mode: "dictation"), 1)
        XCTAssertEqual(try reopened.recent(mode: "dictation").map(\.id), ["d1"])
        XCTAssertEqual(try reopened.words(sessionID: "s1").map(\.word), ["hello"])
        XCTAssertEqual(try reopened.events(sessionID: "s1").map(\.id), ["e1"])
        XCTAssertEqual(try reopened.latestRecoverableDictationAttempt()?.id, "att-1")
        XCTAssertEqual(try reopened.changes(since: 0).rows.map(\.transcript.id), expectedChanges)
        XCTAssertEqual(try pass.speakers(sessionID: "s1").map(\.speakerID), ["speaker-1"])
        XCTAssertEqual(try people.list().map(\.name), ["Ada"])
        XCTAssertEqual(voice.load()?.sampleCount, 1)

        let plan = try reopened.db.locked {
            try reopened.db.query("EXPLAIN QUERY PLAN SELECT COUNT(*) FROM transcripts t WHERE t.mode = 'dictation'") {
                try $0.string(3)
            }
        }
        XCTAssertTrue(plan.contains { $0.contains("transcript_dictation_time") }, "Upgraded format-9 store must gain dictation partial index: \(plan)")

        let afterUpgrade = try dump()
        XCTAssertEqual(afterUpgrade.first, "9")
        _ = try TranscriptStore(directory: directory, key: .scratch)
        XCTAssertEqual(try dump(), afterUpgrade, "Reopening an upgraded format-9 database is idempotent")
    }

    /// Simulates a crash right after `StoreEncryption.encrypt` replaced a format-7 or format-8 plaintext file,
    /// leaving an encrypted database at version 7 or 8 before the schema migration transaction ran.
    func testEncryptedPreFormat9DatabaseMigratesThroughExplicitLadderWithAllDataPreserved() throws {
        XCTAssertEqual(TranscriptStore.migrations.map(\.fromVersion), [7, 8])
        XCTAssertEqual(TranscriptStore.migrations.map(\.toVersion), [8, 9])

        for version in [7, 8] {
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if version == 7 {
                for sql in Self.release026Schemas + [Self.rows + "PRAGMA user_version=7;"] {
                    var db: OpaquePointer?
                    XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
                    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
                    sqlite3_close(db)
                }
            } else {
                writeFormerDatabase(version: 8)
            }
            try StoreEncryption.encrypt(databaseURL, key: .scratch)
            XCTAssertFalse(try StoreEncryption.isPlaintext(databaseURL))
            XCTAssertEqual(try dump().first, "\(version)")

            let store = try TranscriptStore(directory: directory, key: .scratch)
            let pass = try SpeakerPassStore(sharing: store)
            let people = try PeopleStore(sharing: store)
            XCTAssertEqual(try store.session(id: "s1").map(\.text), ["Hello there.", "general kenobi"])
            XCTAssertEqual(try store.sessions(), try store.fullSQLSessions())
            XCTAssertEqual(try store.count(mode: "dictation"), 1)
            XCTAssertEqual(try store.recent(mode: "dictation").map(\.id), ["d1"])
            XCTAssertEqual(try store.changes(since: 0).rows.map(\.transcript.id), version == 7 ? ["a1", "a2", "d1"] : ["a2", "d1", "a1"])
            XCTAssertEqual(try pass.speakers(sessionID: "s1").map(\.speakerID), ["speaker-1"])
            XCTAssertEqual(try people.list().map(\.name), ["Ada"])
            XCTAssertEqual(try dump().first, "9")
        }
    }

    /// Encrypted databases at unsupported versions (non-empty 0, 6, 10) are refused before any write or schema change.
    func testUnsupportedEncryptedFormatsAreRefusedWithoutChangingFile() throws {
        for version in [0, 6, 10] {
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                let store = try TranscriptStore(directory: directory, key: .scratch)
                try store.append(Transcript(id: "keep", sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), startSeconds: 0, endSeconds: 1, text: "preserved row", mode: "ambient"))
            }
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_scratch(databaseURL.path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=DELETE; PRAGMA user_version=\(version);", nil, nil, nil), SQLITE_OK)
            sqlite3_close(db)

            let beforeDump = try dump()
            let beforeBytes = try Data(contentsOf: databaseURL)
            XCTAssertEqual(beforeDump.first, "\(version)")
            XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch)) { error in
                XCTAssertTrue(error.localizedDescription.contains("format \(version)"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("preserved"), error.localizedDescription)
            }
            XCTAssertEqual(try Data(contentsOf: databaseURL), beforeBytes, "Refusal must not modify encrypted database bytes")
            XCTAssertEqual(try dump(), beforeDump)
        }
    }

}
