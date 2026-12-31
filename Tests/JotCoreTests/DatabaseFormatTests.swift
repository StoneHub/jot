import XCTest
import SQLCipher
@testable import JotCore

/// Encrypted format-9 stores open and backfill additive objects cleanly; unsupported encrypted versions, plaintext databases, and unreadable files are refused without modifying history.
final class DatabaseFormatTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-format-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private var databaseURL: URL { directory.appendingPathComponent("transcripts.sqlite3") }

    private func dump(_ url: URL? = nil) throws -> [String] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let path = (url ?? databaseURL).path
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw StoreError.database("open failed") }
        if try !TranscriptStore.isPlaintext(URL(fileURLWithPath: path)) {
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
            let columns = table == "transcript_feed_identity" ? "singleton, '<generation>'" : "*"
            result += try rows("SELECT '\(table)', \(columns) FROM \"\(table)\" ORDER BY rowid")
        }
        return result
    }

    func testPlaintextDatabasesAreRefusedWithoutModifyingHistoryOrNeighbors() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=DELETE; CREATE TABLE notes(x); INSERT INTO notes VALUES(1); PRAGMA user_version=8;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let neighbors = ["transcripts.sqlite3.bak": Data("backup".utf8), "notes.txt": Data("notes".utf8)]
        for (path, data) in neighbors {
            try data.write(to: directory.appendingPathComponent(path))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: databaseURL.path)
        let permissions = try FileManager.default.attributesOfItem(atPath: databaseURL.path)[.posixPermissions] as? NSNumber
        let bytes = try Data(contentsOf: databaseURL)
        let names = Set(try FileManager.default.subpathsOfDirectory(atPath: directory.path))
        let before = try dump()

        XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch)) { error in
            XCTAssertTrue(error.localizedDescription.contains("unencrypted"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("preserved"), error.localizedDescription)
        }
        XCTAssertEqual(try Data(contentsOf: databaseURL), bytes)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: databaseURL.path)[.posixPermissions] as? NSNumber, permissions)
        XCTAssertEqual(Set(try FileManager.default.subpathsOfDirectory(atPath: directory.path)), names)
        XCTAssertEqual(try dump(), before)
        for (path, data) in neighbors {
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(path)), data)
        }
    }

    func testUnsupportedEncryptedFormatWithCommittedWALIsRefusedWithoutCheckpointingOrDeletingIt() throws {
        do {
            let store = try TranscriptStore(directory: directory, key: .scratch)
            try store.append(Transcript(id: "base", sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), startSeconds: 0, endSeconds: 1, text: "base words", mode: "ambient"))
        }
        var holder: OpaquePointer?
        XCTAssertEqual(sqlite3_open_scratch(databaseURL.path, &holder), SQLITE_OK)
        defer { sqlite3_close(holder) }
        XCTAssertEqual(sqlite3_exec(holder, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; INSERT INTO transcripts VALUES('wal-only','s1',100,6,7,'synthetic WAL words',NULL,'ambient'); PRAGMA user_version=10;", nil, nil, nil), SQLITE_OK)
        let wal = URL(fileURLWithPath: databaseURL.path + "-wal")
        let shm = URL(fileURLWithPath: databaseURL.path + "-shm")
        let mainBytes = try Data(contentsOf: databaseURL)
        let walBytes = try Data(contentsOf: wal)
        XCTAssertFalse(walBytes.isEmpty)
        XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch)) { error in
            XCTAssertTrue(error.localizedDescription.contains("format 10"), "Read the current format from WAL: \(error.localizedDescription)")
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

        do {
            let store = try TranscriptStore(directory: directory, key: .scratch)
            try store.append(Transcript(id: "locked", sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), startSeconds: 0, endSeconds: 1, text: "locked words", mode: "ambient"))
        }
        let before = try dump()
        var holder: OpaquePointer?
        XCTAssertEqual(sqlite3_open_scratch(databaseURL.path, &holder), SQLITE_OK)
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

    /// Encrypted databases at unsupported versions (non-empty 0, 6, 7, 8, 10) are refused before any write or schema change.
    func testUnsupportedEncryptedFormatsAreRefusedWithoutChangingFile() throws {
        for version in [0, 6, 7, 8, 10] {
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
