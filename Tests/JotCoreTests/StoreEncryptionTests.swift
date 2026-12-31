import XCTest
@testable import JotCore

/// The file on disk is unreadable without its key; plaintext databases are refused without modification.
final class StoreEncryptionTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-encryption-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private var databaseURL: URL { directory.appendingPathComponent("transcripts.sqlite3") }

    private func transcript(_ id: String, _ text: String) -> Transcript {
        Transcript(id: id, sessionID: "s1", startedAt: Date(timeIntervalSince1970: 100), startSeconds: 0, endSeconds: 1, text: text, mode: "ambient")
    }

    func testANewStoreIsNotPlaintextAndNeedsItsKey() throws {
        let key = StoreKey.random()
        do {
            let store = try TranscriptStore(directory: directory, key: key)
            try store.append(transcript("a1", "the quick brown fox"))
        }
        XCTAssertFalse(try TranscriptStore.isPlaintext(databaseURL))
        XCTAssertNil(try Data(contentsOf: databaseURL).range(of: Data("quick brown".utf8)), "Transcript text is not on disk in the clear")
        XCTAssertEqual(try TranscriptStore(directory: directory, key: key).recent().map(\.text), ["the quick brown fox"])
        // Read after that reopen closed: every page is re-encrypted with a fresh nonce when it is rewritten, so the comparison needs the final bytes.
        let bytes = try Data(contentsOf: databaseURL)
        XCTAssertThrowsError(try TranscriptStore(directory: directory, key: StoreKey.random())) { error in
            XCTAssertTrue(error.localizedDescription.contains("history key"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("preserved"), error.localizedDescription)
        }
        XCTAssertEqual(try Data(contentsOf: databaseURL), bytes, "A wrong key changes nothing")
        XCTAssertTrue(try TranscriptStore.hasEncryptedDatabase(in: directory))
        XCTAssertFalse(try TranscriptStore.hasEncryptedDatabase(in: directory.appendingPathComponent("none")))
    }

    func testPlaintextDatabaseIsRefusedWithoutModifyingIt() throws {
        do {
            let plain = try SQLiteConnection(url: databaseURL, key: nil)
            try plain.execute("PRAGMA foreign_keys=ON")
            try plain.transaction {
                try plain.execute(TranscriptStore.schema)
                try plain.execute(TranscriptChangeFeed.schema)
                try plain.execute("PRAGMA user_version=8")
            }
            plain.close()
        }
        XCTAssertTrue(try TranscriptStore.isPlaintext(databaseURL))
        let before = try Data(contentsOf: databaseURL)
        XCTAssertThrowsError(try TranscriptStore(directory: directory, key: StoreKey.random())) { error in
            XCTAssertTrue(error.localizedDescription.contains("unencrypted"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("preserved"), error.localizedDescription)
        }
        XCTAssertEqual(try Data(contentsOf: databaseURL), before, "Refusal leaves the plaintext file untouched")
        XCTAssertFalse(try TranscriptStore.hasEncryptedDatabase(in: directory))
    }

    func testAnEmptyFileBecomesANewStore() throws {
        try Data().write(to: databaseURL)
        _ = try TranscriptStore(directory: directory, key: .scratch)
        XCTAssertFalse(try TranscriptStore.isPlaintext(databaseURL))
        XCTAssertEqual(try TranscriptStore(directory: directory, key: .scratch).recent().count, 0)
    }

    func testKeysRoundTripThroughTheTextSettingsShows() throws {
        let key = StoreKey.random()
        XCTAssertEqual(key.hex.count, 64 + 15, "Sixteen groups of four digits")
        XCTAssertEqual(try StoreKey(hex: key.hex), key)
        XCTAssertEqual(try StoreKey(hex: key.hex.uppercased().replacingOccurrences(of: " ", with: "-")), key)
        XCTAssertThrowsError(try StoreKey(hex: String(key.hex.dropLast())))
        // Not a hex digit, wherever it lands: a random key has no "a" one time in sixty, so replacing "a" could change nothing.
        XCTAssertThrowsError(try StoreKey(hex: "g" + key.hex.dropFirst()))
        XCTAssertThrowsError(try StoreKey(bytes: Data(count: 31)))
        XCTAssertNotEqual(StoreKey.random(), StoreKey.random())
        XCTAssertFalse(key.rawLiteral.contains(" "), "A pragma value is one token")
        XCTAssertEqual(key.keyStatement, "PRAGMA key = \"x'\(key.rawHex)'\"")
    }

    func testOtherConnectionsToTheStoreUseItsKey() throws {
        let key = StoreKey.random()
        let store = try TranscriptStore(directory: directory, key: key)
        let pass = try SpeakerPassStore(sharing: store)
        try pass.replace(sessionID: "s1", result: SpeakerPassResult(segments: [(speaker: "speaker-1", start: 0, end: 1)], speakers: ["speaker-1": [1, 0]], durationSeconds: 1, processingSeconds: 0))
        XCTAssertEqual(try pass.speakers(sessionID: "s1").map(\.speakerID), ["speaker-1"])
        try StoreCheckAccess.execute("CREATE TABLE check_marker(x)", in: directory, key: key)
        XCTAssertThrowsError(try StoreCheckAccess.execute("CREATE TABLE other(x)", in: directory, key: StoreKey.random()))
    }
}
