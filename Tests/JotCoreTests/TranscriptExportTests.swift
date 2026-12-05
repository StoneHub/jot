import XCTest
@testable import JotCore

final class TranscriptExportTests: XCTestCase {
    private let started = Date(timeIntervalSince1970: 1_700_000_000)
    private func row(_ start: Double, _ end: Double, _ text: String, speaker: String?, mode: String = "ambient", session: String = "s") -> Transcript {
        Transcript(sessionID: session, startedAt: started, startSeconds: start, endSeconds: end, text: text, speakerID: speaker, mode: mode)
    }

    func testUnfinishedSentenceContinuedByUnattributedRowInheritsTheSpeaker() {
        let folded = TranscriptGrouping.foldContinuations([
            row(0, 2, "So the resource owner is", speaker: "speaker-1"),
            row(2.3, 3, "the firm.", speaker: nil),
            row(3.2, 4, "Right.", speaker: "speaker-2")
        ])
        XCTAssertEqual(folded.map(\.speakerID), ["speaker-1", "speaker-1", "speaker-2"])
    }

    func testFoldStopsAtSentenceEndsLongPausesOverlapAndDictation() {
        let folded = TranscriptGrouping.foldContinuations([
            row(0, 2, "That is done.", speaker: "speaker-1"),
            row(2.2, 3, "next thing", speaker: nil),
            row(3, 4, "and then we", speaker: "speaker-1"),
            row(6, 7, "wait too long", speaker: nil),
            row(7, 8, "both talking", speaker: "overlap"),
            row(8.1, 9, "at once", speaker: nil),
            row(9, 10, "typed this", speaker: "speaker-1", mode: "dictation"),
            row(10.1, 11, "not ambient", speaker: nil)
        ])
        XCTAssertEqual(folded.map(\.speakerID), ["speaker-1", nil, "speaker-1", nil, "overlap", nil, "speaker-1", nil])
    }

    func testFoldChainsThroughSeveralFragmentsOfOneSentence() {
        let folded = TranscriptGrouping.foldContinuations([
            row(0, 1, "the client gets", speaker: "speaker-1"),
            row(1.2, 2, "an auth URL and", speaker: nil),
            row(2.1, 3, "sends the user there.", speaker: nil),
            row(3.5, 4, "then what", speaker: nil)
        ])
        XCTAssertEqual(folded.map(\.speakerID), ["speaker-1", "speaker-1", "speaker-1", nil])
    }

    func testSeededSpeakerCarriesAcrossBlockUntilAConfidentChange() {
        // A short uncertain opening keeps the carried speaker; a confident run after a pause still switches.
        let words = [AttributedWord(text: "and then", start: 0, end: 0.6, probabilities: [0.3, 0.3]),
                     AttributedWord(text: "no way", start: 3.0, end: 4.5, probabilities: [0.1, 0.9])]
        XCTAssertEqual(TranscriptGrouping.turns(words, tuning: .init()).map(\.speaker), [nil, "speaker-2"])
        XCTAssertEqual(TranscriptGrouping.turns(words, tuning: .init(), continuing: "speaker-1").map(\.speaker), ["speaker-1", "speaker-2"])
    }

    func testParagraphsMergeSameSpeakerWithinWindowAndMarkdownNamesSpeakers() {
        var labeled = row(0, 1, "Hello there", speaker: "speaker-1"); labeled.speakerLabel = "Innocent"
        var second = row(1.5, 2, "again", speaker: "speaker-1"); second.speakerLabel = "Innocent"
        let rows = [labeled, second, row(12, 13, "later", speaker: "speaker-1"), row(13, 14, "hi", speaker: "speaker-2")]
        let merged = TranscriptExport.paragraphs(rows)
        XCTAssertEqual(merged.map(\.text), ["Hello there again", "later", "hi"])
        let session = TranscriptSession(sessionID: "s", startedAt: started, lastTranscriptAt: started.addingTimeInterval(14), transcriptCount: 4)
        let text = TranscriptExport.markdown(session: session, rows: rows)
        XCTAssertTrue(text.contains("**[0:00:00] Innocent:** Hello there again"), text)
        XCTAssertTrue(text.contains("**[0:00:13] Speaker 2:** hi"), text)
        XCTAssertTrue(text.contains("4 segments, 0:00:14 of audio"), text)
    }

    func testMarkdownUsesTheTunedParagraphPauseLikeSessions() throws {
        // Gaps of 2 s: past the default 1.5 s pause, within a tuned 2.4 s one.
        let rows = [row(0, 1, "We should ship", speaker: "speaker-1"), row(3, 4, "on Friday.", speaker: nil),
                    row(6, 7, "Agreed.", speaker: "speaker-2"), row(9, 10, "Then tests.", speaker: "speaker-2"),
                    row(10.5, 11, "typed note", speaker: "speaker-2", mode: "dictation")]
        let session = TranscriptSession(sessionID: "s", startedAt: started, lastTranscriptAt: started.addingTimeInterval(11), transcriptCount: 5)
        var tuning = TranscriptionTuning(); tuning.paragraphPause = 2.4

        XCTAssertEqual(TranscriptExport.readingParagraphs(rows, tuning: .init()).map(\.text),
                       ["We should ship", "on Friday.", "Agreed.", "Then tests.", "typed note"])
        XCTAssertEqual(TranscriptExport.readingParagraphs(rows, tuning: tuning).map(\.text),
                       ["We should ship on Friday.", "Agreed. Then tests.", "typed note"], "Mode still separates paragraphs")
        XCTAssertTrue(TranscriptExport.markdown(session: session, rows: rows).contains("**[0:00:03] Unattributed:** on Friday."))

        // The Sessions pipeline as SessionLibrary built it before sharing readingParagraphs.
        let sessions = TranscriptExport.paragraphs(TranscriptGrouping.foldContinuations(rows, gap: 2.4), mergeWithin: 2.4)
            .map { "**[\(TranscriptExport.clock($0.startSeconds))] \(TranscriptExport.speakerName($0)):** \($0.text)" }
        XCTAssertEqual(sessions, ["**[0:00:00] Speaker 1:** We should ship on Friday.", "**[0:00:06] Speaker 2:** Agreed. Then tests.",
                                  "**[0:00:10] Speaker 2:** typed note"])
        let exported = TranscriptExport.markdown(session: session, rows: rows, tuning: tuning)
        XCTAssertEqual(exported.components(separatedBy: "\n").filter { $0.hasPrefix("**[") }, sessions)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try TranscriptExport.write(session: session, rows: rows, directory: directory, tuning: tuning)
        XCTAssertEqual(try String(contentsOf: url), exported)

        // Export bounds the pause as Sessions does: 10 s acts as 2.5 s, so a 3 s gap still separates.
        var excessive = TranscriptionTuning(); excessive.paragraphPause = 10
        let apart = [row(0, 1, "First.", speaker: "speaker-1"), row(4, 5, "Second.", speaker: "speaker-1")]
        XCTAssertEqual(TranscriptExport.readingParagraphs(apart, tuning: excessive).map(\.text), ["First.", "Second."])
    }

    func testHistoryNameSharesSpeakerWordingWithExportExceptForRowsWithoutASpeaker() {
        var labeled = row(0, 1, "hi", speaker: "speaker-1"); labeled.speakerLabel = "Innocent"
        var blankLabel = row(0, 1, "hi", speaker: nil); blankLabel.speakerLabel = ""
        let cases: [(Transcript, history: String, export: String)] = [
            (labeled, "Innocent", "Innocent"),
            (row(0, 1, "hi", speaker: "speaker-2"), "Speaker 2", "Speaker 2"),
            (row(0, 1, "hi", speaker: "overlap"), "Overlap", "Overlap"),
            (row(0, 1, "hi", speaker: nil), "Unknown speaker", "Unattributed"),
            (blankLabel, "Unknown speaker", "Unattributed"),
            (row(0, 1, "hi", speaker: nil, mode: "dictation"), "Dictation", "Unattributed")
        ]
        for (transcript, history, export) in cases {
            XCTAssertEqual(TranscriptExport.historyName(transcript), history)
            XCTAssertEqual(TranscriptExport.speakerName(transcript), export)
        }
    }

    func testCollidingExportsAndRepeatedExportsPreserveExistingFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = TranscriptSession(sessionID: "first", startedAt: started, lastTranscriptAt: started, transcriptCount: 1, title: "Review")
        let second = TranscriptSession(sessionID: "second", startedAt: started, lastTranscriptAt: started, transcriptCount: 1, title: "Review")
        let firstURL = try TranscriptExport.write(session: first, rows: [row(0, 1, "First meeting", speaker: nil)], directory: directory)
        try "User-edited export".write(to: firstURL, atomically: true, encoding: .utf8)
        let secondURL = try TranscriptExport.write(session: second, rows: [row(0, 1, "Second meeting", speaker: nil)], directory: directory)
        let repeatedURL = try TranscriptExport.write(session: second, rows: [row(0, 2, "Updated meeting", speaker: nil)], directory: directory)
        XCTAssertEqual(Set([firstURL, secondURL, repeatedURL]).count, 3)
        XCTAssertEqual(try String(contentsOf: firstURL), "User-edited export")
        XCTAssertTrue(try String(contentsOf: secondURL).contains("Second meeting"))
        XCTAssertTrue(try String(contentsOf: repeatedURL).contains("Updated meeting"))
    }

    func testDictationRowsInAListeningSessionShowWhenTheyWereSpoken() {
        // A dictation row keeps its hold's own start with offset 0; ambient rows count from the session start.
        let dictation = Transcript(sessionID: "s", startedAt: started.addingTimeInterval(65), startSeconds: 0, endSeconds: 2, text: "typed note", mode: "dictation")
        let rows = [row(0, 3, "Morning all.", speaker: "speaker-1"), dictation, row(70, 72, "Next item.", speaker: "speaker-1")]
        let timed = TranscriptExport.sessionTimed(rows)
        XCTAssertEqual(timed.map(\.startSeconds), [0, 65, 70])
        XCTAssertEqual(timed[1].endSeconds, 67)
        XCTAssertEqual(timed.map { $0.startedAt.addingTimeInterval($0.startSeconds) }, rows.map { $0.startedAt.addingTimeInterval($0.startSeconds) }, "Absolute times are unchanged")
        let session = TranscriptSession(sessionID: "s", startedAt: started, lastTranscriptAt: started.addingTimeInterval(72), transcriptCount: 3)
        let text = TranscriptExport.markdown(session: session, rows: rows)
        XCTAssertTrue(text.contains("**[0:01:05] Unattributed:** typed note"), text)
        XCTAssertEqual(TranscriptExport.readingParagraphs(rows, tuning: .init()).map(\.startSeconds), [0, 65, 70])
        // A dictation spoken before the first ambient row moves the clock back rather than sharing 0:00:00 with it.
        let early = Transcript(sessionID: "s", startedAt: started.addingTimeInterval(-4), startSeconds: 0, endSeconds: 1, text: "early", mode: "dictation")
        XCTAssertEqual(TranscriptExport.sessionTimed([early] + rows).map(\.startSeconds), [0, 4, 69, 74])
        // A session of dictation rows alone keeps its rows as they are.
        XCTAssertEqual(TranscriptExport.sessionTimed([dictation]), [dictation])
    }

    func testADictationAmbientAlsoHeardAppearsOnce() {
        // A hold from 4s to 10s; ambient heard the same words in two rows with speakers.
        let dictation = Transcript(sessionID: "s", startedAt: started.addingTimeInterval(4), startSeconds: 0, endSeconds: 6, text: "find a way to remove half the code", mode: "dictation")
        let rows = [row(0, 2, "Morning.", speaker: "speaker-1"), dictation,
                    row(4, 7, "find a way to remove", speaker: "speaker-1"), row(7, 10, "half the code", speaker: "speaker-1")]
        XCTAssertEqual(TranscriptExport.readingParagraphs(rows, tuning: .init()).map(\.text), ["Morning.", "find a way to remove half the code"])
        XCTAssertTrue(TranscriptExport.readingParagraphs(rows, tuning: .init()).allSatisfy { $0.mode == "ambient" })
        let session = TranscriptSession(sessionID: "s", startedAt: started, lastTranscriptAt: started.addingTimeInterval(10), transcriptCount: 4)
        let text = TranscriptExport.markdown(session: session, rows: rows)
        XCTAssertFalse(text.contains("Unattributed"), text)
        XCTAssertTrue(text.contains("3 segments"), text)
        // Ambient that caught only a sliver keeps the dictation.
        let sliver = [dictation, row(9, 10, "code", speaker: "speaker-1")]
        XCTAssertEqual(TranscriptExport.readingParagraphs(sliver, tuning: .init()).map(\.mode), ["dictation", "ambient"])
    }

    func testRowsThatCleanupEmptiedLeaveNoBlankParagraph() {
        let rows = [row(0, 1, "Hello.", speaker: "speaker-1"), row(1.2, 1.5, " ", speaker: "speaker-2"), row(5, 6, "", speaker: nil), row(9, 10, "Bye.", speaker: "speaker-1")]
        XCTAssertEqual(TranscriptExport.readingParagraphs(rows, tuning: .init()).map(\.text), ["Hello.", "Bye."])
        let session = TranscriptSession(sessionID: "s", startedAt: started, lastTranscriptAt: started.addingTimeInterval(10), transcriptCount: 4)
        let text = TranscriptExport.markdown(session: session, rows: rows)
        XCTAssertFalse(text.contains(":** \n"))
        XCTAssertTrue(text.contains("2 segments"), text)
    }

    func testLongTitlesKeepTheFileNameWithinTheFileSystemLimit() throws {
        let titles = [String(repeating: "👨‍👩‍👧‍👦", count: 80), String(repeating: "한", count: 80), String(repeating: "e\u{301}", count: 300), String(repeating: "a", count: 200)]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for title in titles {
            let session = TranscriptSession(sessionID: "s", startedAt: started, lastTranscriptAt: started, transcriptCount: 1, title: title)
            let name = TranscriptExport.fileName(for: session)
            XCTAssertLessThanOrEqual(name.decomposedStringWithCanonicalMapping.utf8.count, 230, name)
            XCTAssertTrue(name.hasSuffix(".md"))
            XCTAssertNotEqual(name, TranscriptExport.fileName(for: TranscriptSession(sessionID: "s", startedAt: started, lastTranscriptAt: started, transcriptCount: 1)), "A long title is shortened, not dropped")
            // Twice, so the second file takes the " (2)" suffix.
            for _ in 0..<2 { _ = try TranscriptExport.write(session: session, rows: [row(0, 1, "hi", speaker: nil)], directory: directory) }
        }
        XCTAssertTrue(TranscriptExport.fileName(for: TranscriptSession(sessionID: "s", startedAt: started, lastTranscriptAt: started, transcriptCount: 1, title: "Short")).hasSuffix(" Short.md"))
    }

    func testSessionReadReturnsEveryRowInOrderBeyondOnePage() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(directory: directory, key: .scratch)
        for index in 0..<450 { try store.append(row(Double(index), Double(index) + 0.5, "row \(index)", speaker: nil)) }
        try store.append(row(0, 1, "other", speaker: nil, session: "other"))
        let rows = try store.session(id: "s")
        XCTAssertEqual(rows.count, 450)
        XCTAssertEqual(rows.first?.text, "row 0")
        XCTAssertEqual(rows.last?.text, "row 449")
        XCTAssertTrue(try store.session(id: "missing").isEmpty)
    }
}
