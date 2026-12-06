import XCTest
@testable import JotCore

final class SpeakerShareTests: XCTestCase {
    private func row(_ speaker: String?, _ start: Double, _ end: Double, label: String? = nil) -> Transcript {
        Transcript(sessionID: "s", startedAt: Date(timeIntervalSince1970: 0), startSeconds: start, endSeconds: end, text: "words",
                   speakerID: speaker, mode: "ambient", speakerLabel: label)
    }

    func testSharesFollowSpeakingTimeInOrderOfFirstAppearance() {
        let shares = SpeakerShare.shares([row("speaker-2", 0, 6), row("speaker-1", 6, 8), row("speaker-2", 8, 10)])
        XCTAssertEqual(shares.map(\.id), ["speaker-2", "speaker-1"])
        XCTAssertEqual(shares.map(\.name), ["Speaker 2", "Speaker 1"])
        XCTAssertEqual(shares.map(\.slot), [0, 1])
        XCTAssertEqual(shares.map(\.share), [0.8, 0.2])
    }

    func testRowsWithoutOneSpeakerAreLeftOut() {
        let shares = SpeakerShare.shares([row(nil, 0, 5), row("overlap", 5, 9), row("speaker-1", 9, 10)])
        XCTAssertEqual(shares.map(\.id), ["speaker-1"])
        XCTAssertEqual(shares.first?.share, 1)
    }

    func testTwoIdsWithOneNameAreOnePerson() {
        let shares = SpeakerShare.shares([row("speaker-1", 0, 3, label: "Ada"), row("speaker-3", 3, 6, label: "Ada"), row("speaker-2", 6, 12)])
        XCTAssertEqual(shares.map(\.name), ["Ada", "Speaker 2"])
        XCTAssertEqual(shares.map(\.share), [0.5, 0.5])
    }

    func testRowsWithNoLengthShareEvenly() {
        let shares = SpeakerShare.shares([row("speaker-1", 0, 0), row("speaker-2", 0, 0)])
        XCTAssertEqual(shares.map(\.share), [0.5, 0.5])
        XCTAssertEqual(SpeakerShare.shares([]), [])
    }
}
