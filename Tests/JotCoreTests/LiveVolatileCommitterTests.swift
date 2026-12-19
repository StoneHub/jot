import XCTest
@testable import JotCore

final class LiveVolatileCommitterTests: XCTestCase {
    func testRealAppleSpeechVolatileTraceStreamsIncrementallyWithoutDuplicatesOrPartials() {
        var committer = LiveVolatileCommitter()
        var buffer = LiveDictationBuffer()
        var deltas: [String] = []

        func feedVolatile(_ text: String, end: Double) {
            let chunk = committer.observeVolatile(text: text, rangeEnd: end)
            let delta = buffer.append(chunk)
            if !delta.isEmpty { deltas.append(delta) }
        }

        // Exact token-by-token sequence observed from macOS 27.3 SpeechTranscriber ([.volatileResults, .fastResults]).
        feedVolatile("Hey", end: 1.20)
        feedVolatile("Hey team", end: 1.20)
        XCTAssertTrue(deltas.isEmpty, "Must wait for a second decode window before committing")

        feedVolatile("Hey team,", end: 2.00)
        feedVolatile("Hey team, I", end: 2.00)
        feedVolatile("Hey team, I just", end: 2.00)
        feedVolatile("Hey team, I just finished", end: 2.00)
        XCTAssertEqual(deltas, ["Hey"])

        // Partial subwords ("test", "L") within range 3.00 must never commit.
        feedVolatile("Hey team, I just finished test", end: 3.00)
        feedVolatile("Hey team, I just finished testing", end: 3.00)
        feedVolatile("Hey team, I just finished testing the", end: 3.00)
        feedVolatile("Hey team, I just finished testing the new", end: 3.00)
        feedVolatile("Hey team, I just finished testing the new L", end: 3.00)
        feedVolatile("Hey team, I just finished testing the new Live", end: 3.00)
        XCTAssertEqual(deltas, ["Hey", " team, I just finished"])

        feedVolatile("Hey team, I just finished testing the new Live d", end: 4.00)
        feedVolatile("Hey team, I just finished testing the new Live dict", end: 4.00)
        feedVolatile("Hey team, I just finished testing the new Live dictation flow and", end: 4.00)
        XCTAssertEqual(deltas, ["Hey", " team, I just finished", " testing the new Live"])

        feedVolatile("Hey team, I just finished testing the new Live dictation flow and it works really nicely", end: 5.00)
        feedVolatile("Hey team, I just finished testing the new Live dictation flow and it works really nicely, though it would be", end: 6.00)
        feedVolatile("Hey team, I just finished testing the new Live dictation flow and it works really nicely, though it would be great if words", end: 6.80)
        feedVolatile("Hey team, I just finished testing the new Live dictation flow and it works really nicely, though it would be great if words streamed in much faster", end: 7.80)
        feedVolatile("Hey team, I just finished testing the new Live dictation flow and it works really nicely, though it would be great if words streamed in much faster as I speak.", end: 8.60)

        // Final revises earlier words ("Live" -> "live", "words" -> "word") and must splice only the uncommitted tail.
        let tail = committer.observeFinal(
            text: "Hey team, I just finished testing the new live dictation flow and it works really nicely, though it would be great if word streamed in much faster as I speak."
        )
        let finalDelta = buffer.append(tail)
        if !finalDelta.isEmpty { deltas.append(finalDelta) }

        XCTAssertEqual(tail, "as I speak.")
        XCTAssertEqual(
            buffer.fullText,
            "Hey team, I just finished testing the new Live dictation flow and it works really nicely, though it would be great if words streamed in much faster as I speak."
        )
        XCTAssertGreaterThanOrEqual(deltas.count, 8, "Expected smooth incremental streaming instead of one burst")
    }

    func testVolatileCasingRevisionOnAlreadyCommittedWordDoesNotStallStream() {
        var committer = LiveVolatileCommitter()
        XCTAssertEqual(committer.observeVolatile(text: "Hello Live world", rangeEnd: 1.0), "")
        XCTAssertEqual(committer.observeVolatile(text: "Hello Live world today", rangeEnd: 2.0), "Hello Live world")
        // Recognizer lowercases "Live" -> "live" in window 3; new words after "today" must keep committing.
        XCTAssertEqual(committer.observeVolatile(text: "Hello live world today is great", rangeEnd: 3.0), "today")
        XCTAssertEqual(committer.observeFinal(text: "Hello live world today is great."), "is great.")
    }

    func testFinalSpliceHandlesWordMergeWithoutDuplication() {
        var committer = LiveVolatileCommitter()
        _ = committer.observeVolatile(text: "Open chat bot now", rangeEnd: 1.0)
        XCTAssertEqual(committer.observeVolatile(text: "Open chat bot now please", rangeEnd: 2.0), "Open chat bot now")
        // Final merges "chat bot" -> "chatbot", shifting indices by -1.
        XCTAssertEqual(committer.observeFinal(text: "Open chatbot now please thanks."), "please thanks.")
    }

    func testResetsCleanlyBetweenSequentialUtterances() {
        var committer = LiveVolatileCommitter()
        _ = committer.observeVolatile(text: "First sentence", rangeEnd: 1.0)
        XCTAssertEqual(committer.observeVolatile(text: "First sentence done", rangeEnd: 2.0), "First sentence")
        XCTAssertEqual(committer.observeFinal(text: "First sentence done."), "done.")

        // Second utterance in the same live tap starts fresh from range 0.
        XCTAssertEqual(committer.observeVolatile(text: "Second sentence", rangeEnd: 1.0), "")
        XCTAssertEqual(committer.observeVolatile(text: "Second sentence here", rangeEnd: 2.0), "Second sentence")
        XCTAssertEqual(committer.observeFinal(text: "Second sentence here."), "here.")
    }
}
