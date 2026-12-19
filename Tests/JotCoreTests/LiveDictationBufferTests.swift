import XCTest
@testable import JotCore

final class LiveDictationBufferTests: XCTestCase {
    func testJoinsIncrementalChunksWithCleanSpacing() {
        var buffer = LiveDictationBuffer()
        XCTAssertEqual(buffer.append("  Hello world. "), "Hello world.")
        XCTAssertEqual(buffer.append("   "), "")
        XCTAssertEqual(buffer.append("How are you?"), " How are you?")
        XCTAssertEqual(buffer.append("!"), "!")
        XCTAssertEqual(buffer.append("Next sentence."), " Next sentence.")
        XCTAssertEqual(buffer.fullText, "Hello world. How are you?! Next sentence.")
    }

    func testDoesNotInsertSpaceAfterOpeningBracketOrQuote() {
        var buffer = LiveDictationBuffer()
        XCTAssertEqual(buffer.append("Check ("), "Check (")
        XCTAssertEqual(buffer.append("details"), "details")
        XCTAssertEqual(buffer.append(")"), ")")
        XCTAssertEqual(buffer.fullText, "Check (details)")
    }
}
