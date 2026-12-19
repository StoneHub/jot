import Foundation
import JotCore
import JotEngine
import os

/// The session continuous listening feeds: its id and clock, the audio not yet cut into recognition chunks, and the session's audio file for the speaker pass.
@MainActor
public final class ListeningTimeline: ObservableObject {
    private final class NotificationToken: @unchecked Sendable {
        private let observer: NSObjectProtocol
        init(_ observer: NSObjectProtocol) { self.observer = observer }
        deinit { NotificationCenter.default.removeObserver(observer) }
    }

    @Published public private(set) var activeSessionID: String?
    private(set) var sessionID = UUID().uuidString
    /// Wall-clock start of the current ambient session; Live counts elapsed time from it.
    public private(set) var sessionStarted = Date()
    /// When this session last produced a row, so a quiet stretch can be measured.
    var lastAmbientRowAt: Date?
    private(set) var ambientOffset = 0.0
    private var ambient: [Float] = []
    /// The session's audio on disk for the speaker pass; nil while no ambient session runs.
    private var sessionAudio: SessionAudioFile?
    /// Where session audio files are written; matches `SessionAudioPaths.directory` in production and follows `dependencies.dataDirectory()` in isolated checks.
    var sessionAudioDirectory: URL = SessionAudioPaths.directory
    private var consecutiveSilentSamples = 0
    /// Whether the buffered audio has had a drain above the quiet level. Only such a buffer closes early on silence.
    private var heardSinceFlush = false
    /// Tracks silence across short non-final live-tap slices so a real pause still closes the open speech stream.
    private var liveHeardSpeechSinceFinal = false
    private var liveSilentSamplesSinceSpeech = 0
    /// Shorter audio is dropped: recognition on it is noise.
    private static let minimumJobSamples = AudioClock.samples(seconds: 0.2)
    /// Bounds the audio queued for recognition, final chunks included. The recovery harness lowers the budget to reach it.
    var backlog = RecognitionBacklog()
    /// Cached tick-path settings invalidated by `UserDefaults.didChangeNotification` and Low Power Mode changes.
    private let settingsDirty = OSAllocatedUnfairLock(initialState: true)
    private let defaultsObserver: NotificationToken
    private var cachedSilenceLevel: Float = 0
    private var cachedChunkMaximumSeconds = CaptureChunkScheduler.defaultMaximumSeconds
    private var cachedChunkSilenceSeconds = CaptureChunkScheduler.defaultSilenceSeconds
    private var cachedLowPower = false
    private var cachedHolding = false
    private var cachedLiveDictating = false
    private var cachedFastLive = false
    private var cachedScheduler = CaptureChunkScheduler()
    private let settings: JotSettings
    private let library: SessionLibrary
    private let speakers: SpeakerRecognizer
    private let transcriber: Transcriber
    private let now: @MainActor () -> Date
    private let lowPowerMode: () -> Bool
    private let isListening: () -> Bool
    private let isDictating: () -> Bool
    private let isLiveDictating: () -> Bool
    private let isFastLiveStreaming: () -> Bool
    private let receivedAudio: (Date) -> Void
    private let droppedAudio: (Double) -> Void
    private let recordEvent: (CaptureEventKind, String, Double?) -> Void
    private let setNotice: (String) -> Void
    private let markDictationGap: (String) -> Void

    init(settings: JotSettings, library: SessionLibrary, speakers: SpeakerRecognizer, transcriber: Transcriber,
         now: @escaping @MainActor () -> Date, lowPowerMode: @escaping () -> Bool,
         isListening: @escaping () -> Bool, isDictating: @escaping () -> Bool,
         isLiveDictating: @escaping () -> Bool = { false },
         isFastLiveStreaming: @escaping () -> Bool = { false },
         receivedAudio: @escaping (Date) -> Void, droppedAudio: @escaping (Double) -> Void,
         recordEvent: @escaping (CaptureEventKind, String, Double?) -> Void, setNotice: @escaping (String) -> Void,
         markDictationGap: @escaping (String) -> Void) {
        self.settings = settings
        self.library = library
        self.speakers = speakers
        self.transcriber = transcriber
        self.now = now; self.lowPowerMode = lowPowerMode; self.isListening = isListening
        self.isDictating = isDictating; self.isLiveDictating = isLiveDictating; self.isFastLiveStreaming = isFastLiveStreaming
        self.receivedAudio = receivedAudio; self.droppedAudio = droppedAudio
        self.recordEvent = recordEvent; self.setNotice = setNotice
        self.markDictationGap = markDictationGap
        let dirtyFlag = settingsDirty
        let token = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: settings.defaults,
            queue: nil
        ) { _ in
            dirtyFlag.withLock { $0 = true }
        }
        self.defaultsObserver = NotificationToken(token)
    }

    func invalidateSettingsCache() {
        settingsDirty.withLock { $0 = true }
    }

    private func currentTickSettings() -> (silenceLevel: Float, scheduler: CaptureChunkScheduler, fastLive: Bool) {
        let dirty = settingsDirty.withLock { flag -> Bool in
            let wasDirty = flag
            flag = false
            return wasDirty
        }
        let lowPower = lowPowerMode()
        let holding = isDictating()
        let liveDictating = isLiveDictating()
        let fastLive = liveDictating && isFastLiveStreaming()
        if dirty {
            cachedSilenceLevel = Float(settings.double(JotSettings.silenceLevel))
            cachedChunkMaximumSeconds = settings.double(JotSettings.chunkMaximumSeconds)
            cachedChunkSilenceSeconds = settings.double(JotSettings.chunkSilenceSeconds)
        }
        if dirty || lowPower != cachedLowPower || holding != cachedHolding || liveDictating != cachedLiveDictating || fastLive != cachedFastLive {
            cachedLowPower = lowPower
            cachedHolding = holding
            cachedLiveDictating = liveDictating
            cachedFastLive = fastLive
            // A longer ambient window must not defer recovery writes during a hold.
            // Fast live-tap streaming feeds 200 ms slices straight into SpeechAnalyzer while keeping ambient at 3 s.
            let maximum: Double
            let silence: Double
            if fastLive {
                maximum = min(cachedChunkMaximumSeconds, 0.2)
                silence = min(cachedChunkSilenceSeconds, 0.45)
            } else if liveDictating {
                maximum = min(cachedChunkMaximumSeconds, 1.5)
                silence = min(cachedChunkSilenceSeconds, 0.5)
            } else if holding {
                maximum = min(cachedChunkMaximumSeconds, CaptureChunkScheduler.defaultMaximumSeconds)
                silence = cachedChunkSilenceSeconds
            } else {
                maximum = LowPowerListening.chunkMaximumSeconds(cachedChunkMaximumSeconds, lowPower: lowPower)
                silence = cachedChunkSilenceSeconds
            }
            cachedScheduler = CaptureChunkScheduler(
                sampleRate: AudioClock.sampleRate, maximumSeconds: maximum,
                minimumSeconds: CaptureChunkScheduler.defaultMinimumSeconds,
                silenceSeconds: silence
            )
        }
        return (cachedSilenceLevel, cachedScheduler, fastLive)
    }

    /// Audio received but not yet cut into a recognition chunk.
    var bufferedSampleCount: Int { ambient.count }

    /// Starts a new session on the listening timeline: a fresh id and clock, an empty buffer, and an audio file for the speaker pass when it keeps audio.
    func beginSession(at start: Date, withAudio: Bool = true) {
        invalidateSettingsCache()
        sessionID = UUID().uuidString; sessionStarted = start; ambientOffset = 0; activeSessionID = sessionID
        ambient = []; consecutiveSilentSamples = 0; heardSinceFlush = false; lastAmbientRowAt = nil
        liveHeardSpeechSinceFinal = false; liveSilentSamplesSinceSpeech = 0
        if withAudio, settings.bool(JotDefaultsKey.keepAudioForSpeakerPass) { sessionAudio = SessionAudioFile(sessionID: sessionID, directory: sessionAudioDirectory) }
    }

    func ingestAudio(samples: [Float], dropped: Int, lastAudio: Date, rms: Float) {
        guard !samples.isEmpty || dropped > 0 else { return }
        receivedAudio(lastAudio)
        if dropped > 0 {
            let lostSeconds = AudioClock.seconds(samples: dropped + ambient.count)
            droppedAudio(lostSeconds)
            recordEvent(.audioGap, "Capture queue overflow discarded audio.", lostSeconds)
            // End attribution continuity rather than silently stitching across lost audio.
            ambientOffset += AudioClock.seconds(samples: ambient.count + dropped); ambient = []; heardSinceFlush = false
            liveHeardSpeechSinceFinal = false; liveSilentSamplesSinceSpeech = 0
            sessionAudio?.appendSilence(samples: dropped)
            setNotice("Audio backlog overflow: a gap was recorded.")
            markDictationGap("Some microphone audio was lost before recognition. Saved dictation remains available to retry.")
        }
        if isListening() {
            let (silenceLevel, scheduler, fastLive) = currentTickSettings()
            let quiet = rms < silenceLevel
            if fastLive {
                if !quiet {
                    if !liveHeardSpeechSinceFinal, !ambient.isEmpty { flushAmbient(final: true) }
                    liveHeardSpeechSinceFinal = true
                    liveSilentSamplesSinceSpeech = 0
                } else if liveHeardSpeechSinceFinal {
                    liveSilentSamplesSinceSpeech += samples.count
                }
                ambient.append(contentsOf: samples)
                sessionAudio?.append(samples)
                if liveHeardSpeechSinceFinal && liveSilentSamplesSinceSpeech >= scheduler.silenceSamples {
                    flushAmbient(final: true)
                    return
                }
                if liveHeardSpeechSinceFinal {
                    while ambient.count >= scheduler.maximumSamples {
                        flushAmbient(sampleCount: scheduler.maximumSamples)
                    }
                } else if ambient.count >= AudioClock.samples(seconds: CaptureChunkScheduler.defaultMaximumSeconds) {
                    // Stay quiet-efficient during silence before speech starts in a live tap.
                    flushAmbient(sampleCount: ambient.count)
                }
                return
            }
            liveHeardSpeechSinceFinal = false
            liveSilentSamplesSinceSpeech = 0
            // A quiet room has no sentence to deliver, so its audio waits for the hard limit instead of closing
            // a chunk every silence. Sound closes the quiet audio at once, so speech still starts a chunk of its own.
            if !quiet, !heardSinceFlush, !ambient.isEmpty { flushAmbient(final: true) }
            ambient.append(contentsOf: samples)
            sessionAudio?.append(samples)
            consecutiveSilentSamples = quiet ? consecutiveSilentSamples + samples.count : 0
            if !quiet { heardSinceFlush = true }
            // Enqueue every complete bounded block, retaining the tail. A silence can
            // close the tail early so sentence delivery usually beats the hard limit.
            while ambient.count >= scheduler.maximumSamples {
                flushAmbient(sampleCount: scheduler.maximumSamples)
            }
            if heardSinceFlush, scheduler.shouldFlush(bufferedSamples: ambient.count,
                consecutiveSilentSamples: consecutiveSilentSamples) { flushAmbient(final: true) }
        }
    }

    /// The normal end and an automatic pause run the pass, since Resume starts a new session and this one is complete. The Pause button discards the file along with the rest of its unfinished audio.
    /// Capture keeps running; only the session it feeds changes, so the speaker pass and Live both start fresh on the next speech.
    func rotateSession() {
        let spoken = lastAmbientRowAt != nil
        flushAmbient(final: true)
        if spoken { recordEvent(.sessionSplit, "New session started after \(settings.int(JotDefaultsKey.newSessionAfterSilence)) minutes of quiet.", nil) }
        endSessionAudio(runPass: spoken)
        beginSession(at: now())
        library.refreshSessions()
    }

    func endSessionAudio(runPass: Bool) {
        // The session's gap closes with it, so its event carries the length and the session it belongs to.
        if let withheld = backlog.close() { recordBacklogGapEnd(withheld) }
        guard let file = sessionAudio else { return }
        sessionAudio = nil
        guard runPass else { file.discard(); return }
        speakers.enqueuePass(file)
    }

    /// Switching the speaker pass off deletes the running session's file.
    func discardSessionAudio() { sessionAudio?.discard(); sessionAudio = nil }

    func flushAmbient(sampleCount: Int? = nil, final: Bool = false) {
        guard !ambient.isEmpty || final else { return }
        let count = min(sampleCount ?? ambient.count, ambient.count)
        let samples = Array(ambient.prefix(count))
        ambient.removeFirst(count)
        if ambient.isEmpty { consecutiveSilentSamples = 0; heardSinceFlush = false }
        if final { liveHeardSpeechSinceFinal = false; liveSilentSamplesSinceSpeech = 0 }
        let start = ambientOffset; ambientOffset += AudioClock.seconds(samples: samples.count)
        guard final || samples.count >= Self.minimumJobSamples else { return }
        // An empty final block only closes a recognition window; while the queue is full, its tail is closed already.
        if samples.isEmpty, backlog.isFull { return }
        let seconds = AudioClock.seconds(samples: samples.count)
        switch backlog.offer(seconds: seconds, queuedSeconds: transcriber.queuedAudioSeconds) {
        case .queue(let endedGapSeconds):
            if let endedGapSeconds { recordBacklogGapEnd(endedGapSeconds) }
        case .withhold(let began):
            // The chunk is not kept: a stalled recognizer must not retain audio without bound. The clock above already
            // moved past it, so the gap stays visible in the session's timing, and the dropped figure and events account for it.
            droppedAudio(seconds)
            if began {
                transcriber.closeQueuedTail()
                recordEvent(.audioGap, "Recognition fell behind; audio from here is not queued until it catches up.", nil)
                setNotice("Recognition has fallen behind, and new audio is not being recognized. If it does not catch up, choose Unload Models, then Resume.")
            }
            markDictationGap("Dictation is partially saved, but recognition fell behind and some audio was not queued. Retry only after reviewing it.")
            return
        }
        transcriber.enqueue(AudioJob(sessionID: sessionID, startedAt: sessionStarted, offset: start, samples: samples, ticket: UUID(), isFinal: final,
            keepsFillers: isDictating(), isLiveDictation: isLiveDictating()))
    }

    private func recordBacklogGapEnd(_ seconds: Double) {
        recordEvent(.audioGap, "Recognition caught up; the audio withheld meanwhile was not recognized.", seconds)
    }
}
