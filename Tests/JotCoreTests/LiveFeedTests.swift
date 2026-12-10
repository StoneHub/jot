import XCTest
@testable import JotCore

final class LiveFeedTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func row(_ id: String, _ seconds: Double, _ text: String, speaker: String? = "speaker-1", session: String = "live") -> Transcript {
        Transcript(id: id, sessionID: session, startedAt: start, startSeconds: seconds, endSeconds: seconds + 1, text: text, speakerID: speaker, mode: "ambient")
    }

    /// What a fresh read of the session shows: the rows on the session clock, heard dictation hidden,
    /// then grouped by the batch rules. This is the same pipeline Sessions and exports use, so the
    /// live feed built row by row must agree with it (#395).
    private func fullRead(_ rows: [Transcript], gap: Double = 1.5) -> [String] {
        let visible = TranscriptExport.withoutHeardDictation(TranscriptExport.sessionTimed(rows).filter(TranscriptExport.isSpoken))
        let ordered = visible.sorted { ($0.startedAt.addingTimeInterval($0.startSeconds), $0.id) < ($1.startedAt.addingTimeInterval($1.startSeconds), $1.id) }
        return lines(TranscriptExport.paragraphs(TranscriptGrouping.foldContinuations(ordered, gap: gap), mergeWithin: gap))
    }

    private func lines(_ paragraphs: [Transcript]) -> [String] {
        paragraphs.map { "\($0.id) \(TranscriptExport.speakerName($0)) \($0.startSeconds)-\($0.endSeconds): \($0.text)" }
    }

    func testShowGroupsTheSessionLikeAFullRead() {
        let rows = [row("a", 0, "We should ship"), row("b", 1.2, "on Friday."), row("c", 2.5, "and then", speaker: nil), row("d", 4, "Sounds good.", speaker: "speaker-2")]
        var feed = LiveFeed()
        feed.show(sessionID: "live", rows: rows.reversed(), labels: [:], gap: 1.5)
        XCTAssertEqual(feed.sessionID, "live")
        XCTAssertEqual(lines(feed.paragraphs), fullRead(rows))
        XCTAssertEqual(feed.paragraphs.map(\.text), ["We should ship on Friday.", "and then", "Sounds good."])
    }

    func testAppendAddsRowsOfTheShownSessionOnly() {
        var feed = LiveFeed()
        feed.show(sessionID: "live", rows: [row("a", 0, "We should ship")], labels: [:], gap: 1.5)
        let shown = feed.revision
        feed.append([row("b", 1.2, "on Friday."), row("x", 1.5, "elsewhere", session: "other")])
        XCTAssertEqual(feed.paragraphs.map(\.text), ["We should ship on Friday."])
        XCTAssertEqual(feed.revision, shown + 1)
        XCTAssertEqual(feed.cleanupRevision, 0)
        feed.append([row("y", 9, "still elsewhere", session: "other")])
        XCTAssertEqual(feed.revision, shown + 1)
    }

    func testAppendedRowTakesTheSpeakerNameAndFinishesTheSentence() {
        var feed = LiveFeed()
        feed.show(sessionID: "live", rows: [row("a", 0, "We should ship")], labels: ["speaker-1": "Ada"], gap: 1.5)
        feed.append([row("b", 1.2, "on Friday.", speaker: nil), row("c", 5, "Then we rest.")])
        XCTAssertEqual(feed.paragraphs.map(TranscriptExport.speakerName), ["Ada", "Ada"])
        XCTAssertEqual(feed.paragraphs.map(\.text), ["We should ship on Friday.", "Then we rest."])
    }

    func testRowSavedLateLandsAtItsSpokenTime() {
        var feed = LiveFeed()
        let rows = [row("a", 0, "First."), row("c", 10, "Third.")]
        feed.show(sessionID: "live", rows: rows, labels: [:], gap: 1.5)
        // A dictation row is saved after the speech around it, with its own start time and an offset of zero.
        let dictation = Transcript(id: "b", sessionID: "live", startedAt: start.addingTimeInterval(5), startSeconds: 0, endSeconds: 2, text: "Second.", mode: "dictation")
        feed.append([dictation])
        // Live normalizes onto the session clock like Sessions does (#395): the dictation lands at 5s,
        // not 0s, and its absolute spoken time is unchanged.
        XCTAssertEqual(feed.paragraphs.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(feed.paragraphs.map { $0.startedAt.addingTimeInterval($0.startSeconds) },
                       (rows + [dictation]).map { $0.startedAt.addingTimeInterval($0.startSeconds) }.sorted())
        XCTAssertEqual(feed.paragraphs.first { $0.id == "b" }?.startSeconds, 5, "A mid-session hold moves onto the session clock")
    }

    /// The store breaks a tie in start time by id, so a row appended at the same moment as a shown row goes before it when its id sorts first.
    func testRowAtTheSameTimeGoesInIdOrder() {
        var feed = LiveFeed()
        let shown = row("b", 1, "Second.")
        feed.show(sessionID: "live", rows: [shown], labels: [:], gap: 1.5)
        let appended = row("a", 1, "First.")
        feed.append([appended])
        XCTAssertEqual(lines(feed.paragraphs), fullRead([shown, appended]))
        XCTAssertEqual(feed.paragraphs.map(\.id), ["a", "b"])
    }

    func testCleanedTextReplacesRawTextInPlace() {
        var feed = LiveFeed()
        feed.show(sessionID: "live", rows: [row("a", 0, "um we should ship"), row("b", 1.2, "on friday"), row("c", 5, "Next item.", speaker: "speaker-2")], labels: [:], gap: 1.5)
        feed.replace(texts: ["b": "on Friday."])
        XCTAssertEqual(feed.paragraphs.map(\.text), ["um we should ship on Friday.", "Next item."])
        feed.replace(texts: ["a": "We should ship"])
        XCTAssertEqual(feed.paragraphs.map(\.id), ["a", "c"])
        XCTAssertEqual(feed.paragraphs.map(\.text), ["We should ship on Friday.", "Next item."])
        XCTAssertEqual(feed.cleanupRevision, 2)
        let revision = feed.revision
        feed.replace(texts: ["gone": "Nothing."])
        XCTAssertEqual(feed.cleanupRevision, 2)
        XCTAssertEqual(feed.revision, revision)
    }

    func testCleanupThatEndsASentenceRegroupsTheRowsAfterIt() {
        var feed = LiveFeed()
        let rows = [row("a", 0, "we should ship"), row("b", 1.2, "on friday", speaker: nil)]
        feed.show(sessionID: "live", rows: rows, labels: [:], gap: 1.5)
        XCTAssertEqual(feed.paragraphs.map(TranscriptExport.speakerName), ["Speaker 1"])
        feed.replace(texts: ["a": "We should ship."])
        var cleaned = rows
        cleaned[0].text = "We should ship."
        XCTAssertEqual(lines(feed.paragraphs), fullRead(cleaned))
        XCTAssertEqual(feed.paragraphs.map(TranscriptExport.speakerName), ["Speaker 1", "Unattributed"])
    }

    func testNewSessionClearsTheFeed() {
        var feed = LiveFeed()
        feed.show(sessionID: "live", rows: [row("a", 0, "Old words.")], labels: ["speaker-1": "Ada"], gap: 1.5)
        feed.show(sessionID: "next", rows: [], labels: [:], gap: 1.5)
        XCTAssertEqual(feed.sessionID, "next")
        XCTAssertTrue(feed.paragraphs.isEmpty)
        feed.append([row("b", 1, "Late words.")])
        XCTAssertTrue(feed.paragraphs.isEmpty)
        feed.append([row("c", 1, "New words.", session: "next")])
        XCTAssertEqual(feed.paragraphs.map(TranscriptExport.speakerName), ["Speaker 1"])
    }

    /// A seeded mix of appends, late rows, and cleanups; after every step the feed must match a full read of the same rows.
    func testEveryChangeMatchesAFullRead() {
        var random = SeededGenerator(state: 56)
        let speakers: [String?] = ["speaker-1", "speaker-2", nil, "overlap"]
        let labels = ["speaker-2": "Bo"]
        var saved: [Transcript] = []
        var feed = LiveFeed()
        feed.show(sessionID: "live", rows: [], labels: labels, gap: 1.5)
        var clock = 0.0
        for step in 0..<400 {
            switch Int.random(in: 0..<10, using: &random) {
            case 0..<6:
                clock += Double.random(in: 0.1...2.5, using: &random)
                var next = row("row-\(step)", clock, Bool.random(using: &random) ? "and so on" : "That is all.", speaker: speakers.randomElement(using: &random)!)
                feed.append([next])
                next.speakerLabel = next.speakerID.flatMap { labels[$0] }
                saved.append(next)
            case 6:
                let late = Transcript(id: "late-\(step)", sessionID: "live", startedAt: start.addingTimeInterval(Double.random(in: 0...clock, using: &random)), startSeconds: 0, endSeconds: 1, text: "A dictation.", mode: "dictation")
                feed.append([late])
                saved.append(late)
            default:
                guard !saved.isEmpty else { continue }
                var texts: [String: String] = [:]
                for _ in 0..<Int.random(in: 1...3, using: &random) {
                    let index = Int.random(in: max(0, saved.count - 12)..<saved.count, using: &random)
                    let text = ["Cleaned.", "cleaned words", ""].randomElement(using: &random)!
                    saved[index].text = text
                    texts[saved[index].id] = text
                }
                feed.replace(texts: texts)
            }
            let expected = fullRead(saved)
            XCTAssertEqual(lines(feed.paragraphs), expected, "after step \(step)")
        }
    }

    // MARK: - #395: Live hides a held dictation that listening also heard, like Sessions and exports

    /// A dictation whose span ambient rows cover at least half of is the same speech twice; Live drops it
    /// and keeps the ambient rows, the same call TranscriptExport.withoutHeardDictation makes.
    func testHeldDictationCoveredByAmbientIsHidden() {
        var feed = LiveFeed()
        // Ambient heard the whole 75-second hold, in segments across the same span.
        let held = Transcript(id: "d", sessionID: "live", startedAt: start, startSeconds: 0, endSeconds: 75, text: "Second.", mode: "dictation")
        let ambient = (0..<25).map { Transcript(id: "a\($0)", sessionID: "live", startedAt: start.addingTimeInterval(Double($0) * 3), startSeconds: Double($0) * 3, endSeconds: Double($0) * 3 + 3, text: "segment\($0 + 1)", mode: "ambient") }
        feed.show(sessionID: "live", rows: ambient + [held], labels: [:], gap: 1.5)
        XCTAssertEqual(feed.paragraphs.allSatisfy { $0.mode == "ambient" }, true, "Live kept a held dictation that ambient covered")
        XCTAssertEqual(feed.paragraphs.contains { $0.id == "d" }, false)
        // The same hold left alone (no ambient) is kept.
        var solo = LiveFeed()
        solo.show(sessionID: "live", rows: [held], labels: [:], gap: 1.5)
        XCTAssertEqual(solo.paragraphs.map(\.id), ["d"], "An uncovered dictation must still show")
    }

    /// A dictation arriving after the speech that covers it is hidden too: the rule is applied as rows
    /// arrive, in either order, so a hold saved last does not linger as an Unattributed block.
    func testDictationHiddenWhenAmbientArrivesAfterIt() {
        var feed = LiveFeed()
        // The hold is saved first, on its own, and shows.
        let held = Transcript(id: "d", sessionID: "live", startedAt: start, startSeconds: 0, endSeconds: 75, text: "Second.", mode: "dictation")
        feed.show(sessionID: "live", rows: [held], labels: [:], gap: 1.5)
        XCTAssertEqual(feed.paragraphs.map(\.id), ["d"])
        // Ambient that covers the whole hold arrives later; the hold must disappear.
        let ambient = (0..<25).map { Transcript(id: "a\($0)", sessionID: "live", startedAt: start.addingTimeInterval(Double($0) * 3), startSeconds: Double($0) * 3, endSeconds: Double($0) * 3 + 3, text: "segment\($0 + 1)", mode: "ambient") }
        feed.append(ambient)
        XCTAssertEqual(feed.paragraphs.contains { $0.id == "d" }, false, "A held dictation that later ambient covered stayed shown")
        // And it agrees with a fresh read of the same rows.
        XCTAssertEqual(lines(feed.paragraphs), fullRead(ambient + [held]))
    }

    /// Ambient rows carry no speaker, so an uncovered dictation that cannot be named shows as "Dictation",
    /// the same neutral name an anonymous ambient speaker gets; it is not labeled "Unattributed".
    func testUncoveredDictationWithoutSpeakerIsNamedDictation() {
        var feed = LiveFeed()
        let held = Transcript(id: "d", sessionID: "live", startedAt: start, startSeconds: 0, endSeconds: 4, text: "A note.", mode: "dictation")
        // Ambient covers only the first second, under half the hold, so the dictation stays.
        let ambient = [Transcript(id: "a", sessionID: "live", startedAt: start, startSeconds: 0, endSeconds: 1, text: "Yes.", mode: "ambient")]
        feed.show(sessionID: "live", rows: ambient + [held], labels: [:], gap: 1.5)
        XCTAssertEqual(feed.paragraphs.contains { $0.id == "d" }, true, "A dictation covered under half its length must stay")
        let dictation = feed.paragraphs.first { $0.id == "d" }
        // The Live chip and copy use historyName, which names an unnamed dictation "Dictation", not
        // the export wording "Unattributed".
        XCTAssertEqual(dictation.flatMap { TranscriptExport.historyName($0) }, "Dictation", "An unnamed dictation should read as Dictation, not Unattributed")
        XCTAssertEqual(dictation.flatMap { TranscriptExport.speakerName($0) }, "Unattributed", "Exports keep the Unattributed wording")
        // historyName keeps the recorded time for the copy line.
        XCTAssertEqual(dictation.flatMap { TranscriptExport.historyName($0) + " " + TranscriptExport.clock($0.startSeconds) }, "Dictation 0:00:00")
    }
}

/// A fixed sequence of numbers, so a failure repeats.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}
