import Foundation
import JotCore
import JotEngine

/// One ambient session's audio for the offline speaker pass. The shared writer owns file I/O and bounded admission.
final class SessionAudioFile: @unchecked Sendable {
    struct Outcome: Sendable {
        let url: URL
        let key: AudioEncryptionKey
        let durationSeconds: Double
        let truncated: Bool
    }
    /// Two hours of mono 16 kHz Float32; a longer session keeps its first two hours for the pass.
    static let byteLimit = AudioClock.samples(seconds: 7200) * MemoryLayout<Float>.size
    let sessionID: String
    let url: URL
    let key: AudioEncryptionKey
    private let writer: SessionAudioWriter

    /// `directory` is for the check harness, which keeps its files out of the service directory.
    init(sessionID: String, directory: URL = SessionAudioPaths.directory) {
        self.sessionID = sessionID
        url = SessionAudioPaths.url(sessionID: sessionID, in: directory)
        let key = AudioEncryptionKey.random()
        self.key = key
        writer = SessionAudioWriter(url: url, byteLimit: Self.byteLimit, key: key)
    }

    func append(_ samples: [Float]) { writer.append(samples) }
    func appendSilence(samples count: Int) { writer.appendSilence(samples: count) }

    /// Throws instead of offering a discontinuous file to the pass when writes overflow or fail.
    func finish() async throws -> Outcome? {
        guard let result = try await writer.finish() else { return nil }
        return Outcome(url: url, key: key, durationSeconds: AudioClock.seconds(samples: result.bytes / MemoryLayout<Float>.size),
                       truncated: result.truncated)
    }

    func discard() { writer.discard() }

    /// Deletes the files an earlier run left behind and returns their session ids so each deletion is logged.
    static func discardStale(except sessionID: String, in directory: URL = SessionAudioPaths.directory) -> [String] {
        let stale = SessionAudioPaths.staleSessionIDs(except: sessionID, in: directory)
        for url in SessionAudioPaths.staleURLs(except: sessionID, in: directory) { try? FileManager.default.removeItem(at: url) }
        return stale
    }
}
