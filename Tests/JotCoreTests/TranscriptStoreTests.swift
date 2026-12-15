import XCTest
@testable import JotCore

final class TranscriptStoreTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-store-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func transcript(_ id: String, session: String = "session-a", text: String = "hello", seconds: Double = 0) -> Transcript {
        Transcript(id: id, sessionID: session, startedAt: Date(timeIntervalSince1970: 100), startSeconds: seconds, endSeconds: seconds + 2, text: text, speakerID: "speaker-1", mode: "ambient")
    }

    func testSpeakerLabelsAreSessionScopedAndSurviveReopening() throws {
        do {
            let store = try TranscriptStore(directory: directory, key: .scratch)
            try store.append(transcript("a"))
            try store.append(transcript("b", session: "session-b"))
            try store.label(sessionID: "session-a", speakerID: "speaker-1", name: "Gina")
            XCTAssertEqual(try store.read(id: "a")?.speakerLabel, "Gina")
            XCTAssertNil(try store.read(id: "b")?.speakerLabel)
            XCTAssertEqual(try store.metrics().sessionCount, 2)
        }
        let reopened = try TranscriptStore(directory: directory, key: .scratch)
        XCTAssertEqual(try reopened.read(id: "a")?.speakerLabel, "Gina")
        XCTAssertNil(try reopened.read(id: "b")?.speakerLabel)
    }

    func testLiteralSearchDoesNotTreatUserTextAsSQLOrWildcards() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        try store.append(transcript("a", text: "100% done_a\\b isn't a command"))
        try store.append(transcript("b", text: "1000 doneZa/b"))
        XCTAssertEqual(try store.search("% done_").map(\.id), ["a"])
        XCTAssertEqual(try store.search("a\\b").map(\.id), ["a"])
        XCTAssertEqual(try store.search("isn't").map(\.id), ["a"])
        XCTAssertTrue(try store.search("' OR 1=1 --").isEmpty)
        XCTAssertEqual(try store.metrics().transcriptCount, 2)
    }

    func testPaginationIsBoundedAndOrdersSegmentsChronologically() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        for index in 0..<205 { try store.append(transcript(String(index), seconds: Double(index))) }
        XCTAssertEqual(try store.recent(limit: Int.max).count, 200)
        XCTAssertEqual(try store.recent(limit: 2, offset: 2).map(\.id), ["202", "201"])
        XCTAssertEqual(try store.search("hello", limit: 2, offset: 2).map(\.id), ["202", "201"])
        try store.append(Transcript(id: "d", sessionID: "dictation-a", startedAt: Date(timeIntervalSince1970: 100), startSeconds: 0, endSeconds: 1, text: "note", mode: "dictation"))
        XCTAssertEqual(try store.count(mode: "dictation"), 1)
        XCTAssertEqual(try store.count(mode: "ambient"), 205)
        XCTAssertEqual(try store.count(), 206)
        XCTAssertEqual(try store.sessions().first?.lastTranscriptAt, Date(timeIntervalSince1970: 306))
        XCTAssertGreaterThan(try store.metrics().databaseBytes, 0)
    }

    func testSessionReadsRowsInSpokenOrderWithADictationHeldDuringIt() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        try store.append(transcript("before", seconds: 5))
        try store.append(transcript("after", seconds: 20))
        // A dictation row keeps its own start time and an offset of zero.
        let dictation = Transcript(id: "dictation", sessionID: "session-a", startedAt: Date(timeIntervalSince1970: 110),
            startSeconds: 0, endSeconds: 3, text: "note", mode: "dictation")
        try store.append(dictation)
        XCTAssertEqual(try store.session(id: "session-a").map(\.id), ["before", "dictation", "after"])
    }

    func testSessionReadsEveryRowPastTheListLimit() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let ids = (0..<250).map { String(format: "row-%03d", $0) }
        // Saved last row first, so the order comes from the read.
        for (index, id) in ids.enumerated().reversed() {
            try store.append(transcript(id, seconds: Double(index)))
        }
        XCTAssertEqual(try store.session(id: "session-a").map(\.id), ids)
    }

    func testSessionSummaryFindsOneAmbientSessionWithoutTheListLimit() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        try store.append(transcript("a1", session: "session-a"))
        try store.append(transcript("a2", session: "session-a", seconds: 5))
        try store.append(transcript("b", session: "session-b"))
        var dictation = transcript("d", session: "dictation-session"); dictation.mode = "dictation"
        try store.append(dictation)
        try store.setTitle(sessionID: "session-a", title: "Standup")
        let found = try XCTUnwrap(store.sessionSummary(id: "session-a"))
        XCTAssertEqual(found.title, "Standup")
        XCTAssertEqual(found.transcriptCount, 2)
        XCTAssertEqual(found.startedAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(found.lastTranscriptAt, Date(timeIntervalSince1970: 107))
        XCTAssertNil(try store.sessionSummary(id: "dictation-session"), "Sessions are ambient captures only")
        XCTAssertNil(try store.sessionSummary(id: "missing"))
    }

    func testInvalidTranscriptRejectedAndDirectoryRestricted() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        var value = transcript("bad"); value.endSeconds = -1
        XCTAssertThrowsError(try store.append(value))
        value = transcript("bad"); value.mode = "unknown"
        XCTAssertThrowsError(try store.append(value))
        let attrs = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testRecentUsesWallClockSegmentTimeAcrossOverlappingSessions() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        try store.append(transcript("late-ambient", seconds: 100))
        var dictation = transcript("earlier-dictation", session: "dictation-session")
        dictation.startedAt = Date(timeIntervalSince1970: 150)
        dictation.mode = "dictation"
        try store.append(dictation)
        XCTAssertEqual(try store.recent().map(\.id), ["late-ambient", "earlier-dictation"])
    }

    func testRefusesDirectorySymlink() throws {
        let real = directory.appendingPathExtension("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: real) }
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: real)
        XCTAssertThrowsError(try TranscriptStore(directory: directory, key: .scratch))
    }

    func testCaptureEventsPersistWithoutTranscriptsAndFilterSessions() throws {
        do {
            let store = try TranscriptStore(directory: directory, key: .scratch)
            try store.appendEvent(CaptureEvent(id: "start", sessionID: "a", timestamp: Date(timeIntervalSince1970: 100), kind: "start", detail: "Ambient capture started"))
            try store.appendEvent(CaptureEvent(id: "gap", sessionID: "a", timestamp: Date(timeIntervalSince1970: 110), kind: "overflow", detail: "Capture queue dropped a segment", durationSeconds: 3.5))
            try store.appendEvent(CaptureEvent(id: "sleep", sessionID: "b", timestamp: Date(timeIntervalSince1970: 120), kind: "sleep", detail: "Capture paused for sleep"))
            XCTAssertEqual(try store.metrics().transcriptCount, 0)
        }
        let store = try TranscriptStore(directory: directory, key: .scratch)
        XCTAssertEqual(try store.events().map(\.id), ["sleep", "gap", "start"])
        let events = try store.events(sessionID: "a")
        XCTAssertEqual(events.map(\.id), ["gap", "start"])
        XCTAssertEqual(events[0].durationSeconds, 3.5)
        XCTAssertNil(events[1].durationSeconds)
        XCTAssertEqual(try store.events(sessionID: "a", limit: 1, offset: 1).map(\.id), ["start"])
        XCTAssertTrue(try store.events(sessionID: "a' OR 1=1 --").isEmpty)
    }

    func testCaptureEventsBoundedAndInvalidDurationsRejected() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        for index in 0..<205 {
            try store.appendEvent(CaptureEvent(id: String(index), sessionID: "a", timestamp: Date(timeIntervalSince1970: Double(index)), kind: "pause", detail: "Capture paused"))
        }
        XCTAssertEqual(try store.events(limit: Int.max).count, 200)
        XCTAssertEqual(try store.events(limit: 2, offset: 2).map(\.id), ["202", "201"])
        for duration in [-1.0, Double.infinity, Double.nan] {
            XCTAssertThrowsError(try store.appendEvent(CaptureEvent(sessionID: "a", kind: "gap", detail: "Gap", durationSeconds: duration)))
        }
        XCTAssertThrowsError(try store.appendEvent(CaptureEvent(sessionID: "a", kind: "gap", detail: String(repeating: "x", count: 2001))))
    }

    func testSecondaryStoresShareSingleConnectionAndKeepItAlive() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        let people = try PeopleStore(sharing: store)
        let pass = try SpeakerPassStore(sharing: store)
        let voice = try UserVoiceStore(sharing: store)

        // All secondary stores must reuse the exact same SQLiteConnection instance.
        XCTAssertTrue(store.db === people.db, "PeopleStore must share TranscriptStore's SQLiteConnection")
        XCTAssertTrue(store.db === pass.db, "SpeakerPassStore must share TranscriptStore's SQLiteConnection")
        XCTAssertTrue(store.db === voice.db, "UserVoiceStore must share TranscriptStore's SQLiteConnection")

        // Behavioral verification: query tracing on `store` observes statements run through all three secondary stores.
        store.beginQueryMetrics()
        let added = try people.add(name: "Ada", embedding: [1, 0])
        XCTAssertEqual(try people.list().map(\.id), [added.id])
        try pass.replace(sessionID: "s1", result: SpeakerPassResult(segments: [(speaker: "S1", start: 0, end: 2)], speakers: ["S1": [1, 0]], durationSeconds: 2, processingSeconds: 0))
        XCTAssertEqual(try pass.speakers(sessionID: "s1").map(\.speakerID), ["S1"])
        _ = try voice.learn([0, 1], heldSeconds: 20)
        XCTAssertEqual(voice.load()?.sampleCount, 1)
        let metrics = store.endQueryMetrics()
        XCTAssertGreaterThanOrEqual(metrics.statements, 6, "Queries across PeopleStore, SpeakerPassStore, and UserVoiceStore must execute on the shared connection")

        // ARC lifetime safety: releasing a temporary TranscriptStore leaves shared secondary stores operational.
        let detachedDir = directory.appendingPathComponent("detached")
        let detachedPeople: PeopleStore
        let detachedPass: SpeakerPassStore
        let detachedVoice: UserVoiceStore
        do {
            let temporary = try TranscriptStore(directory: detachedDir, key: .scratch)
            detachedPeople = try PeopleStore(sharing: temporary)
            detachedPass = try SpeakerPassStore(sharing: temporary)
            detachedVoice = try UserVoiceStore(sharing: temporary)
            XCTAssertTrue(detachedPeople.db === detachedPass.db)
            XCTAssertTrue(detachedPeople.db === detachedVoice.db)
        }
        _ = try detachedPeople.add(name: "Grace", embedding: [0, 1])
        XCTAssertEqual(try detachedPeople.list().map(\.name), ["Grace"])
        try detachedPass.replace(sessionID: "s2", result: SpeakerPassResult(segments: [(speaker: "S2", start: 0, end: 1)], speakers: ["S2": [0, 1]], durationSeconds: 1, processingSeconds: 0))
        XCTAssertEqual(try detachedPass.segments(sessionID: "s2").count, 1)
        _ = try detachedVoice.learn([1, 0], heldSeconds: 15)
        XCTAssertEqual(detachedVoice.load()?.sampleCount, 1)
    }

    func testTypedStatementAndRowLifetimeGuardPreventsUseAfterStepOrFinalize() throws {
        let store = try TranscriptStore(directory: directory, key: .scratch)
        try store.append(transcript("row-1", text: "first"))
        try store.append(transcript("row-2", text: "second", seconds: 3))

        try store.db.locked {
            var escapedFirstRow: SQLiteRow?
            var seenIDs: [String] = []
            try store.db.forEach("SELECT id FROM transcripts ORDER BY id") { row in
                if let previous = escapedFirstRow {
                    XCTAssertThrowsError(try previous.string(0), "Row from a prior step must be rejected once statement advances")
                } else {
                    escapedFirstRow = row
                }
                seenIDs.append(try row.string(0))
            }
            XCTAssertEqual(seenIDs, ["row-1", "row-2"])
            let stashedFromForEach = try XCTUnwrap(escapedFirstRow)
            XCTAssertThrowsError(try stashedFromForEach.string(0), "Escaped row must be rejected after statement finalizes")

            var escapedSingleRow: SQLiteRow?
            let firstID = try store.db.queryOne("SELECT id FROM transcripts ORDER BY id LIMIT 1") { row -> String in
                escapedSingleRow = row
                return try row.string(0)
            }
            XCTAssertEqual(firstID, "row-1")
            let stashedFromQueryOne = try XCTUnwrap(escapedSingleRow)
            XCTAssertThrowsError(try stashedFromQueryOne.string(0), "Escaped queryOne row must be rejected after return")

            // Typed NULL checks, out-of-range columns, empty non-null blob round-trip, and parameter-count validation.
            try store.db.forEach("SELECT NULL, NULL, NULL, NULL") { row in
                XCTAssertTrue(try row.isNull(0))
                XCTAssertNil(try row.optionalString(0))
                XCTAssertThrowsError(try row.string(0))
                XCTAssertNil(try row.optionalInt64(1))
                XCTAssertThrowsError(try row.int64(1))
                XCTAssertNil(try row.optionalDouble(2))
                XCTAssertThrowsError(try row.double(2))
                XCTAssertNil(try row.optionalBlob(3))
                XCTAssertThrowsError(try row.blob(3))
                XCTAssertThrowsError(try row.string(4))
            }

            let emptyBlob = try store.db.queryOne("SELECT ?", [.blob(Data())]) { row -> Data in
                XCTAssertFalse(try row.isNull(0), "Empty Data() must bind as zero-length blob, not NULL")
                return try row.blob(0)
            }
            XCTAssertEqual(emptyBlob, Data())

            XCTAssertThrowsError(try store.db.query("SELECT ?, ?", [.text("only-one")], map: { try $0.string(0) }))

            // Statement reuse via `withStatement` clears bindings between runs.
            try store.db.withStatement("UPDATE transcripts SET speaker_id = ? WHERE id = ?") { stmt in
                try stmt.run([.text("S9"), .text("row-1")])
                try stmt.run([.null, .text("row-2")])
            }
        }

        XCTAssertEqual(try store.read(id: "row-1")?.speakerID, "S9")
        XCTAssertNil(try store.read(id: "row-2")?.speakerID)
    }
}
