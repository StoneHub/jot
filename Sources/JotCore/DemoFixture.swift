import Foundation

/// A recording handed out at the pace a microphone would deliver it, for the demo app (docs/DEMO.md).
public struct PacedSamples: Sendable {
    public let samples: [Float]
    public let sampleRate: Int
    /// A stalled reader gets at most this much at once, as the microphone's own queue would give.
    public let limit: Int
    private var position = 0

    public init(samples: [Float], sampleRate: Int, limitSeconds: Double = 8) {
        self.samples = samples
        self.sampleRate = sampleRate
        limit = Int(limitSeconds * Double(sampleRate))
    }

    public mutating func rewind() { position = 0 }

    /// The samples that became due by `elapsed` seconds after the start, and how many older ones were skipped.
    /// Past the end of the recording the room is silent: zeros, so the pipeline closes its last phrase.
    public mutating func take(elapsed: Double) -> (samples: [Float], dropped: Int) {
        let due = max(position, Int(elapsed * Double(sampleRate)))
        let dropped = max(0, due - position - limit)
        let lower = position + dropped
        position = due
        guard due > lower else { return ([], dropped) }
        let recorded = lower < samples.count ? Array(samples[lower..<min(due, samples.count)]) : []
        return (recorded + [Float](repeating: 0, count: due - lower - recorded.count), dropped)
    }
}

/// Decides whether this launch is the demo. The demo hears a file instead of the microphone, so it must never open the
/// user's own history: it runs only as the separately named demo copy of the app, under a home folder that is not the account's.
public enum DemoFixture {
    public static let bundleIdentifier = "space.jot.app.demo"
    public static let audioVariable = "JOT_DEMO_AUDIO"

    public enum Refusal: Error, Equatable, CustomStringConvertible {
        case wrongApp, realHome, missingAudio(String)
        public var description: String {
            switch self {
            case .wrongApp: "\(audioVariable) is only for the demo copy of Jot (\(bundleIdentifier)); see docs/DEMO.md."
            case .realHome: "The demo needs CFFIXED_USER_HOME set to a folder that is not your home folder; see docs/DEMO.md."
            case .missingAudio(let path): "The demo audio is not readable: \(path)"
            }
        }
    }

    /// The audio file for a demo launch, nil for an ordinary launch, or the reason a requested demo cannot run.
    public static func audio(environment: [String: String], bundleIdentifier: String?, home: URL, accountHome: URL?,
                             readable: (String) -> Bool = FileManager.default.isReadableFile(atPath:)) throws -> URL? {
        guard let path = environment[audioVariable], !path.isEmpty else { return nil }
        guard bundleIdentifier == Self.bundleIdentifier else { throw Refusal.wrongApp }
        guard let fixed = environment["CFFIXED_USER_HOME"], !fixed.isEmpty, let accountHome,
              home.standardizedFileURL.path == URL(fileURLWithPath: fixed).standardizedFileURL.path,
              home.standardizedFileURL.path != accountHome.standardizedFileURL.path else { throw Refusal.realHome }
        guard readable(path) else { throw Refusal.missingAudio(path) }
        return URL(fileURLWithPath: path)
    }
}
