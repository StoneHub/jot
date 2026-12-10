import Accelerate
import Foundation
import AVFoundation
import CoreML
import FluidAudio
import JotCore
import os

/// Reusable resampler for the real-time microphone tap: preallocates its output `AVAudioPCMBuffer`
/// and grows it only if Core Audio ever delivers a larger input buffer than expected.
public final class ReusablePCMConverter: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let sourceRate: Double
    private let targetFormat: AVAudioFormat
    private var outputBuffer: AVAudioPCMBuffer

    public init?(from source: AVAudioFormat, to target: AVAudioFormat, initialInputFrames: AVAudioFrameCount = 4096) {
        guard source.sampleRate > 0, target.sampleRate > 0,
              let converter = AVAudioConverter(from: source, to: target) else { return nil }
        let initialCapacity = Self.requiredCapacity(
            for: initialInputFrames,
            sourceRate: source.sampleRate,
            targetRate: target.sampleRate
        )
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: initialCapacity) else { return nil }
        self.converter = converter
        self.sourceRate = source.sampleRate
        self.targetFormat = target
        self.outputBuffer = outputBuffer
    }

    public var outputBufferCapacity: AVAudioFrameCount { outputBuffer.frameCapacity }
    internal var outputBufferIdentity: ObjectIdentifier { ObjectIdentifier(outputBuffer) }

    /// Converts `buffer` into the reusable output buffer and returns a zero-copy view of its mono Float32 samples.
    /// The returned pointer is valid only until the next call to `convert(_:)`.
    public func convert(_ buffer: AVAudioPCMBuffer) -> UnsafeBufferPointer<Float>? {
        guard buffer.frameLength > 0 else { return nil }
        let needed = Self.requiredCapacity(
            for: buffer.frameLength,
            sourceRate: sourceRate,
            targetRate: targetFormat.sampleRate
        )
        if needed > outputBuffer.frameCapacity {
            guard let grown = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: needed) else { return nil }
            outputBuffer = grown
        }
        outputBuffer.frameLength = 0
        var supplied = false
        var error: NSError?
        converter.convert(to: outputBuffer, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, outputBuffer.frameLength > 0,
              let channel = outputBuffer.floatChannelData?[0] else { return nil }
        return UnsafeBufferPointer(start: channel, count: Int(outputBuffer.frameLength))
    }

    private static func requiredCapacity(
        for inputFrames: AVAudioFrameCount,
        sourceRate: Double,
        targetRate: Double
    ) -> AVAudioFrameCount {
        AVAudioFrameCount(ceil(Double(inputFrames) * targetRate / sourceRate) + 32)
    }
}

/// Bounded double-buffered queue between the real-time audio tap and the consumer drain loop.
/// Appends write directly from an `UnsafeBufferPointer<Float>` into pre-reserved storage under `OSAllocatedUnfairLock`;
/// `drain()` swaps buffers in O(1) under the lock and computes RMS outside the lock.
public final class AudioSampleQueue: Sendable {
    private struct State {
        var pending: [Float]
        var spare: [Float]
        var dropped = 0
        var lastAudio = Date.distantPast
        var lastRMS: Float = 0
    }

    public let queueLimit: Int
    private let reserveCapacity: Int
    private let lock: OSAllocatedUnfairLock<State>

    public init(
        queueLimit: Int = AudioClock.samples(seconds: 8),
        initialBufferCapacity: Int = AudioClock.samples(seconds: 1)
    ) {
        let limit = max(1, queueLimit)
        let reserve = min(limit, max(1, initialBufferCapacity))
        var pending: [Float] = []
        pending.reserveCapacity(reserve)
        var spare: [Float] = []
        spare.reserveCapacity(reserve)
        self.queueLimit = limit
        self.reserveCapacity = reserve
        self.lock = OSAllocatedUnfairLock(initialState: State(pending: pending, spare: spare))
    }

    public func reset() {
        lock.withLock { state in
            state.pending.removeAll(keepingCapacity: true)
            if state.pending.capacity < reserveCapacity { state.pending.reserveCapacity(reserveCapacity) }
            state.spare.removeAll(keepingCapacity: true)
            if state.spare.capacity < reserveCapacity { state.spare.reserveCapacity(reserveCapacity) }
            state.dropped = 0
        }
    }

    public func append(_ samples: UnsafeBufferPointer<Float>, at date: Date = Date()) {
        lock.withLockUnchecked { state in
            state.lastAudio = date
            guard !samples.isEmpty else { return }
            if samples.count >= queueLimit {
                let dropFromIncoming = samples.count - queueLimit
                state.dropped += state.pending.count + dropFromIncoming
                state.pending.removeAll(keepingCapacity: true)
                let tail = UnsafeBufferPointer(rebasing: samples[dropFromIncoming...])
                state.pending.append(contentsOf: tail)
                return
            }
            let overflow = state.pending.count + samples.count - queueLimit
            if overflow > 0 {
                state.pending.removeFirst(overflow)
                state.dropped += overflow
            }
            state.pending.append(contentsOf: samples)
        }
    }

    public var bufferedSampleCount: Int {
        lock.withLock { $0.pending.count }
    }

    public func drain() -> (samples: [Float], dropped: Int, lastAudio: Date, rms: Float) {
        let handoff: (samples: [Float], dropped: Int, lastAudio: Date, lastRMS: Float) = lock.withLock { state in
            let dropped = state.dropped
            state.dropped = 0
            guard !state.pending.isEmpty else {
                return ([], dropped, state.lastAudio, state.lastRMS)
            }
            var taken: [Float] = []
            swap(&taken, &state.pending)
            swap(&state.pending, &state.spare)
            return (taken, dropped, state.lastAudio, state.lastRMS)
        }
        guard !handoff.samples.isEmpty else {
            return (handoff.samples, handoff.dropped, handoff.lastAudio, handoff.lastRMS)
        }
        let computedRMS = Self.rms(of: handoff.samples)
        var nextSpare: [Float] = []
        nextSpare.reserveCapacity(reserveCapacity)
        let preparedSpare = nextSpare
        lock.withLock { state in
            state.lastRMS = computedRMS
            if state.spare.capacity < reserveCapacity {
                state.spare = preparedSpare
            }
        }
        return (handoff.samples, handoff.dropped, handoff.lastAudio, computedRMS)
    }

    public static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var value: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_rmsqv(base, 1, &value, vDSP_Length(buffer.count))
        }
        return value
    }
}

/// Tracks per-chunk Silero VAD probabilities on the session clock across `RecognitionCommitWindow` overlaps
/// so VAD runs only once per newly arrived block while speech in the uncommitted tail still triggers ASR.
struct SpeechActivityWindow: Sendable {
    struct Span: Equatable, Sendable {
        let start: Double
        let end: Double
        let probability: Float
    }

    private(set) var spans: [Span] = []

    mutating func record(
        offset: Double,
        sampleCount: Int,
        probabilities: [Float],
        chunkSize: Int = VadManager.chunkSize,
        sampleRate: Int = AudioClock.sampleRate
    ) {
        guard sampleCount > 0, !probabilities.isEmpty, chunkSize > 0, sampleRate > 0 else { return }
        let totalEnd = offset + Double(sampleCount) / Double(sampleRate)
        let chunkSeconds = Double(chunkSize) / Double(sampleRate)
        for (index, probability) in probabilities.enumerated() {
            let start = offset + Double(index) * chunkSeconds
            guard start < totalEnd else { break }
            let end = min(totalEnd, start + chunkSeconds)
            spans.append(Span(start: start, end: end, probability: probability))
        }
    }

    func maxProbability(from start: Double, to end: Double) -> Float? {
        guard end > start else { return nil }
        var best: Float?
        for span in spans where span.end > start && span.start < end {
            if let current = best {
                if span.probability > current { best = span.probability }
            } else {
                best = span.probability
            }
        }
        return best
    }

    mutating func prune(before time: Double) {
        spans.removeAll { $0.end <= time }
    }

    mutating func reset() {
        spans.removeAll(keepingCapacity: false)
    }
}

/// One inference worker. The controller never submits overlapping jobs.
public actor SpeechPipeline {
    /// Speaker probabilities are kept 4.5 s behind `job.offset` so every frame inside
    /// `RecognitionCommitWindow`'s 4 s retained overlap (2 s left context + 2 s uncommitted tail) stays available.
    static let probabilityRetentionSeconds: Double = 4.5

    static func probabilityRetentionStartFrame(jobOffset: Double, baseOffset: Double) -> Int {
        Int(floor((jobOffset - baseOffset - probabilityRetentionSeconds) / 0.08))
    }

    /// Turns gated audio into timed words; see `RecognitionEngine`.
    private let engine: any RecognitionEngine
    private var vad: VadManager?
    private var diarizer: SortformerDiarizer?
    private let customDetectSpeech: (@Sendable ([Float]) async throws -> [Float])?
    private let customDiarize: (@Sendable ([Float]) throws -> [(frame: Int, probabilities: [Float])])?
    private let customResetDiarizer: (@Sendable () -> Void)?
    private var sessionID = ""
    private var expectedOffset: Double = 0
    private var baseOffset: Double = 0
    /// Speaker probabilities by 0.08-second frame of the session clock, counted from `baseOffset`.
    private var probabilities: [Int: [Float]] = [:]
    /// Holds quiet audio back from the speaker model and maps its frames onto the session clock.
    private var speakerFeed = SpeakerModelFeed()
    private var recognitionWindow = RecognitionCommitWindow()
    /// Incremental Silero VAD scores on the session clock so only newly arrived audio runs VAD.
    private var speechActivity = SpeechActivityWindow()
    /// Last confirmed speaker of the previous ambient block, carried forward while audio stays continuous.
    private var lastSpeaker: String?
    /// Downloaded with the live models and loaded only for a pass, on its own actor so a long pass never blocks live inference.
    public nonisolated let speakerPass = SpeakerPass()
    /// The owner's settings; the speech gate is read from them at each job.
    private let settings: JotSettings

    public init(settings: JotSettings, engine: any RecognitionEngine = ParakeetEngine()) {
        self.settings = settings
        self.engine = engine
        self.customDetectSpeech = nil
        self.customDiarize = nil
        self.customResetDiarizer = nil
    }

    internal init(
        settings: JotSettings,
        engine: any RecognitionEngine,
        detectSpeech: @escaping @Sendable ([Float]) async throws -> [Float],
        diarize: @escaping @Sendable ([Float]) throws -> [(frame: Int, probabilities: [Float])] = { _ in [] },
        resetDiarizer: @escaping @Sendable () -> Void = {}
    ) {
        self.settings = settings
        self.engine = engine
        self.customDetectSpeech = detectSpeech
        self.customDiarize = diarize
        self.customResetDiarizer = resetDiarizer
    }

    internal var retainedProbabilityFrames: [Int: [Float]] { probabilities }

    public func prepare() async throws {
        try await engine.load()
        try Task.checkCancellation()
        if vad == nil { vad = try await VadManager() }
        try Task.checkCancellation()
        if diarizer == nil {
            let config = SortformerConfig.default
            let models = try await SortformerModels.loadFromHuggingFace(config: config, computeUnits: .cpuAndNeuralEngine)
            var timeline = DiarizerTimelineConfig.sortformerDefault
            timeline.maxStoredFrames = 1000
            timeline.storeSegments = false
            let manager = SortformerDiarizer(config: config, timelineConfig: timeline)
            manager.initialize(models: models)
            diarizer = manager
        }
        try Task.checkCancellation()
        try await speakerPass.ensureDownloaded()
    }

    public func unload() async {
        await speakerPass.unload()
        await engine.unload()
        vad = nil; diarizer = nil; lastSpeaker = nil; speakerFeed.reset()
        probabilities.removeAll(keepingCapacity: false)
        recognitionWindow.reset()
        speechActivity.reset()
        sessionID = ""; expectedOffset = 0; baseOffset = 0
    }

    public func testFile(_ url: URL, tuning: TranscriptionTuning = .init()) async throws -> SpeechOutput {
        let file = try AVAudioFile(forReading: url)
        guard Double(file.length) / file.processingFormat.sampleRate <= 60 else { throw JotError.message("Diagnostic files must be at most 60 seconds.") }
        let samples = try AudioConverter().resampleAudioFile(url)
        return try await infer(AudioJob(sessionID: UUID().uuidString, startedAt: Date(), offset: 0,
            samples: samples, ticket: UUID(), isFinal: true), tuning: tuning)
    }

    public func infer(_ job: AudioJob, tuning: TranscriptionTuning = .init()) async throws -> SpeechOutput {
        guard (vad != nil || customDetectSpeech != nil),
              (diarizer != nil || customDiarize != nil) else {
            throw JotError.message("Prepare models before listening.")
        }
        try Task.checkCancellation()
        let begin = Date()
        var recognitionPlanResolved = false
        if sessionID != job.sessionID || abs(job.offset - expectedOffset) > 0.02 {
            diarizer?.reset(); customResetDiarizer?()
            speakerFeed.reset(); probabilities.removeAll(); recognitionWindow.reset(); speechActivity.reset()
            sessionID = job.sessionID; baseOffset = job.offset; lastSpeaker = nil
        }
        expectedOffset = job.offset + Double(job.samples.count) / 16000
        let recognitionPlan = recognitionWindow.plan(sessionID: job.sessionID, offset: job.offset,
            newSamples: job.samples, isFinal: job.isFinal)
        let recognitionSamples = recognitionPlan.samples
        defer {
            // A final barrier or failed inference closes this recognition
            // segment. SpeechService records a gap after errors, while the
            // pipeline must not grow or replay unbounded failed audio.
            if job.isFinal || !recognitionPlanResolved {
                recognitionWindow.reset()
                speechActivity.reset()
            }
        }
        // Conservative neural speech gate; uncertain speaker attribution does not suppress ASR.
        // Run Silero VAD only on newly arrived audio (`job.samples`) instead of re-scoring the full
        // 7 s overlap window, while retaining prior chunk scores across the uncommitted tail so
        // speech at the tail still runs ASR on the next block or empty final flush.
        // Ambient audio whose every tenth of a second is under the capture's quiet level skips it too: a quiet
        // room is most of a listening day. A held dictation always asks the voice detector, so a whisper still counts.
        let windowEnd = recognitionPlan.bufferOffset + AudioClock.seconds(samples: recognitionSamples.count)
        let newAudioAudible = !job.samples.isEmpty && (
            job.keepsFillers
            || AudioLevel.loudestWindowRMS(job.samples) >= Float(settings.double(JotSettings.silenceLevel))
        )
        if newAudioAudible {
            do {
                let chunkProbabilities: [Float]
                if let customDetectSpeech {
                    chunkProbabilities = try await customDetectSpeech(job.samples)
                } else if let vad {
                    chunkProbabilities = try await vad.process(job.samples).map(\.probability)
                } else {
                    chunkProbabilities = []
                }
                speechActivity.record(
                    offset: job.offset,
                    sampleCount: job.samples.count,
                    probabilities: chunkProbabilities
                )
            } catch {
                // Held, not lost: the model's frames stay on the session clock after a failed job.
                speakerFeed.holdQuiet(job.samples)
                throw error
            }
        }
        let gate = Float(settings.double(JotSettings.speechGate))
        let speechProbability = speechActivity.maxProbability(from: recognitionPlan.commitStart, to: windowEnd)
        let heardSpeech = (speechProbability ?? 0) >= gate
        if heardSpeech {
            let audio = speakerFeed.releaseForSpeech(job.samples)
            if !audio.isEmpty {
                if let customDiarize {
                    for entry in try customDiarize(audio) {
                        probabilities[speakerFeed.sessionFrame(forModelFrame: entry.frame)] = entry.probabilities
                    }
                } else if let diarizer {
                    diarizer.addAudio(audio)
                    while let update = try diarizer.process() {
                        try Task.checkCancellation()
                        let chunk = update.chunkResult
                        for frame in 0..<chunk.finalizedFrameCount {
                            probabilities[speakerFeed.sessionFrame(forModelFrame: chunk.startFrame + frame)] = (0..<4).map { chunk.probability(speaker: $0, frame: frame, numSpeakers: 4) }
                        }
                        for frame in 0..<chunk.tentativeFrameCount {
                            probabilities[speakerFeed.sessionFrame(forModelFrame: chunk.tentativeStartFrame + frame)] = (0..<4).map { chunk.tentativeProbability(speaker: $0, frame: frame, numSpeakers: 4) }
                        }
                    }
                }
            }
        } else {
            speakerFeed.holdQuiet(job.samples)
        }
        let keepFrom = Self.probabilityRetentionStartFrame(jobOffset: job.offset, baseOffset: baseOffset)
        probabilities = probabilities.filter { $0.key >= keepFrom }
        guard heardSpeech else {
            recognitionWindow.commit(recognitionPlan)
            speechActivity.prune(before: recognitionPlan.commitEnd)
            recognitionPlanResolved = true
            return SpeechOutput(transcripts: [], text: "", processingSeconds: Date().timeIntervalSince(begin), speechProbability: speechProbability)
        }
        try Task.checkCancellation()
        let decoded = try await engine.recognize(recognitionSamples)
        try Task.checkCancellation()
        let words = recognitionWindow.newWords(from: decoded, for: recognitionPlan)
        let text = words.map(\.word).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        recognitionWindow.commit(recognitionPlan, words: words)
        speechActivity.prune(before: recognitionPlan.commitEnd)
        recognitionPlanResolved = true
        guard !text.isEmpty else { return SpeechOutput(transcripts: [], text: "", processingSeconds: Date().timeIntervalSince(begin), speechProbability: speechProbability) }
        var segments: [Transcript] = []
        var wordsByTranscript: [String: [AttributedWord]] = [:]
        if !words.isEmpty {
            let attributed = words.map { word -> AttributedWord in
                let start = recognitionPlan.bufferOffset + word.startTime - job.offset
                let end = recognitionPlan.bufferOffset + word.endTime - job.offset
                let frame = Int((job.offset - baseOffset + (start + end) / 2) / 0.08)
                return AttributedWord(text: word.word, start: start, end: end, probabilities: probabilities[frame] ?? [])
            }
            let turns = TranscriptGrouping.turns(attributed, tuning: tuning, continuing: lastSpeaker)
            if let final = turns.last?.speaker, final != "overlap" { lastSpeaker = final }
            segments = turns.map { turn in
                Transcript(sessionID: job.sessionID, startedAt: job.startedAt,
                    startSeconds: job.offset + turn.start, endSeconds: job.offset + turn.end,
                    text: turn.text, speakerID: turn.speaker, mode: "ambient")
            }
            wordsByTranscript = Dictionary(uniqueKeysWithValues: zip(segments, turns).map { ($0.id, Array(attributed[$1.wordRange])) })
        }
        if segments.isEmpty {
            segments = [Transcript(sessionID: job.sessionID, startedAt: job.startedAt, startSeconds: job.offset,
                endSeconds: job.offset + Double(job.samples.count) / 16000, text: text, speakerID: nil, mode: "ambient")]
        }
        return SpeechOutput(transcripts: segments, text: text, processingSeconds: Date().timeIntervalSince(begin), wordsByTranscript: wordsByTranscript, speechProbability: speechProbability)
    }
}
