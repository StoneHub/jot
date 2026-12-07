import XCTest
@testable import JotCore

final class SessionAudioTests: XCTestCase {
    func testStaleFilesIncludeCurrentAndLegacyAudioExceptTheRunningSession() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-audio-" + UUID().uuidString)
        try SessionAudioPaths.prepareDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["old-a.jotaudio", "running.jotaudio", "old-b.f32", "old-b.jotaudio", "notes.txt"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        XCTAssertEqual(SessionAudioPaths.staleSessionIDs(except: "running", in: directory), ["old-a", "old-b"])
        XCTAssertEqual(SessionAudioPaths.staleURLs(except: "running", in: directory).map(\.lastPathComponent).sorted(),
                       ["old-a.jotaudio", "old-b.f32", "old-b.jotaudio"])
        XCTAssertEqual(SessionAudioPaths.url(sessionID: "running", in: directory).lastPathComponent, "running.jotaudio")
    }

    func testMissingDirectoryHasNoStaleFiles() {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        XCTAssertEqual(SessionAudioPaths.staleSessionIDs(except: "x", in: missing), [])
    }
}
