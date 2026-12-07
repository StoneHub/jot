#if DEBUG
import AVFoundation
import Foundation
import JotCore
import JotEngine
import JotService

/// The demo copy of Jot hears a recording instead of the microphone, so its windows can be recorded with nothing private
/// on screen (docs/DEMO.md). Everything after the microphone is the ordinary app.
@MainActor
enum DemoMode {
    /// Nil for an ordinary launch. A demo that was asked for but cannot run safely ends the process with the reason.
    static let dependencies: SpeechServiceDependencies? = {
        let account = getpwuid(getuid()).flatMap { $0.pointee.pw_dir }.map { URL(fileURLWithPath: String(cString: $0)) }
        do {
            guard let url = try DemoFixture.audio(environment: ProcessInfo.processInfo.environment, bundleIdentifier: Bundle.main.bundleIdentifier,
                                                  home: FileManager.default.homeDirectoryForCurrentUser, accountHome: account) else { return nil }
            let recording = PacedSamples(samples: try AudioClock.resample(url), sampleRate: AudioClock.sampleRate)
            var demo = SpeechServiceDependencies.live
            demo.makeMicrophone = { FileMicrophone(recording) }
            demo.availableInputs = { [AudioInputDevice(id: FileMicrophone.deviceID, name: "Demo audio")] }
            demo.defaultInputUID = { FileMicrophone.deviceID }
            demo.microphoneAuthorization = { .authorized }
            demo.requestMicrophoneAccess = { true }
            // A fixed key: the demo history holds only the recording's words, and the login keychain is never read or written.
            demo.historyKey = { _ in try StoreKey(bytes: Data(repeating: 0x4A, count: StoreKey.byteCount)) }
            return demo
        } catch {
            fputs("Jot demo: \(error)\n", stderr)
            exit(2)
        }
    }()
}

/// Plays the recording from its start each time capture starts, at real-time pace.
final class FileMicrophone: MicrophoneSource {
    static let deviceID = "jot-demo-audio"
    private var recording: PacedSamples
    private var started: ContinuousClock.Instant?

    init(_ recording: PacedSamples) { self.recording = recording }

    var running: Bool { started != nil }
    var bufferedSampleCount: Int { 0 }
    func setInput(uid: String?) throws {}
    func setInputForNextStart(uid: String?) {}
    func shouldIgnoreConfigurationChange() -> Bool { false }

    func start() throws {
        guard started == nil else { return }
        recording.rewind()
        started = .now
    }

    func stop() { started = nil }

    func drain() -> (samples: [Float], dropped: Int, lastAudio: Date, rms: Float) {
        guard let started else { return ([], 0, .distantPast, 0) }
        let elapsed = Double((ContinuousClock.now - started) / .milliseconds(1)) / 1_000
        let due = recording.take(elapsed: elapsed)
        // The level of one tap buffer, as the real microphone reports it.
        let tail = due.samples.suffix(1_365)
        let rms = tail.isEmpty ? 0 : (tail.reduce(0) { $0 + $1 * $1 } / Float(tail.count)).squareRoot()
        return (due.samples, due.dropped, Date(), rms)
    }
}
#endif
