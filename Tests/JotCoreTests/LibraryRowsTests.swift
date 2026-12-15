import XCTest
import SQLCipher
@testable import JotCore

/// Recent rows and Sessions fold in each committed recognition block instead of reading the store again. Every fold must leave what a full read would return.
final class LibraryRowsTests: XCTestCase {
    private var directory: URL!
    /// A start time with sub-second digits, as the recognizer's clock gives, so a date that does not round-trip through the store shows.
    private let began = Date(timeIntervalSinceReferenceDate: 780_000_000.123_456_8)

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-library-rows-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func row(_ id: String, session: String, at seconds: Double, speaker: String? = "S1", mode: String = "ambient", startedAt: Date? = nil) -> Transcript {
        Transcript(id: id, sessionID: session, startedAt: startedAt ?? began, startSeconds: seconds, endSeconds: seconds + 1.5,
                   text: "text \(id)", speakerID: mode == "ambient" ? speaker : nil, mode: mode, speakerLabel: "stale name")
    }

    private func assertMatchesFullRead(_ rows: LibraryRows, _ store: TranscriptStore, _ step: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(rows.recent, try store.recent(limit: LibraryRows.recentLimit), "recent rows after \(step)", file: file, line: line)
        XCTAssertEqual(rows.sessions, try store.sessions(limit: LibraryRows.sessionLimit), "sessions after \(step)", file: file, line: line)
        XCTAssertEqual(rows.sessions, try store.fullSQLSessions(limit: LibraryRows.sessionLimit), "full SQL sessions after \(step)", file: file, line: line)
    }

    /// Saves one block's rows and folds them in through `addCommitted`, as `SessionLibrary.didSave` does.
    private func block(_ saved: [Transcript], into rows: inout LibraryRows, _ store: TranscriptStore) throws {
        for transcript in saved { try store.append(transcript) }
        try rows.addCommitted(saved, savedTo: store)
    }

    func testDelayedCommittedBlockUsesCurrentTextAndCountsEachIDOnce() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let saved = [row("first", session: "session", at: 1), row("deleted", session: "session", at: 3)]
        for item in saved { try store.append(item) }
        var rows = LibraryRows()
        try rows.readRecent(from: store); try rows.readSessions(from: store)
        // The snapshot already includes the block; edits finish before its
        // queued screen update receives its turn, even if delivered twice.
        XCTAssertTrue(try store.setReadablePhrase(["Cleaned text."], for: [saved[0]]))
        try store.deleteTranscripts(ids: [saved[1].id])
        try rows.addCommitted(saved, savedTo: store)
        try rows.addCommitted(saved, savedTo: store)
        try assertMatchesFullRead(rows, store, "a delayed block delivered twice after edits")
        XCTAssertEqual(rows.recent.map(\.text), ["Cleaned text."])
        XCTAssertEqual(rows.sessions.first?.transcriptCount, 1)
    }

    func testFoldedBlocksMatchAFullReadThroughCleanupAndEdits() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        for index in 0..<30 { try store.append(row("old-\(index)", session: "old-\(index % 3)", at: Double(index))) }
        try store.label(sessionID: "live", speakerID: "S2", name: "Ada")
        var rows = LibraryRows()
        try rows.readRecent(from: store); try rows.readSessions(from: store)
        try assertMatchesFullRead(rows, store, "the first read")

        // A new session, a block of two speakers, one named, and a dictation held during it, which Sessions leaves out.
        try block([row("a1", session: "live", at: 100), row("a2", session: "live", at: 101, speaker: "S2")], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a new session's first block")
        try block([row("a3", session: "live", at: 103), row("d1", session: "live", at: 102.5, mode: "dictation")], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a block with a dictation row")
        // Rows that start together order by id, and a row older than every recent one stays out of them but counts in its session.
        try block([row("a5", session: "live", at: 104), row("a4", session: "live", at: 104), row("late", session: "old-1", at: 0.5)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "tied and late rows")
        // A meeting names its session before any row is saved.
        try store.setTitle(sessionID: "meeting", title: "Standup")
        try rows.readSessions(from: store)
        try block([row("m1", session: "meeting", at: 110)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a titled session's first row")

        // Cleanup replaces the text of saved rows in place.
        let phrase = try store.session(id: "live").filter { $0.mode == "ambient" }.suffix(2).map { $0 }
        let cleaned = phrase.map { $0.text.uppercased() }
        XCTAssertTrue(try store.setReadablePhrase(cleaned, for: phrase))
        rows.replace(texts: Dictionary(uniqueKeysWithValues: zip(phrase.map(\.id), cleaned)))
        try assertMatchesFullRead(rows, store, "cleanup")

        // Edits outside a block read in full; blocks after them fold onto that read.
        try store.label(sessionID: "live", speakerID: "S1", name: "Grace")
        try rows.readRecent(from: store)
        try block([row("a6", session: "live", at: 120)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a speaker name, then a block")
        try store.deleteTranscripts(ids: ["a5", "m1"])
        try rows.readRecent(from: store); try rows.readSessions(from: store)
        try block([row("a7", session: "live", at: 121)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a delete, then a block")
        try store.deleteSession(id: "old-2")
        try store.setTitle(sessionID: "live", title: "Renamed")
        try rows.readRecent(from: store); try rows.readSessions(from: store)
        try block([row("a8", session: "live", at: 122, speaker: "S2")], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a session delete and a title, then a block")

        // A regroup splits a row in two.
        try store.append(row("w", session: "regroup", at: 130))
        try store.appendWords([StoredWord(transcriptID: "w", position: 0, word: "one", startSeconds: 130, endSeconds: 130.5, probabilities: []),
                               StoredWord(transcriptID: "w", position: 1, word: "two", startSeconds: 130.6, endSeconds: 131, probabilities: [])])
        XCTAssertTrue(try store.relabelSession("regroup", speakers: { _ in ["S1", "S2"] }))
        try rows.readRecent(from: store); try rows.readSessions(from: store)
        try block([row("a9", session: "live", at: 140)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a regroup, then a block")
    }

    func testAFullSessionListTakesANewSessionAndOneBeyondIt() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        for index in 0..<(LibraryRows.sessionLimit + 5) {
            try store.append(row("r\(index)", session: String(format: "s%03d", index), at: Double(index) * 10))
        }
        var rows = LibraryRows()
        try rows.readRecent(from: store); try rows.readSessions(from: store)
        XCTAssertEqual(rows.sessions.count, LibraryRows.sessionLimit)
        try block([row("new", session: "fresh", at: 5_000)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a new session on a full list")
        // s000 fell off the list; a row late in it brings it back ahead of the rest.
        try block([row("back", session: "s000", at: 6_000)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a row for a session beyond the list")
        // Sessions that end together order by id.
        try block([row("tie-b", session: "tie-b", at: 7_000), row("tie-a", session: "tie-a", at: 7_000)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "two sessions ending together")
    }

    func testAFailedFoldReadsInFullOnTheNextBlock() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        var rows = LibraryRows()
        try block([row("a", session: "live", at: 1)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a fold before any read")
        rename("speaker_labels", to: "hidden_labels")
        XCTAssertThrowsError(try block([row("b", session: "live", at: 2)], into: &rows, store))
        rename("hidden_labels", to: "speaker_labels")
        try block([row("c", session: "live", at: 3)], into: &rows, store)
        try assertMatchesFullRead(rows, store, "a failed fold, then a block")
    }

    func testDictationRowsMergeAndReplaceInTheDictationsPage() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        for index in 0..<60 {
            try store.append(row("d\(index)", session: "dictation-\(index)", at: Double(index) * 3, mode: "dictation"))
            try store.append(row("a\(index)", session: "live", at: Double(index) * 3 + 1))
        }
        let page = 51
        var found = try store.recent(mode: "dictation", limit: page)
        XCTAssertEqual(try store.count(mode: "dictation"), 60)
        for index in 60..<64 {
            let saved = [row("d\(index)", session: "dictation-\(index)", at: Double(index) * 3, mode: "dictation")]
            for transcript in saved { try store.append(transcript) }
            let committed = try store.read(ids: saved.map(\.id))
            found = LibraryRows.newest(committed, merging: found, limit: page)
            XCTAssertEqual(found, try store.recent(mode: "dictation", limit: page))
        }
        XCTAssertEqual(try store.count(mode: "dictation"), 64)
        let cleaned = ["d63": "Cleaned."]
        try store.setReadablePhrase(["Cleaned."], for: [found[0]])
        XCTAssertEqual(LibraryRows.replacing(cleaned, in: found), try store.recent(mode: "dictation", limit: page))
    }

    /// Issue #413: deterministic SQLite work and parity on a seeded encrypted store for `addCommitted`,
    /// `count(mode: "dictation")`, and dictation pagination (`recent(mode: "dictation", ...)`).
    /// Growing ambient history 4x must not grow `addCommitted` or dictation count/page SQLite work.
    func testAddCommittedAndDictationQueriesUseBoundedSQLiteWorkOnSeededEncryptedStore() throws {
        struct Measurement {
            let addCommitted: SQLiteQueryMetrics
            let dictationCount: SQLiteQueryMetrics
            let dictationPage: SQLiteQueryMetrics
        }

        let dictationCount = 100
        let expectedDictationIDs = (0..<dictationCount).reversed().map { String(format: "dict-%03d", $0) }
        let blocks = 30

        func measure(ambientCount: Int) throws -> Measurement {
            let folder = directory.appendingPathComponent("seeded-\(ambientCount)")
            let store = try TranscriptStore(directory: folder, key: .scratch)
            try seedEncrypted(ambientCount: ambientCount, dictationCount: dictationCount, into: store)
            XCTAssertFalse(try StoreEncryption.isPlaintext(folder.appendingPathComponent("transcripts.sqlite3")),
                           "Seeded store must remain encrypted on disk")

            // Verify query plans use the dictation partial index for both count and page reads.
            let countPlan = try store.db.locked {
                try store.db.query("EXPLAIN QUERY PLAN SELECT COUNT(*) FROM transcripts t WHERE t.mode = 'dictation'") {
                    try $0.string(3)
                }
            }
            XCTAssertTrue(countPlan.contains { $0.contains("transcript_dictation_time") },
                          "count(mode: dictation) must use transcript_dictation_time: \(countPlan)")
            let pagePlan = try store.db.locked {
                try store.db.query("""
                    EXPLAIN QUERY PLAN
                    SELECT t.id,t.session_id,t.started_at,t.start_seconds,t.end_seconds,COALESCE(r.text,t.text),t.speaker_id,t.mode,l.name
                    FROM transcripts t
                    LEFT JOIN transcript_readable r ON r.transcript_id=t.id
                    LEFT JOIN speaker_labels l ON t.session_id=l.session_id AND t.speaker_id=l.speaker_id
                    WHERE t.mode = 'dictation'
                    ORDER BY (t.started_at + t.start_seconds) DESC,t.id DESC
                    LIMIT 51 OFFSET 0
                    """) { try $0.string(3) }
            }
            XCTAssertTrue(pagePlan.contains { $0.contains("transcript_dictation_time") },
                          "recent(mode: dictation) must use transcript_dictation_time: \(pagePlan)")

            // 1. Dictation count and paginated reads (all ambient rows are newer than dictations, worst-case without partial index).
            store.beginQueryMetrics()
            let counted = try store.count(mode: "dictation")
            let countMetrics = store.endQueryMetrics()
            XCTAssertEqual(counted, dictationCount)

            store.beginQueryMetrics()
            let page1 = try store.recent(mode: "dictation", limit: 51, offset: 0)
            let pageMetrics = store.endQueryMetrics()
            let page2 = try store.recent(mode: "dictation", limit: 51, offset: 50)
            XCTAssertEqual(page1.count, 51)
            XCTAssertEqual(page2.count, dictationCount - 50)
            XCTAssertEqual(page1[50].id, page2[0].id, "Lookahead row at offset 50 must match start of page 2")
            XCTAssertEqual(Array(page1.prefix(50)).map(\.id) + page2.map(\.id), expectedDictationIDs)
            XCTAssertTrue((page1 + page2).allSatisfy { $0.mode == "dictation" })

            // 2. Real `addCommitted` path across 30 blocks on a seeded store.
            try store.label(sessionID: "live", speakerID: "S1", name: "Ada")
            var rows = LibraryRows()
            try rows.readRecent(from: store)
            try rows.readSessions(from: store)
            var addMetrics = SQLiteQueryMetrics()
            for index in 0..<blocks {
                let offset = 1_000_000 + Double(index) * 3
                let saved = [
                    row("block-\(index)-a", session: "live", at: offset),
                    row("block-\(index)-b", session: "live", at: offset + 1.5, speaker: "S2"),
                ]
                for transcript in saved { try store.append(transcript) }
                store.beginQueryMetrics()
                try rows.addCommitted(saved, savedTo: store)
                let m = store.endQueryMetrics()
                addMetrics.statements += m.statements
                addMetrics.rowsReturned += m.rowsReturned
                addMetrics.fullscanSteps += m.fullscanSteps
                addMetrics.vmSteps += m.vmSteps
            }
            try assertMatchesFullRead(rows, store, "\(blocks) committed blocks on \(ambientCount) seeded ambient rows")
            return Measurement(addCommitted: addMetrics, dictationCount: countMetrics, dictationPage: pageMetrics)
        }

        let small = try measure(ambientCount: 2_000)
        let large = try measure(ambientCount: 8_000)

        // addCommitted: O(1) per block regardless of store size.
        XCTAssertEqual(small.addCommitted.statements, Int64(blocks * 2), "Expected 2 statements/block (batch read + PK summary)")
        XCTAssertEqual(large.addCommitted.statements, small.addCommitted.statements)
        XCTAssertEqual(small.addCommitted.fullscanSteps, 0)
        XCTAssertEqual(large.addCommitted.fullscanSteps, 0)
        XCTAssertLessThan(Double(large.addCommitted.vmSteps), Double(small.addCommitted.vmSteps) * 1.15,
                          "addCommitted VM steps grew with store size: 2k=\(small.addCommitted.vmSteps), 8k=\(large.addCommitted.vmSteps)")

        // count(mode: "dictation"): scans only the dictation partial index, independent of 4x ambient growth.
        XCTAssertEqual(small.dictationCount.statements, 1)
        XCTAssertEqual(large.dictationCount.statements, 1)
        XCTAssertEqual(large.dictationCount.fullscanSteps, small.dictationCount.fullscanSteps,
                       "Dictation count scanned ambient rows: 2k=\(small.dictationCount.fullscanSteps), 8k=\(large.dictationCount.fullscanSteps)")
        XCTAssertLessThanOrEqual(large.dictationCount.fullscanSteps, Int64(dictationCount))
        XCTAssertLessThan(Double(large.dictationCount.vmSteps), Double(small.dictationCount.vmSteps) * 1.15,
                          "Dictation count VM steps grew with ambient rows: 2k=\(small.dictationCount.vmSteps), 8k=\(large.dictationCount.vmSteps)")

        // recent(mode: "dictation", limit: 51): walks only 51 partial-index entries, skipping all 8,000 newer ambient rows.
        XCTAssertEqual(small.dictationPage.statements, 1)
        XCTAssertEqual(large.dictationPage.statements, 1)
        XCTAssertEqual(large.dictationPage.fullscanSteps, small.dictationPage.fullscanSteps,
                       "Dictation page scanned ambient rows: 2k=\(small.dictationPage.fullscanSteps), 8k=\(large.dictationPage.fullscanSteps)")
        XCTAssertLessThanOrEqual(large.dictationPage.fullscanSteps, 55)
        XCTAssertLessThan(Double(large.dictationPage.vmSteps), Double(small.dictationPage.vmSteps) * 1.15,
                          "Dictation page VM steps grew with ambient rows: 2k=\(small.dictationPage.vmSteps), 8k=\(large.dictationPage.vmSteps)")
    }

    /// Seeds `dictationCount` older dictations followed by `ambientCount` newer ambient rows across 150 sessions
    /// directly inside one transaction on the encrypted store so triggers and partial indexes stay consistent.
    private func seedEncrypted(ambientCount: Int, dictationCount: Int, into store: TranscriptStore) throws {
        try store.db.locked {
            try store.db.transaction {
                try store.db.withStatement("INSERT INTO transcripts(id,session_id,started_at,start_seconds,end_seconds,text,speaker_id,mode) VALUES(?,?,?,?,?,?,?,?)") { stmt in
                    for index in 0..<dictationCount {
                        let seconds = Double(index) * 4
                        try stmt.run([
                            .text(String(format: "dict-%03d", index)),
                            .text("dictation-\(index)"),
                            .date(began),
                            .double(seconds),
                            .double(seconds + 2),
                            .text("seeded dictation \(index)"),
                            .null,
                            .text("dictation"),
                        ])
                    }
                    for index in 0..<ambientCount {
                        let seconds = 10_000 + Double(index) * 4
                        try stmt.run([
                            .text("seed-\(index)"),
                            .text("seed-session-\(index % 150)"),
                            .date(began),
                            .double(seconds),
                            .double(seconds + 3),
                            .text("seeded row \(index) with a sentence of ordinary length for a spoken phrase"),
                            .text("S\(index % 3 + 1)"),
                            .text("ambient"),
                        ])
                    }
                }
            }
        }
    }

    /// Renames a table over a second connection, so the store's next query of it fails, or works again.
    private func rename(_ name: String, to newName: String) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_scratch(directory.appendingPathComponent("transcripts.sqlite3").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5_000)
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE \(name) RENAME TO \(newName)", nil, nil, nil), SQLITE_OK)
    }
}
