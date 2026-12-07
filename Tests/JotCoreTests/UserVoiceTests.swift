import XCTest
@testable import JotCore

final class UserVoiceTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-you-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testLearningAveragesTrustsAfterEnoughHeldSpeechAndSurvivesClearHistory() throws {
        let key = StoreKey.random()
        let store = try TranscriptStore(directory: directory, key: key)
        let voices = try UserVoiceStore(sharing: store)
        XCTAssertNil(voices.load())
        let first = try voices.learn([1, 0], heldSeconds: 8, now: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(first.sampleCount, 1)
        XCTAssertFalse(first.trusted)
        XCTAssertFalse(first.matches([1, 0]), "Under the minimum held speech, no voice is the user's yet")
        let later = Date(timeIntervalSince1970: 2_000)
        let second = try voices.learn([0, 2], heldSeconds: 15, now: later)
        XCTAssertEqual(second.embedding.map { ($0 * 1000).rounded() / 1000 }, [0.707, 0.707], "Weighted by samples and kept unit length, like People")
        XCTAssertEqual(second.sampleCount, 2)
        XCTAssertEqual(second.heldSeconds, 23)
        XCTAssertEqual(second.updatedAt, later)
        XCTAssertTrue(second.trusted)
        XCTAssertEqual(voices.load(), second)
        XCTAssertTrue(second.matches([1, 1]), "The same direction is the user")
        XCTAssertTrue(second.matches([1, 0.5]), "Within the People threshold")
        XCTAssertFalse(second.matches([-1, 1]), "A second person's voice, at right angles, is not")
        XCTAssertFalse(second.matches([1, 1, 0]), "Another embedding size never matches")
        XCTAssertThrowsError(try voices.learn([0, 0], heldSeconds: 5))
        XCTAssertThrowsError(try voices.learn([1, 0], heldSeconds: 0))
        XCTAssertEqual(voices.load(), second, "A refused sample changes nothing")

        try store.clearHistory()
        let reopened = try TranscriptStore(directory: directory, key: key)
        let reopenedVoices = try UserVoiceStore(sharing: reopened)
        XCTAssertEqual(reopenedVoices.load(), second, "User voice survives Clear history and database reopen")

        try reopenedVoices.forget()
        XCTAssertNil(reopenedVoices.load())
        XCTAssertNoThrow(try reopenedVoices.forget(), "Forgetting twice is fine")
    }

    func testAnotherEmbeddingSizeStartsOverAndLegacyYouJSONMigratesOnce() throws {
        let key = StoreKey.random()
        let store = try TranscriptStore(directory: directory, key: key)
        let voices = try UserVoiceStore(sharing: store)
        try voices.learn([1, 0], heldSeconds: 30)
        let restarted = try voices.learn([0, 0, 3], heldSeconds: 5)
        XCTAssertEqual(restarted.embedding, [0, 0, 1])
        XCTAssertEqual(restarted.sampleCount, 1)
        XCTAssertEqual(restarted.heldSeconds, 5, "A new speaker model's embeddings start a new average")
        try voices.forget()

        // Invalid / future version you.json stays untouched
        let legacyURL = directory.appendingPathComponent(UserVoiceStore.fileName)
        let futureJSON = Data(#"{"version": 99, "embedding": [1, 0], "sampleCount": 3, "heldSeconds": 60, "updatedAt": 0}"#.utf8)
        try futureJSON.write(to: legacyURL)
        XCTAssertEqual(try voices.migrateLegacyFile(in: directory), .invalid)
        XCTAssertNil(voices.load())
        XCTAssertEqual(try Data(contentsOf: legacyURL), futureJSON)

        // Valid legacy you.json migrates into encrypted SQLite and is removed
        let legacy = UserVoice(embedding: [3, 4], sampleCount: 4, heldSeconds: 28, updatedAt: Date(timeIntervalSince1970: 5_000))
        try JSONEncoder().encode(legacy).write(to: legacyURL)
        XCTAssertEqual(try voices.migrateLegacyFile(in: directory), .migrated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        let loaded = try XCTUnwrap(voices.load())
        XCTAssertEqual(loaded.sampleCount, 4)
        XCTAssertEqual(loaded.heldSeconds, 28)
        XCTAssertEqual(loaded.embedding.map { ($0 * 1000).rounded() / 1000 }, [0.6, 0.8])
        XCTAssertEqual(try voices.migrateLegacyFile(in: directory), .none)
    }
}
