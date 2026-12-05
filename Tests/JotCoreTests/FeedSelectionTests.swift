import XCTest
@testable import JotCore

final class FeedSelectionTests: XCTestCase {
    private let rows = ["Morning all.", "Find a way to remove half the code.", "", "And keep it working."]
    private func mark(_ row: Int, _ offset: Int) -> FeedSelection.Mark { .init(row: row, offset: offset) }

    func testAClickSelectsNothing() {
        let click = FeedSelection(anchor: mark(1, 5), focus: mark(1, 5))
        XCTAssertTrue(click.isEmpty)
        XCTAssertNil(click.range(inRow: 1, length: 35))
        XCTAssertEqual(click.text(in: rows), "")
    }

    func testADragInsideOneRowSelectsThatPartEitherWay() {
        let forward = FeedSelection(anchor: mark(1, 5), focus: mark(1, 10))
        let backward = FeedSelection(anchor: mark(1, 10), focus: mark(1, 5))
        for selection in [forward, backward] {
            XCTAssertEqual(selection.range(inRow: 1, length: 35), 5..<10)
            XCTAssertNil(selection.range(inRow: 0, length: 12))
            XCTAssertEqual(selection.text(in: rows), "a way")
        }
    }

    func testADragAcrossRowsTakesTheTailTheMiddleAndTheHead() {
        let down = FeedSelection(anchor: mark(0, 8), focus: mark(3, 8))
        let up = FeedSelection(anchor: mark(3, 8), focus: mark(0, 8))
        for selection in [down, up] {
            XCTAssertFalse(selection.isEmpty)
            XCTAssertEqual(selection.range(inRow: 0, length: 12), 8..<12)
            XCTAssertEqual(selection.range(inRow: 1, length: 35), 0..<35)
            XCTAssertNil(selection.range(inRow: 2, length: 0), "An empty row has nothing to mark")
            XCTAssertEqual(selection.range(inRow: 3, length: 20), 0..<8)
            XCTAssertEqual(selection.text(in: rows), "all.\nFind a way to remove half the code.\nAnd keep")
        }
    }

    func testAWordAnchorStaysSelectedWhenTheDragCrossesBackOverIt() {
        // Double-click "way" (7..<10), then drag left to offset 2 and right to offset 20.
        let word = FeedSelection.Mark(row: 1, lower: 7, upper: 10)
        XCTAssertEqual(FeedSelection(anchor: word, focus: word).text(in: rows), "way")
        XCTAssertEqual(FeedSelection(anchor: word, focus: mark(1, 2)).range(inRow: 1, length: 35), 2..<10)
        XCTAssertEqual(FeedSelection(anchor: word, focus: mark(1, 20)).range(inRow: 1, length: 35), 7..<20)
        XCTAssertEqual(FeedSelection(anchor: word, focus: mark(0, 8)).text(in: rows), "all.\nFind a way")
    }

    func testOffsetsPastTheTextAndRowsPastTheFeedAreClamped() {
        let all = FeedSelection(anchor: mark(0, 0), focus: mark(9, 99))
        XCTAssertEqual(all.text(in: rows), "Morning all.\nFind a way to remove half the code.\nAnd keep it working.")
        XCTAssertEqual(FeedSelection(anchor: mark(0, 8), focus: mark(0, 99)).range(inRow: 0, length: 12), 8..<12)
        XCTAssertEqual(all.text(in: []), "")
        XCTAssertEqual(FeedSelection(anchor: mark(-1, 0), focus: mark(2, 4)).text(in: []), "")
        // A selection left over from a longer feed selects nothing in a shorter one.
        XCTAssertEqual(FeedSelection(anchor: mark(5, 2), focus: mark(7, 4)).text(in: rows), "")
    }

    func testADragFromTheEndOfOneRowToTheStartOfTheNextCoversNoWords() {
        let slip = FeedSelection(anchor: mark(0, 12), focus: mark(1, 0))
        XCTAssertEqual(slip.text(in: rows), "")
        XCTAssertNil(slip.range(inRow: 0, length: 12))
        XCTAssertNil(slip.range(inRow: 1, length: 35))
        // Nor does one that only crosses an empty row.
        XCTAssertEqual(FeedSelection(anchor: mark(2, 0), focus: mark(3, 0)).text(in: rows), "")
    }

    func testOffsetsCountUTF16TheWayATextViewDoes() {
        // "👍" is two UTF-16 units; the selection starts after it.
        let selection = FeedSelection(anchor: mark(0, 3), focus: mark(0, 7))
        XCTAssertEqual(selection.text(in: ["👍 good one"]), "good")
    }
}
