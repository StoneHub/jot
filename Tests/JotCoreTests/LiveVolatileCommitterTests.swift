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

        // Partial subwords ("test", "L") within range 3.00 must never commit; trailing token of window 2 is held back.
        feedVolatile("Hey team, I just finished test", end: 3.00)
        feedVolatile("Hey team, I just finished testing", end: 3.00)
        feedVolatile("Hey team, I just finished testing the", end: 3.00)
        feedVolatile("Hey team, I just finished testing the new", end: 3.00)
        feedVolatile("Hey team, I just finished testing the new L", end: 3.00)
        feedVolatile("Hey team, I just finished testing the new Live", end: 3.00)
        XCTAssertEqual(deltas, ["Hey", " team, I just"])

        feedVolatile("Hey team, I just finished testing the new Live d", end: 4.00)
        feedVolatile("Hey team, I just finished testing the new Live dict", end: 4.00)
        feedVolatile("Hey team, I just finished testing the new Live dictation flow and", end: 4.00)
        XCTAssertEqual(deltas, ["Hey", " team, I just", " finished testing the new"])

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

        XCTAssertEqual(tail, "faster as I speak.")
        XCTAssertEqual(
            buffer.fullText,
            "Hey team, I just finished testing the new Live dictation flow and it works really nicely, though it would be great if words streamed in much faster as I speak."
        )
        XCTAssertGreaterThanOrEqual(deltas.count, 8, "Expected smooth incremental streaming instead of one burst")
    }

    func testTrailingFragmentRepeatedAcrossWindowsNeverCommits() {
        var committer = LiveVolatileCommitter()
        XCTAssertEqual(committer.observeVolatile(text: "Testing the L", rangeEnd: 1.0), "")
        // Even if the next window starts by repeating the trailing fragment "L", holding back the last token prevents committing "L".
        XCTAssertEqual(committer.observeVolatile(text: "Testing the L", rangeEnd: 2.0), "Testing the")
        XCTAssertEqual(committer.observeVolatile(text: "Testing the Live stream", rangeEnd: 2.0), "")
        XCTAssertEqual(committer.observeFinal(text: "Testing the Live stream."), "Live stream.")
    }

    func testMultiSegmentFinalsWithinOneStreamCarryOverCommittedWordsWithoutDuplicates() {
        var committer = LiveVolatileCommitter()
        var buffer = LiveDictationBuffer()

        _ = buffer.append(committer.observeVolatile(text: "That works great. Next I want", rangeEnd: 3.0))
        _ = buffer.append(committer.observeVolatile(text: "That works great. Next I want to", rangeEnd: 4.0))
        XCTAssertEqual(buffer.fullText, "That works great. Next I")

        // Sentence 1 finalizes while volatile already committed "Next I" from sentence 2!
        let tail1 = committer.observeFinal(text: "That works great.")
        XCTAssertEqual(tail1, "", "Sentence 1 was already fully committed")

        // Sentence 2 volatile & final must NOT duplicate "Next I".
        _ = buffer.append(committer.observeVolatile(text: "Next I want to ship", rangeEnd: 5.0))
        _ = buffer.append(committer.observeVolatile(text: "Next I want to ship it", rangeEnd: 6.0))
        _ = buffer.append(committer.observeFinal(text: "Next I want to ship it."))
        XCTAssertEqual(buffer.fullText, "That works great. Next I want to ship it.")
    }

    func testVolatileRevisionInsideAlreadyCommittedPrefixDoesNotStallLaterCommits() {
        var committer = LiveVolatileCommitter()
        XCTAssertEqual(committer.observeVolatile(text: "Check the words here", rangeEnd: 1.0), "")
        XCTAssertEqual(committer.observeVolatile(text: "Check the words here today", rangeEnd: 2.0), "Check the words")
        // Recognizer revises already-committed "words" -> "word"; commits after committedWords.count must keep flowing.
        XCTAssertEqual(committer.observeVolatile(text: "Check the word here today is", rangeEnd: 3.0), "here")
        XCTAssertEqual(committer.observeFinal(text: "Check the word here today is fine."), "today is fine.")
    }

    func testHoldsBackMultiWordSymbolAndVocabularyPrefixesAcrossChunkBoundaries() throws {
        var vocab = PersonalVocabulary()
        try vocab.save(VocabularyEntry(preferred: "OpenClaw", heard: "open claw"))
        let prefixes = vocab.dictationMultiWordPrefixes()
        var committer = LiveVolatileCommitter()

        _ = committer.observeVolatile(text: "Ask a question now", rangeEnd: 1.0, holdBackPrefixes: prefixes)
        // "question" is the prefix of "question mark", so it must wait for the next word instead of splitting!
        XCTAssertEqual(
            committer.observeVolatile(text: "Ask a question mark please", rangeEnd: 2.0, holdBackPrefixes: prefixes),
            "Ask a"
        )
        // Next window confirms "question mark" together (holding back trailing "please") so SpokenSymbols converts it to "?".
        let together = committer.observeVolatile(text: "Ask a question mark please now", rangeEnd: 3.0, holdBackPrefixes: prefixes)
        XCTAssertEqual(together, "question mark")
        XCTAssertEqual(vocab.applyingToDictation(together), "?")

        // Custom multi-word vocabulary prefix also stays intact.
        committer.reset()
        _ = committer.observeVolatile(text: "Run open claw", rangeEnd: 1.0, holdBackPrefixes: prefixes)
        XCTAssertEqual(
            committer.observeVolatile(text: "Run open claw today", rangeEnd: 2.0, holdBackPrefixes: prefixes),
            "Run"
        )
        let vocabChunk = committer.observeFinal(text: "Run open claw today.")
        XCTAssertEqual(vocab.applyingToDictation(vocabChunk), "OpenClaw today.")
    }

    func testFinalSpliceHandlesWordMergeWithoutDuplication() {
        var committer = LiveVolatileCommitter()
        _ = committer.observeVolatile(text: "Open chat bot now ok", rangeEnd: 1.0)
        XCTAssertEqual(committer.observeVolatile(text: "Open chat bot now ok", rangeEnd: 2.0), "Open chat bot now")
        // Final merges "chat bot" -> "chatbot", shifting indices by -1.
        XCTAssertEqual(committer.observeFinal(text: "Open chatbot now ok thanks."), "ok thanks.")
    }

    func testVolatileMergeAndSplitInsideCommittedPrefixNeitherDropNorDuplicateWords() {
        // Merge: "chat bot" -> "chatbot" inside committed words must not drop "ok".
        var merged = LiveVolatileCommitter()
        var mergedBuffer = LiveDictationBuffer()
        _ = mergedBuffer.append(merged.observeVolatile(text: "Open chat bot now ok", rangeEnd: 1.0))
        _ = mergedBuffer.append(merged.observeVolatile(text: "Open chat bot now ok", rangeEnd: 2.0))
        XCTAssertEqual(mergedBuffer.fullText, "Open chat bot now")
        _ = mergedBuffer.append(merged.observeVolatile(text: "Open chatbot now ok thanks", rangeEnd: 3.0))
        _ = mergedBuffer.append(merged.observeVolatile(text: "Open chatbot now ok thanks again", rangeEnd: 4.0))
        _ = mergedBuffer.append(merged.observeFinal(text: "Open chatbot now ok thanks again."))
        XCTAssertEqual(mergedBuffer.fullText, "Open chat bot now ok thanks again.")

        // Split: "chatbot" -> "chat bot" inside committed words must not repeat "now".
        var split = LiveVolatileCommitter()
        var splitBuffer = LiveDictationBuffer()
        _ = splitBuffer.append(split.observeVolatile(text: "Open chatbot now ok", rangeEnd: 1.0))
        _ = splitBuffer.append(split.observeVolatile(text: "Open chatbot now ok", rangeEnd: 2.0))
        XCTAssertEqual(splitBuffer.fullText, "Open chatbot now")
        _ = splitBuffer.append(split.observeVolatile(text: "Open chat bot now ok thanks", rangeEnd: 3.0))
        _ = splitBuffer.append(split.observeVolatile(text: "Open chat bot now ok thanks again", rangeEnd: 4.0))
        _ = splitBuffer.append(split.observeFinal(text: "Open chat bot now ok thanks again."))
        XCTAssertEqual(splitBuffer.fullText, "Open chatbot now ok thanks again.")
    }

    func testResetsCleanlyBetweenSequentialUtterances() {
        var committer = LiveVolatileCommitter()
        _ = committer.observeVolatile(text: "First sentence done", rangeEnd: 1.0)
        XCTAssertEqual(committer.observeVolatile(text: "First sentence done now", rangeEnd: 2.0), "First sentence")
        XCTAssertEqual(committer.observeFinal(text: "First sentence done now."), "done now.")

        // Second utterance starts fresh.
        XCTAssertEqual(committer.observeVolatile(text: "Second sentence here", rangeEnd: 1.0), "")
        XCTAssertEqual(committer.observeVolatile(text: "Second sentence here too", rangeEnd: 2.0), "Second sentence")
        XCTAssertEqual(committer.observeFinal(text: "Second sentence here too."), "here too.")
    }
}
