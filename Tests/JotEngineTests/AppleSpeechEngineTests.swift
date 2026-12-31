import AVFoundation
import FluidAudio
import JotCore
import XCTest
@testable import JotEngine

final class AppleSpeechEngineTests: XCTestCase {
    func testWordTimingsTrimLeadingSpacesAndPreservePerWordRanges() {
        let runs: [SpeechTimingRuns.Run] = [
            .init(text: "I", start: 0.0, end: 0.30),
            .init(text: " don't", start: 0.30, end: 0.54),
            .init(text: " 25%", start: 0.66, end: 1.44),
            .init(text: "   ", start: 1.44, end: 1.50),
            .init(text: " Wait,", start: 1.50, end: 1.90)
        ]
        let timings = SpeechTimingRuns.wordTimings(from: runs)
        XCTAssertEqual(timings.map(\.word), ["I", "don't", "25%", "Wait,"])
        XCTAssertEqual(timings[0].startTime, 0.0, accuracy: 1e-6)
        XCTAssertEqual(timings[0].endTime, 0.30, accuracy: 1e-6)
        XCTAssertEqual(timings[1].startTime, 0.30, accuracy: 1e-6)
        XCTAssertEqual(timings[1].endTime, 0.54, accuracy: 1e-6)
        XCTAssertEqual(timings[3].startTime, 1.50, accuracy: 1e-6)
        XCTAssertEqual(timings[3].endTime, 1.90, accuracy: 1e-6)
    }

    func testMultiWordFormattedRunSplitsProportionallyAcrossTimeRange() {
        let runs: [SpeechTimingRuns.Run] = [
            .init(text: " New York", start: 1.0, end: 2.4)
        ]
        let timings = SpeechTimingRuns.wordTimings(from: runs)
        XCTAssertEqual(timings.map(\.word), ["New", "York"])
        XCTAssertEqual(timings[0].startTime, 1.0, accuracy: 1e-6)
        XCTAssertEqual(timings[0].endTime, 1.6, accuracy: 1e-6)
        XCTAssertEqual(timings[1].startTime, 1.6, accuracy: 1e-6)
        XCTAssertEqual(timings[1].endTime, 2.4, accuracy: 1e-6)
    }

    func testInvalidAndInvertedRunTimesAreSanitized() {
        let runs: [SpeechTimingRuns.Run] = [
            .init(text: "bad", start: .nan, end: 1.0),
            .init(text: "inf", start: 0.0, end: .infinity),
            .init(text: "clamped", start: -0.2, end: 0.4),
            .init(text: "inverted", start: 2.0, end: 1.5)
        ]
        let timings = SpeechTimingRuns.wordTimings(from: runs)
        XCTAssertEqual(timings.map(\.word), ["clamped", "inverted"])
        XCTAssertEqual(timings[0].startTime, 0.0, accuracy: 1e-6)
        XCTAssertEqual(timings[0].endTime, 0.4, accuracy: 1e-6)
        XCTAssertEqual(timings[1].startTime, 2.0, accuracy: 1e-6)
        XCTAssertEqual(timings[1].endTime, 2.0, accuracy: 1e-6)
    }

    func testInt16BufferConversionClampsSamplesToPCM16Range() throws {
        guard #available(macOS 26, *) else { return }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioClock.sampleRate), channels: 1, interleaved: false)!
        let samples: [Float] = [-1.5, -1.0, 0.0, 0.5, 1.0, 1.5]
        let buffer = try AppleSpeechEngine.makeBuffer(samples: samples, format: format)
        XCTAssertEqual(Int(buffer.frameLength), samples.count)
        let data = try XCTUnwrap(buffer.int16ChannelData?[0])
        XCTAssertEqual(data[0], -32767)
        XCTAssertEqual(data[1], -32767)
        XCTAssertEqual(data[2], 0)
        XCTAssertEqual(data[3], 16384)
        XCTAssertEqual(data[4], 32767)
        XCTAssertEqual(data[5], 32767)
    }

    func testCommitWindowDeduplicatesPunctuatedAppleSpeechRunsAcrossBoundary() {
        var window = RecognitionCommitWindow(contextSeconds: 2, sampleRate: 16_000)
        let first = window.plan(sessionID: "s1", offset: 0, newSamples: [Float](repeating: 0, count: 48_000), isFinal: false)
        let firstDecoded = SpeechTimingRuns.wordTimings(from: [
            .init(text: "Wait,", start: 0.2, end: 0.6),
            .init(text: " really?", start: 0.7, end: 1.2),
            .init(text: " Yeah,", start: 1.4, end: 1.9)
        ])
        let firstCommitted = window.newWords(from: firstDecoded, for: first)
        XCTAssertEqual(firstCommitted.map(\.word), ["Wait,", "really?"])
        window.commit(first, words: firstCommitted)

        let second = window.plan(sessionID: "s1", offset: 3.0, newSamples: [Float](repeating: 0, count: 32_000), isFinal: true)
        let secondDecoded = SpeechTimingRuns.wordTimings(from: [
            .init(text: "really", start: 0.75, end: 1.25),
            .init(text: " Yeah,", start: 1.42, end: 1.92),
            .init(text: " fast.", start: 3.20, end: 3.70)
        ])
        let secondCommitted = window.newWords(from: secondDecoded, for: second)
        XCTAssertEqual(secondCommitted.map(\.word), ["Yeah,", "fast."])
    }

    func testStreamingPipelineRetainsSpeakerProbabilitiesAcrossMultiChunkStreamAndFlushesOnQuiet() async throws {
        actor MockStreamingEngine: StreamingRecognitionEngine {
            private(set) var hasActiveStream = false
            private(set) var calls: [(count: Int, offset: Double, isFinal: Bool)] = []
            private(set) var resets = 0
            private var bufferedWords: [WordTiming] = []

            func load() async throws {}
            func unload() async { await resetStream() }
            func recognize(_ samples: [Float]) async throws -> [WordTiming] { [] }
            func resetStream() async {
                hasActiveStream = false
                bufferedWords.removeAll()
                resets += 1
            }

            func stream(samples: [Float], sessionOffset: Double, isFinal: Bool) async throws -> [WordTiming] {
                calls.append((samples.count, sessionOffset, isFinal))
                if !hasActiveStream, !samples.isEmpty {
                    hasActiveStream = true
                }
                if sessionOffset < 1.0 {
                    // Hold words back until final flush to verify speaker-probability retention beyond 4.5 s.
                    bufferedWords.append(contentsOf: [
                        WordTiming(word: "Early", startTime: 0.2, endTime: 0.6),
                        WordTiming(word: "phrase", startTime: 0.7, endTime: 1.8)
                    ])
                }
                if isFinal {
                    hasActiveStream = false
                    let flushed = bufferedWords
                    bufferedWords.removeAll()
                    return flushed
                }
                return []
            }
        }

        let engine = MockStreamingEngine()
        let settings = JotSettings(defaults: UserDefaults(suiteName: "AppleSpeechEngineTests.\(UUID().uuidString)")!)
        let loud = [Float](repeating: 0.2, count: AudioClock.samples(seconds: 3))
        let quiet = [Float](repeating: 0, count: AudioClock.samples(seconds: 3))
        let pipeline = SpeechPipeline(
            settings: settings,
            engine: engine,
            detectSpeech: { samples in
                // Loud chunks have speech; zero chunks do not.
                let prob: Float = samples.first.map { abs($0) > 0.01 } == true ? 0.9 : 0.0
                return [Float](repeating: prob, count: max(1, samples.count / 4096))
            },
            diarize: { samples in
                let frames = max(1, samples.count / 1280) // 0.08 s per frame
                return (0..<frames).map { (frame: $0, probabilities: [0.95, 0.02, 0.02, 0.01]) }
            }
        )
        let startedAt = Date()
        // Chunk 0 (0..3 s): speech opens stream; words remain unfinalized.
        let out0 = try await pipeline.infer(AudioJob(sessionID: "s1", startedAt: startedAt, offset: 0, samples: loud, ticket: UUID(), isFinal: false))
        XCTAssertTrue(out0.transcripts.isEmpty)
        let activeAfter0 = await engine.hasActiveStream
        XCTAssertTrue(activeAfter0)
        // Chunk 1 (3..6 s): continuous speech keeps stream open.
        let out1 = try await pipeline.infer(AudioJob(sessionID: "s1", startedAt: startedAt, offset: 3, samples: loud, ticket: UUID(), isFinal: false))
        XCTAssertTrue(out1.transcripts.isEmpty)
        // Chunk 2 (6..9 s): quiet chunk closes & flushes the open stream, preserving speaker attribution for 0.2..1.8 s (> 4.5 s ago!).
        let out2 = try await pipeline.infer(AudioJob(sessionID: "s1", startedAt: startedAt, offset: 6, samples: quiet, ticket: UUID(), isFinal: false))
        XCTAssertEqual(out2.text, "Early phrase")
        XCTAssertEqual(out2.transcripts.count, 1)
        XCTAssertEqual(out2.transcripts[0].speakerID, "speaker-1")
        XCTAssertEqual(out2.transcripts[0].startSeconds, 0.2, accuracy: 1e-6)
        XCTAssertEqual(out2.transcripts[0].endSeconds, 1.8, accuracy: 1e-6)
        let activeAfter2 = await engine.hasActiveStream
        XCTAssertFalse(activeAfter2)
        // Chunk 3 (9..12 s): quiet chunk with no active stream skips the engine completely.
        let out3 = try await pipeline.infer(AudioJob(sessionID: "s1", startedAt: startedAt, offset: 9, samples: quiet, ticket: UUID(), isFinal: false))
        XCTAssertTrue(out3.transcripts.isEmpty)
        let callCount = await engine.calls.count
        XCTAssertEqual(callCount, 3)
    }

    func testLiveDictationKeepsStreamOpenAcrossBriefSilenceAndEnablesVolatile() async throws {
        actor LiveStubEngine: StreamingRecognitionEngine {
            private(set) var hasActiveStream = false
            private(set) var calls: [(offset: Double, sampleCount: Int, isFinal: Bool, volatile: Bool)] = []

            func load() async throws {}
            func unload() async { await resetStream() }
            func recognize(_ samples: [Float]) async throws -> [WordTiming] { [] }
            func resetStream() async { hasActiveStream = false }
            func stream(samples: [Float], sessionOffset: Double, isFinal: Bool) async throws -> [WordTiming] { [] }
            func stream(samples: [Float], sessionOffset: Double, isFinal: Bool, volatile: Bool) async throws -> [WordTiming] {
                calls.append((sessionOffset, samples.count, isFinal, volatile))
                if !hasActiveStream, !samples.isEmpty { hasActiveStream = true }
                if isFinal { hasActiveStream = false }
                return []
            }
        }

        let engine = LiveStubEngine()
        let settings = JotSettings(defaults: UserDefaults(suiteName: "AppleSpeechEngineTests.\(UUID().uuidString)")!)
        let loudSlice = [Float](repeating: 0.2, count: AudioClock.samples(seconds: 0.2))
        let quietSlice = [Float](repeating: 0, count: AudioClock.samples(seconds: 0.2))
        let leadingQuietPrefix = [Float](repeating: 0, count: AudioClock.samples(seconds: 1.2))
        let pipeline = SpeechPipeline(
            settings: settings,
            engine: engine,
            detectSpeech: { samples in
                let prob: Float = samples.first.map { abs($0) > 0.01 } == true ? 0.9 : 0.0
                return [Float](repeating: prob, count: max(1, samples.count / 1024))
            }
        )
        let startedAt = Date()
        // Real timeline shape: quiet audio accumulates before onset and flushes with isFinal: true on first loud drain.
        // Only its trailing 250 ms should be kept as pre-roll and prepended when speech opens the stream (R2-F2).
        _ = try await pipeline.infer(AudioJob(sessionID: "live1", startedAt: startedAt, offset: 0.0, samples: leadingQuietPrefix, ticket: UUID(), isFinal: true, keepsFillers: true, isLiveDictation: true))
        let activeBeforeSpeech = await engine.hasActiveStream
        XCTAssertFalse(activeBeforeSpeech)
        _ = try await pipeline.infer(AudioJob(sessionID: "live1", startedAt: startedAt, offset: 1.2, samples: loudSlice, ticket: UUID(), isFinal: false, keepsFillers: true, isLiveDictation: true))
        // A brief 200 ms breath must NOT close the live stream before explicit pause (`isFinal: true`).
        _ = try await pipeline.infer(AudioJob(sessionID: "live1", startedAt: startedAt, offset: 1.4, samples: quietSlice, ticket: UUID(), isFinal: false, keepsFillers: true, isLiveDictation: true))
        let stillActive = await engine.hasActiveStream
        XCTAssertTrue(stillActive, "Brief inter-word breath must not finalize an open live-tap stream")
        // Explicit silence pause (`isFinal: true`) closes the stream cleanly.
        _ = try await pipeline.infer(AudioJob(sessionID: "live1", startedAt: startedAt, offset: 1.6, samples: quietSlice, ticket: UUID(), isFinal: true, keepsFillers: true, isLiveDictation: true))
        let afterFinal = await engine.hasActiveStream
        XCTAssertFalse(afterFinal)
        let calls = await engine.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls[0].offset, 0.95, accuracy: 1e-6, "Trailing 250 ms pre-roll must be prepended at offset 0.95")
        XCTAssertEqual(calls[0].sampleCount, AudioClock.samples(seconds: 0.25) + loudSlice.count)
        XCTAssertTrue(calls.allSatisfy(\.volatile), "Live-tap dictation slices must request volatile fast results")
        XCTAssertEqual(calls.map(\.isFinal), [false, false, true])
    }

    func testLiveDictationSkipsPostOnsetVADAndSortformerAndKeepsAmbientFramesAligned() async throws {
        actor LiveTrackingEngine: StreamingRecognitionEngine {
            private(set) var hasActiveStream = false

            func load() async throws {}
            func unload() async { await resetStream() }
            func recognize(_ samples: [Float]) async throws -> [WordTiming] { [] }
            func resetStream() async { hasActiveStream = false }
            func stream(samples: [Float], sessionOffset: Double, isFinal: Bool) async throws -> [WordTiming] { [] }
            func stream(samples: [Float], sessionOffset: Double, isFinal: Bool, volatile: Bool) async throws -> [WordTiming] {
                if !hasActiveStream, !samples.isEmpty { hasActiveStream = true }
                if isFinal {
                    hasActiveStream = false
                    let word = WordTiming(word: volatile ? "dictated" : "ambient", startTime: sessionOffset + 0.1, endTime: sessionOffset + 0.9)
                    return [word]
                }
                return []
            }
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var vadCalls = 0
            var diarizeCalls = 0
            func incVAD() { lock.withLock { vadCalls += 1 } }
            func incDiarize() { lock.withLock { diarizeCalls += 1 } }
        }

        let counter = Counter()
        let engine = LiveTrackingEngine()
        let settings = JotSettings(defaults: UserDefaults(suiteName: "AppleSpeechEngineTests.\(UUID().uuidString)")!)
        let loudSlice = [Float](repeating: 0.2, count: AudioClock.samples(seconds: 0.2))
        let ambientChunk = [Float](repeating: 0.2, count: AudioClock.samples(seconds: 1.0))
        let pipeline = SpeechPipeline(
            settings: settings,
            engine: engine,
            detectSpeech: { samples in
                counter.incVAD()
                return [Float](repeating: 0.9, count: max(1, samples.count / 1024))
            },
            diarize: { samples in
                counter.incDiarize()
                // After 6 s of held live-tap audio, SpeakerModelFeed skips > 1 s (13+ frames) and releases
                // ~5 s (~62 model frames) ahead of the 1 s ambient chunk (~12 model frames). Emit speaker-1
                // for the earlier released live-tap audio and speaker-2 for the trailing ambient frames so
                // misaligned session frames would pick the wrong speaker.
                let frames = max(1, samples.count / 1280)
                let ambientStartModelFrame = max(0, frames - 13)
                return (0..<frames).map { frame in
                    let probs: [Float] = frame >= ambientStartModelFrame ? [0.02, 0.95, 0.02, 0.01] : [0.95, 0.02, 0.02, 0.01]
                    return (frame: frame, probabilities: probs)
                }
            }
        )
        let startedAt = Date()
        // Slice 0 (onset): stream is not active yet -> VAD runs once, Sortformer skipped.
        _ = try await pipeline.infer(AudioJob(sessionID: "s1", startedAt: startedAt, offset: 0.0, samples: loudSlice, ticket: UUID(), isFinal: false, keepsFillers: true, isLiveDictation: true))
        XCTAssertEqual(counter.vadCalls, 1)
        XCTAssertEqual(counter.diarizeCalls, 0)

        // Slices 1..28 (5.6 s mid-stream, exceeding SpeakerModelFeed's 5 s holdSeconds so frame skipping triggers):
        // stream is active -> both VAD and Sortformer skipped.
        for index in 1...28 {
            _ = try await pipeline.infer(AudioJob(sessionID: "s1", startedAt: startedAt, offset: Double(index) * 0.2, samples: loudSlice, ticket: UUID(), isFinal: false, keepsFillers: true, isLiveDictation: true))
        }
        // Slice 29 (5.8..6.0 s, final): VAD and Sortformer stay skipped; word timings are preserved with empty
        // probabilities so the end-of-session speaker pass / RowRelabel can still attribute live-tap rows.
        let liveOut = try await pipeline.infer(AudioJob(sessionID: "s1", startedAt: startedAt, offset: 5.8, samples: loudSlice, ticket: UUID(), isFinal: true, keepsFillers: true, isLiveDictation: true))
        XCTAssertEqual(counter.vadCalls, 1, "Post-onset 200 ms live-tap slices must bypass Silero VAD")
        XCTAssertEqual(counter.diarizeCalls, 0, "Live-tap slices must bypass Sortformer diarization")
        XCTAssertEqual(liveOut.transcripts.count, 1)
        XCTAssertNil(liveOut.transcripts[0].speakerID)
        let liveWords = try XCTUnwrap(liveOut.wordsByTranscript[liveOut.transcripts[0].id])
        XCTAssertEqual(liveWords.map(\.text), ["dictated"])
        XCTAssertTrue(liveWords.allSatisfy { $0.probabilities.isEmpty }, "Live-tap word timings keep empty probabilities until speaker pass")

        // Subsequent ambient chunk at 6.0..7.0 s still runs VAD + Sortformer with shifted session frames aligned to speaker-2.
        let ambientOut = try await pipeline.infer(AudioJob(sessionID: "s1", startedAt: startedAt, offset: 6.0, samples: ambientChunk, ticket: UUID(), isFinal: true, keepsFillers: false, isLiveDictation: false))
        XCTAssertEqual(counter.vadCalls, 2)
        XCTAssertEqual(counter.diarizeCalls, 1)
        XCTAssertEqual(ambientOut.transcripts.count, 1)
        XCTAssertEqual(ambientOut.transcripts[0].speakerID, "speaker-2")
        XCTAssertFalse(ambientOut.wordsByTranscript.isEmpty)
    }
}
