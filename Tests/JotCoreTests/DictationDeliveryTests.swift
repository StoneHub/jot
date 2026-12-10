import XCTest
@testable import JotCore

final class DictationDeliveryTests: XCTestCase {
    func testUnicodeChunksNeverSplitSurrogatePairs() {
        let text = String(repeating: "a", count: 19) + "😀" + String(repeating: "👩🏽‍💻 café\n", count: 20)
        let chunks = UnicodeTyping.chunks(text)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 20 })
        XCTAssertEqual(chunks.map { String(decoding: $0, as: UTF16.self) }.joined(), text)
        XCTAssertTrue(UnicodeTyping.chunks("").isEmpty)
    }

    func testFailedDictationRetainsSeparateStageTimings() throws {
        var diagnostics = PerformanceDiagnostics()
        diagnostics.record(.init(elapsedSeconds: 10, mode: .dictation, outcome: .failed,
            audioSeconds: 7, queueWaitSeconds: 0.2, inferenceSeconds: 0.1, completionSeconds: 0.4,
            cleanupSeconds: 0, deliverySeconds: 0.08))
        let report = try JSONDecoder().decode(PerformanceReport.self, from: diagnostics.export())
        XCTAssertEqual(report.jobs.last?.cleanupSeconds, 0)
        XCTAssertEqual(report.jobs.last?.deliverySeconds, 0.08)
        XCTAssertEqual(report.jobs.last?.queueWaitSeconds, 0.2)
    }
}
