import XCTest
@testable import JotCore

final class DemoFixtureTests: XCTestCase {
    private let account = URL(fileURLWithPath: "/Users/someone")
    private let fake = URL(fileURLWithPath: "/tmp/demo-home")

    private func audio(_ environment: [String: String], bundle: String? = DemoFixture.bundleIdentifier, home: URL? = nil, readable: Bool = true) throws -> URL? {
        try DemoFixture.audio(environment: environment, bundleIdentifier: bundle, home: home ?? fake, accountHome: account, readable: { _ in readable })
    }

    func testAnOrdinaryLaunchIsNotADemo() throws {
        XCTAssertNil(try audio([:], bundle: "space.jot.app", home: account))
        XCTAssertNil(try audio(["CFFIXED_USER_HOME": fake.path], bundle: "space.jot.app"))
    }

    func testTheDemoCopyUnderAFakeHomeGetsItsAudio() throws {
        XCTAssertEqual(try audio(["JOT_DEMO_AUDIO": "/tmp/a.wav", "CFFIXED_USER_HOME": fake.path]), URL(fileURLWithPath: "/tmp/a.wav"))
    }

    func testTheRealAppNeverRunsTheDemo() {
        XCTAssertThrowsError(try audio(["JOT_DEMO_AUDIO": "/tmp/a.wav", "CFFIXED_USER_HOME": fake.path], bundle: "space.jot.app")) {
            XCTAssertEqual($0 as? DemoFixture.Refusal, .wrongApp)
        }
    }

    func testTheDemoNeverRunsInTheAccountsHome() {
        XCTAssertThrowsError(try audio(["JOT_DEMO_AUDIO": "/tmp/a.wav"], home: account)) { XCTAssertEqual($0 as? DemoFixture.Refusal, .realHome) }
        XCTAssertThrowsError(try audio(["JOT_DEMO_AUDIO": "/tmp/a.wav", "CFFIXED_USER_HOME": account.path], home: account)) {
            XCTAssertEqual($0 as? DemoFixture.Refusal, .realHome)
        }
        // The variable is set but the process did not move: its home is still the account's.
        XCTAssertThrowsError(try audio(["JOT_DEMO_AUDIO": "/tmp/a.wav", "CFFIXED_USER_HOME": fake.path], home: account)) {
            XCTAssertEqual($0 as? DemoFixture.Refusal, .realHome)
        }
    }

    func testMissingAudioIsRefused() {
        XCTAssertThrowsError(try audio(["JOT_DEMO_AUDIO": "/tmp/a.wav", "CFFIXED_USER_HOME": fake.path], readable: false)) {
            XCTAssertEqual($0 as? DemoFixture.Refusal, .missingAudio("/tmp/a.wav"))
        }
    }

    func testSamplesArriveAtTheRecordingsPace() {
        var paced = PacedSamples(samples: (0..<40).map(Float.init), sampleRate: 10)
        XCTAssertEqual(paced.take(elapsed: 0.5).samples, [0, 1, 2, 3, 4])
        XCTAssertEqual(paced.take(elapsed: 0.5).samples, [])
        XCTAssertEqual(paced.take(elapsed: 1.2).samples, [5, 6, 7, 8, 9, 10, 11])
    }

    func testAfterTheRecordingTheRoomIsSilent() {
        var paced = PacedSamples(samples: [1, 2, 3], sampleRate: 10)
        XCTAssertEqual(paced.take(elapsed: 0.5).samples, [1, 2, 3, 0, 0])
        XCTAssertEqual(paced.take(elapsed: 0.7).samples, [0, 0])
    }

    func testRewindStartsTheRecordingAgain() {
        var paced = PacedSamples(samples: [1, 2, 3], sampleRate: 10)
        _ = paced.take(elapsed: 0.2)
        paced.rewind()
        XCTAssertEqual(paced.take(elapsed: 0.1).samples, [1])
    }

    func testAStalledReaderLosesTheOldestAudio() {
        var paced = PacedSamples(samples: (0..<100).map(Float.init), sampleRate: 10, limitSeconds: 2)
        let late = paced.take(elapsed: 5)
        XCTAssertEqual(late.dropped, 30)
        XCTAssertEqual(late.samples, (30..<50).map(Float.init))
    }
}
