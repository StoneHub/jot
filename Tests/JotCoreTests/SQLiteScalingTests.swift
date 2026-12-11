import XCTest
import SQLCipher
@testable import JotCore

/// Semantic, concurrency, and scaling regression tests for #208 (incremental recoveryText)
/// and #209 (materialized session summaries & LibraryRows.addCommitted).
final class SQLiteScalingTests: XCTestCase {
    private var directory: URL!
    private let began = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-sqlite-scaling-" + UUID().uuidString)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func row(_ id: String, session: String = "s1", at seconds: Double, duration: Double = 2.0,
                     text: String? = nil, speaker: String? = "S1", mode: String = "ambient",
                     startedAt: Date? = nil) -> Transcript {
        Transcript(id: id, sessionID: session, startedAt: startedAt ?? began,
                   startSeconds: seconds, endSeconds: seconds + duration,
                   text: text ?? "text \(id)", speakerID: mode == "ambient" ? speaker : nil,
                   mode: mode)
    }

    private func assertSummaryParity(_ store: TranscriptStore, sessionIDs: [String], _ step: String,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try store.sessions(limit: LibraryRows.sessionLimit),
                       try store.fullSQLSessions(limit: LibraryRows.sessionLimit),
                       "sessions() diverged from full SQL GROUP BY after \(step)", file: file, line: line)
        for id in sessionIDs {
            XCTAssertEqual(try store.sessionSummary(id: id),
                           try store.fullSQLSessionSummary(id: id),
                           "sessionSummary(\(id)) diverged from full SQL GROUP BY after \(step)", file: file, line: line)
        }
    }

    private func assertLibraryParity(_ rows: LibraryRows, _ store: TranscriptStore, _ step: String,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(rows.recent, try store.recent(limit: LibraryRows.recentLimit),
                       "recent diverged after \(step)", file: file, line: line)
        XCTAssertEqual(rows.sessions, try store.fullSQLSessions(limit: LibraryRows.sessionLimit),
                       "sessions diverged from full SQL after \(step)", file: file, line: line)
    }

    // MARK: - #208 Incremental RecoveryTextWindow semantics & scaling

    func testRecoveryWindowMatchesFullRecoveryTextAcrossAllTransitions() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let holdStart = began.addingTimeInterval(100)
        var window = RecoveryTextWindow(lowerBound: holdStart)

        func verify(_ upperOffset: Double, _ step: String, file: StaticString = #filePath, line: UInt = #line) throws {
            let upper = began.addingTimeInterval(upperOffset)
            let incremental = try store.updateRecoveryText(&window, through: upper)
            let full = try store.recoveryText(from: holdStart, through: upper)
            XCTAssertEqual(incremental, full, "RecoveryTextWindow diverged from full recoveryText after \(step)", file: file, line: line)
        }

        // Pre-hold row ending right at holdStart (must be excluded) and a row straddling holdStart.
        try store.append(row("pre", at: 95, duration: 5, text: "before hold"))
        try store.append(row("edge", at: 98, duration: 5, text: "zero one two three"))
        try store.appendWords([
            StoredWord(transcriptID: "edge", position: 0, word: "zero", startSeconds: 98.0, endSeconds: 99.5, probabilities: []),
            StoredWord(transcriptID: "edge", position: 1, word: "one", startSeconds: 100.0, endSeconds: 101.0, probabilities: []),
            StoredWord(transcriptID: "edge", position: 2, word: "two", startSeconds: 101.5, endSeconds: 102.5, probabilities: []),
            StoredWord(transcriptID: "edge", position: 3, word: "three", startSeconds: 103.0, endSeconds: 104.0, probabilities: []),
        ])
        // Window stops mid-row: only "one" overlaps (100, 101.2).
        try verify(101.2, "initial edge-clipped word")
        XCTAssertEqual(window.text, "one")
        XCTAssertEqual(window.rebuildCount, 1)

        // Advancing upperBound past the straddling row exposes "two" and "three" without a full rebuild.
        try verify(104.5, "straddling row advanced")
        XCTAssertEqual(window.text, "one two three")
        XCTAssertEqual(window.rebuildCount, 1)

        // Legacy row (no word evidence) is included whole, and live cleanup updates its readable text.
        let legacy = row("legacy", at: 105, duration: 2, text: "raw legacy")
        try store.append(legacy)
        try verify(108, "legacy row added")
        XCTAssertEqual(window.text, "one two three raw legacy")
        XCTAssertTrue(try store.setReadablePhrase(["Cleaned legacy."], for: [legacy]))
        try verify(108, "legacy row cleaned")
        XCTAssertEqual(window.text, "one two three Cleaned legacy.")
        XCTAssertEqual(window.rebuildCount, 1)

        // Live cleanup on a word-evidenced row must NOT replace timed words with readable prose.
        let edgeRow = try XCTUnwrap(store.read(id: "edge"))
        XCTAssertTrue(try store.setReadablePhrase(["Zero, one, two, three."], for: [edgeRow]))
        try verify(108, "word-evidenced row cleaned")
        XCTAssertEqual(window.text, "one two three Cleaned legacy.")

        // Dictation row overlapping the hold must be ignored.
        try store.append(row("dict-1", at: 106, duration: 1, text: "dictation ignored", mode: "dictation"))
        try verify(109, "overlapping dictation row")

        // Out-of-order row and tied start times ordered bytewise by id.
        try store.append(row("tie-b", at: 104.5, duration: 0.4, text: "second"))
        try store.append(row("tie-a", at: 104.5, duration: 0.4, text: "first"))
        try verify(110, "out-of-order tied rows")
        XCTAssertEqual(window.text, "one two three first second Cleaned legacy.")

        // Late appendWords arriving after the row was already folded as a legacy row.
        try store.appendWords([
            StoredWord(transcriptID: "legacy", position: 0, word: "timed", startSeconds: 105.0, endSeconds: 105.5, probabilities: []),
            StoredWord(transcriptID: "legacy", position: 1, word: "words", startSeconds: 106.0, endSeconds: 106.5, probabilities: []),
        ])
        try verify(110, "late appendWords on existing row")
        XCTAssertEqual(window.text, "one two three first second timed words")

        // Relabel split replaces one row with two split rows -> triggers rebuild and matches full recoveryText.
        let rebuildsBeforeRelabel = window.rebuildCount
        XCTAssertTrue(try store.relabelSession("s1", speakers: { words in
            words.enumerated().map { $0.offset % 2 == 0 ? "S1" : "S2" }
        }))
        try verify(110, "relabel session split")
        XCTAssertGreaterThan(window.rebuildCount, rebuildsBeforeRelabel, "Relabel split must invalidate and rebuild")

        // Row deletion triggers rebuild and matches full recoveryText.
        let rebuildsBeforeDelete = window.rebuildCount
        try store.deleteTranscripts(ids: ["tie-a"])
        try verify(110, "delete single row")
        XCTAssertGreaterThan(window.rebuildCount, rebuildsBeforeDelete, "Deletion must invalidate and rebuild")

        // UpperBound moving backward triggers rebuild.
        let rebuildsBeforeRewind = window.rebuildCount
        try verify(102.0, "upperBound moved backward")
        XCTAssertGreaterThan(window.rebuildCount, rebuildsBeforeRewind, "Rewinding upperBound must rebuild")

        // Explicit invalidate() forces rebuild and preserves exact output.
        let rebuildsBeforeInvalidate = window.rebuildCount
        window.invalidate()
        try verify(110, "explicit invalidate")
        XCTAssertGreaterThan(window.rebuildCount, rebuildsBeforeInvalidate)

        // Session deletion empties the recovery window cleanly.
        try store.deleteSession(id: "s1")
        try verify(110, "session deleted")
        XCTAssertEqual(window.text, "")
    }

    func testRecoveryWindowScalesLinearlyWithHoldLengthAndIgnoresPriorHistory() throws {
        func measureHold(blocks: Int, priorRows: Int) throws -> (metrics: SQLiteQueryMetrics, rebuilds: Int, text: String) {
            let folder = directory.appendingPathComponent("hold-\(blocks)-\(priorRows)")
            let store = try TranscriptStore(directory: folder, key: .scratch)
            let priorStart = began.addingTimeInterval(-Double(priorRows * 4) - 60)
            for i in 0..<priorRows {
                try store.append(row("prior-\(i)", session: "old-\(i % 10)", at: Double(i * 4), duration: 3,
                                     text: "prior speech \(i)", startedAt: priorStart))
            }
            var window = RecoveryTextWindow(lowerBound: began)
            var total = SQLiteQueryMetrics()
            for b in 1...blocks {
                let offset = Double(b - 1) * 3
                let id = "b-\(b)"
                let words = (0..<6).map { w in
                    StoredWord(transcriptID: id, position: w, word: "w\(b)_\(w)",
                               startSeconds: offset + Double(w) * 0.4, endSeconds: offset + Double(w) * 0.4 + 0.3,
                               probabilities: [])
                }
                try store.append(row(id, session: "hold", at: offset, duration: 3, text: words.map(\.word).joined(separator: " ")))
                try store.appendWords(words)

                store.beginQueryMetrics()
                _ = try store.updateRecoveryText(&window, through: began.addingTimeInterval(offset + 3))
                let m = store.endQueryMetrics()
                total.statements += m.statements
                total.rowsReturned += m.rowsReturned
                total.fullscanSteps += m.fullscanSteps
                total.vmSteps += m.vmSteps
            }
            let expected = try store.recoveryText(from: began, through: began.addingTimeInterval(Double(blocks) * 3))
            XCTAssertEqual(window.text, expected)
            return (total, window.rebuildCount, window.text)
        }

        let oneMin = try measureHold(blocks: 20, priorRows: 0)
        let tenMin = try measureHold(blocks: 200, priorRows: 0)
        let tenMinWithPrior = try measureHold(blocks: 200, priorRows: 2_000)

        XCTAssertEqual(oneMin.rebuilds, 1)
        XCTAssertEqual(tenMin.rebuilds, 1)
        XCTAssertEqual(tenMinWithPrior.rebuilds, 1)

        // 10x longer hold must scale linearly (~10x), never quadratically (~100x).
        XCTAssertLessThan(Double(tenMin.metrics.statements), Double(oneMin.metrics.statements) * 12.0,
                          "Statement count scaled superlinearly: 1m=\(oneMin.metrics.statements), 10m=\(tenMin.metrics.statements)")
        XCTAssertLessThan(Double(tenMin.metrics.vmSteps), Double(oneMin.metrics.vmSteps) * 12.0,
                          "VM steps scaled superlinearly: 1m=\(oneMin.metrics.vmSteps), 10m=\(tenMin.metrics.vmSteps)")
        // 2,000 prior ambient rows must not add a full-history scan.
        XCTAssertLessThan(Double(tenMinWithPrior.metrics.vmSteps), Double(tenMin.metrics.vmSteps) * 1.15,
                          "Prior history leaked into hold scan: 0-prior=\(tenMin.metrics.vmSteps), 2k-prior=\(tenMinWithPrior.metrics.vmSteps)")
    }

    // MARK: - #209 Materialized session summaries & LibraryRows.addCommitted semantics, rollback, concurrency & scaling

    func testSessionSummariesAndAddCommittedMatchFullSQLAcrossAllTransitions() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        var rows = LibraryRows()
        try rows.readRecent(from: store)
        try rows.readSessions(from: store)

        // Title before any rows exist must not materialize an empty session.
        try store.setTitle(sessionID: "meeting", title: "Kickoff")
        try assertSummaryParity(store, sessionIDs: ["meeting"], "title before rows")

        // First block with duplicate row IDs passed to addCommitted + dictation row.
        let r1 = row("r1", session: "meeting", at: 10, duration: 2)
        let r2 = row("r2", session: "meeting", at: 13, duration: 2, speaker: "S2")
        let d1 = row("d1", session: "dict-1", at: 12, duration: 1, mode: "dictation")
        for item in [r1, r2, d1] { try store.append(item) }
        try rows.addCommitted([r1, r1, r2, d1, d1], savedTo: store)
        try assertSummaryParity(store, sessionIDs: ["meeting", "dict-1"], "duplicate IDs in single addCommitted")
        try assertLibraryParity(rows, store, "duplicate IDs in single addCommitted")
        XCTAssertEqual(rows.recent.map(\.id), ["r2", "d1", "r1"], "Duplicate IDs must appear once in recent")

        // Async read already contains rows, then delayed addCommitted arrives twice after cleanup.
        try rows.readRecent(from: store)
        try rows.readSessions(from: store)
        XCTAssertTrue(try store.setReadablePhrase(["Cleaned r1."], for: [r1]))
        try rows.addCommitted([r1, r2], savedTo: store)
        try rows.addCommitted([r1, r2], savedTo: store)
        try assertSummaryParity(store, sessionIDs: ["meeting"], "delayed double addCommitted after cleanup")
        try assertLibraryParity(rows, store, "delayed double addCommitted after cleanup")
        XCTAssertEqual(rows.sessions.first?.transcriptCount, 2, "Must not double count")

        // Title rename and clear.
        try store.setTitle(sessionID: "meeting", title: "Architecture Sync")
        try rows.addCommitted([r2], savedTo: store)
        try assertSummaryParity(store, sessionIDs: ["meeting"], "title rename")
        XCTAssertEqual(rows.sessions.first?.title, "Architecture Sync")
        try store.setTitle(sessionID: "meeting", title: "   ")
        try rows.addCommitted([r2], savedTo: store)
        try assertSummaryParity(store, sessionIDs: ["meeting"], "title cleared")
        XCTAssertNil(rows.sessions.first?.title)

        // Speaker split/regroup changes row count from 2 -> 4 while preserving time bounds.
        try store.appendWords([
            StoredWord(transcriptID: "r1", position: 0, word: "alpha", startSeconds: 10, endSeconds: 10.5, probabilities: []),
            StoredWord(transcriptID: "r1", position: 1, word: "beta", startSeconds: 10.6, endSeconds: 11.2, probabilities: []),
            StoredWord(transcriptID: "r1", position: 2, word: "gamma", startSeconds: 11.3, endSeconds: 12.0, probabilities: []),
        ])
        XCTAssertTrue(try store.relabelSession("meeting", speakers: { _ in ["S1", "S2", "S1"] }))
        try assertSummaryParity(store, sessionIDs: ["meeting"], "relabel split 1 row into 3")
        XCTAssertEqual(try store.sessionSummary(id: "meeting")?.transcriptCount, 4)

        // Delete earliest row (changes startedAt) and latest row (changes lastTranscriptAt).
        let earliest = row("early", session: "meeting", at: 1, duration: 1, startedAt: began.addingTimeInterval(-100))
        let latest = row("late", session: "meeting", at: 50, duration: 4)
        try store.append(earliest)
        try store.append(latest)
        try rows.readRecent(from: store); try rows.readSessions(from: store)
        try assertSummaryParity(store, sessionIDs: ["meeting"], "added earliest and latest rows")

        try store.deleteTranscripts(ids: [earliest.id])
        try rows.addCommitted([earliest], savedTo: store)
        try assertSummaryParity(store, sessionIDs: ["meeting"], "deleted earliest row")
        try assertLibraryParity(rows, store, "deleted earliest row")

        try store.deleteTranscripts(ids: [latest.id])
        try rows.addCommitted([latest], savedTo: store)
        try assertSummaryParity(store, sessionIDs: ["meeting"], "deleted latest row")
        try assertLibraryParity(rows, store, "deleted latest row")

        // Delete entire session.
        try store.deleteSession(id: "meeting")
        try rows.addCommitted([r2], savedTo: store)
        try assertSummaryParity(store, sessionIDs: ["meeting"], "deleted session")
        try assertLibraryParity(rows, store, "deleted session")
        XCTAssertNil(try store.sessionSummary(id: "meeting"))
    }

    func testSessionSummariesRollBackAtomicallyOnAbortedTransactions() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let r1 = row("r1", session: "s1", at: 10, duration: 2)
        try store.append(r1)
        try assertSummaryParity(store, sessionIDs: ["s1"], "initial row")

        // Raw SQLite connection starts a transaction, inserts & deletes rows, then rolls back.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_scratch(directory.appendingPathComponent("transcripts.sqlite3").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            BEGIN IMMEDIATE;
            INSERT INTO transcripts VALUES('rolled-back','s1',1800000000,99,105,'never committed','S1','ambient');
            INSERT INTO transcripts VALUES('ghost-row','ghost-session',1800000000,1,5,'ghost','S1','ambient');
            DELETE FROM transcripts WHERE id = 'r1';
            ROLLBACK;
            """, nil, nil, nil), SQLITE_OK)

        try assertSummaryParity(store, sessionIDs: ["s1", "ghost-session"], "rolled back insert and delete")
        XCTAssertEqual(try store.sessionSummary(id: "s1")?.transcriptCount, 1)
        XCTAssertNil(try store.sessionSummary(id: "ghost-session"))
    }

    func testAddCommittedRefillsFullRecentAndSessionListsAfterDeletesAndRecoversFromErrors() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        for i in 0..<(LibraryRows.sessionLimit + 3) {
            try store.append(row("r\(i)", session: String(format: "s%03d", i), at: Double(i * 10)))
        }
        var rows = LibraryRows()
        try rows.readRecent(from: store)
        try rows.readSessions(from: store)
        XCTAssertEqual(rows.sessions.count, LibraryRows.sessionLimit)
        XCTAssertEqual(rows.recent.count, LibraryRows.recentLimit)

        // Delete the newest row (which is also its session's sole row), then call addCommitted for it.
        let newestRow = rows.recent[0]
        try store.deleteTranscripts(ids: [newestRow.id])
        try rows.addCommitted([newestRow], savedTo: store)
        XCTAssertEqual(rows.sessions.count, LibraryRows.sessionLimit, "Full session list must refill after sole row deletion")
        XCTAssertEqual(rows.recent.count, LibraryRows.recentLimit, "Full recent list must refill after deletion")
        try assertLibraryParity(rows, store, "deleting newest row from full lists")

        // Failure inside addCommitted clears current flags so the next call reloads in full.
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_scratch(directory.appendingPathComponent("transcripts.sqlite3").path, &rawDB), SQLITE_OK)
        defer { sqlite3_close(rawDB) }
        sqlite3_busy_timeout(rawDB, 5_000)
        XCTAssertEqual(sqlite3_exec(rawDB, "ALTER TABLE session_titles RENAME TO hidden_titles", nil, nil, nil), SQLITE_OK)
        let nextRow = row("after-fail", session: "s202", at: 5_000)
        try store.append(nextRow)
        XCTAssertThrowsError(try rows.addCommitted([nextRow], savedTo: store))
        XCTAssertEqual(sqlite3_exec(rawDB, "ALTER TABLE hidden_titles RENAME TO session_titles", nil, nil, nil), SQLITE_OK)
        let recoveryRow = row("recovered", session: "s202", at: 5_010)
        try store.append(recoveryRow)
        try rows.addCommitted([recoveryRow], savedTo: store)
        try assertLibraryParity(rows, store, "recovery after failed addCommitted")
    }

    func testAddCommittedScalesConstantlyWithActiveSessionLength() throws {
        func measureAddCommitted(existingRows: Int) throws -> SQLiteQueryMetrics {
            let folder = directory.appendingPathComponent("summary-\(existingRows)")
            let store = try TranscriptStore(directory: folder, key: .scratch)
            for i in 0..<existingRows {
                try store.append(row("seed-\(i)", session: "active", at: Double(i * 3)))
            }
            var rows = LibraryRows()
            try rows.readRecent(from: store)
            try rows.readSessions(from: store)

            var total = SQLiteQueryMetrics()
            for b in 0..<40 {
                let offset = Double((existingRows + b * 2) * 3)
                let saved = [
                    row("blk-\(b)-a", session: "active", at: offset),
                    row("blk-\(b)-b", session: "active", at: offset + 1.5, speaker: "S2"),
                ]
                for item in saved { try store.append(item) }
                store.beginQueryMetrics()
                try rows.addCommitted(saved, savedTo: store)
                let m = store.endQueryMetrics()
                total.statements += m.statements
                total.rowsReturned += m.rowsReturned
                total.fullscanSteps += m.fullscanSteps
                total.vmSteps += m.vmSteps
            }
            try assertLibraryParity(rows, store, "40 blocks on \(existingRows)-row session")
            return total
        }

        let small = try measureAddCommitted(existingRows: 200)
        let large = try measureAddCommitted(existingRows: 2_000)
        // 10x larger active session must do the exact same O(1) SQL work per block.
        XCTAssertEqual(small.statements, large.statements, "Statement count must not grow with session length")
        XCTAssertEqual(small.statements, 80, "Expected 2 statements/block (1 batch read + 1 PK summary lookup)")
        XCTAssertLessThan(Double(large.vmSteps), Double(small.vmSteps) * 1.15,
                          "VM steps grew with session length: 200=\(small.vmSteps), 2000=\(large.vmSteps)")
    }

    func testConcurrentWritesDeletesAndSummaryReadsStayConsistentWithFullSQL() async throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let executor = StoreExecutor(label: "Jot.scaling.concurrent")
        let base = began

        await withTaskGroup(of: Void.self) { group in
            // Writer 1: appends 100 ambient rows across 3 sessions
            group.addTask {
                for i in 0..<100 {
                    let s = "s-\(i % 3)"
                    let item = Transcript(id: "c-\(i)", sessionID: s, startedAt: base,
                                          startSeconds: Double(i * 2), endSeconds: Double(i * 2 + 1),
                                          text: "concurrent \(i)", speakerID: "S1", mode: "ambient")
                    _ = try? await executor.perform { try store.append(item) }
                }
            }
            // Writer 2: interleaved titles, cleanups, and targeted deletes
            group.addTask {
                for i in 0..<50 {
                    _ = try? await executor.perform {
                        try store.setTitle(sessionID: "s-\(i % 3)", title: i % 5 == 0 ? "" : "Title \(i)")
                        if i > 10 && i % 4 == 0 {
                            try store.deleteTranscripts(ids: ["c-\(i - 10)"])
                        }
                    }
                }
            }
            // Reader: continuously reads sessionSummary & sessions directly on TranscriptStore
            group.addTask {
                for _ in 0..<40 {
                    _ = try? store.sessions(limit: 50)
                    _ = try? store.sessionSummary(id: "s-0")
                    _ = try? store.sessionSummary(id: "s-1")
                    _ = try? store.sessionSummary(id: "s-2")
                }
            }
        }
        await executor.flush()
        try assertSummaryParity(store, sessionIDs: ["s-0", "s-1", "s-2"], "concurrent writes, deletes, titles, and reads")
    }
}
