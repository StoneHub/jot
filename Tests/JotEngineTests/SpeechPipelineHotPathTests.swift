import AVFoundation
import FluidAudio
import Foundation
import JotCore
import os
import XCTest
@testable import JotEngine

final class SpeechPipelineHotPathTests: XCTestCase {
    private final class MockRecognitionEngine: RecognitionEngine, @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: State())

        private struct State {
            var recognizedSampleCounts: [Int] = []
            var responses: [[WordTiming]] = []
        }

        init(responses: [[WordTiming]] = []) {
            lock.withLock { $0.responses = responses }
        }

        var recognizedSampleCounts: [Int] {
            lock.withLock { $0.recognizedSampleCounts }
        }

        func load() async throws {}
        func unload() async {}

        func recognize(_ samples: [Float]) async throws -> [WordTiming] {
            lock.withLock { state in
                state.recognizedSampleCounts.append(samples.count)
                if !state.responses.isEmpty {
                    return state.responses.removeFirst()
                }
                return []
            }
        }
    }

    private final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
        private var values: [String: Any] = [:]
        private let lock = NSLock()
        init() { super.init(suiteName: nil)! }
        override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
        override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
        override func removeObject(forKey key: String) { _ = lock.withLock { values.removeValue(forKey: key) } }
    }

    private func makeSettings() -> JotSettings {
        JotSettings(defaults: InMemoryDefaults())
    }

    func testReusablePCMConverterReusesBufferAndGrowsOnlyWhenNeeded() throws {
        let sourceFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let targetFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioClock.sampleRate), channels: 1, interleaved: false)
        )
        let resampler = try XCTUnwrap(ReusablePCMConverter(from: sourceFormat, to: targetFormat, initialInputFrames: 4096))
        let initialIdentity = resampler.outputBufferIdentity
        let initialCapacity = resampler.outputBufferCapacity

        func makeToneBuffer(frames: AVAudioFrameCount, amplitude: Float = 0.5) throws -> AVAudioPCMBuffer {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frames))
            buffer.frameLength = frames
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            for i in 0..<Int(frames) {
                channel[i] = amplitude * sin(Float(2.0 * Double.pi * 440.0 * Double(i) / 48_000.0))
            }
            return buffer
        }

        // Five standard 4096-frame callbacks must reuse the exact same AVAudioPCMBuffer allocation.
        for _ in 0..<5 {
            let input = try makeToneBuffer(frames: 4096)
            let output = try XCTUnwrap(resampler.convert(input))
            XCTAssertEqual(resampler.outputBufferIdentity, initialIdentity)
            XCTAssertEqual(resampler.outputBufferCapacity, initialCapacity)
            XCTAssertGreaterThan(output.count, 1_300)
            XCTAssertLessThanOrEqual(output.count, 1_400)
            let rms = AudioSampleQueue.rms(of: Array(output))
            XCTAssertEqual(rms, 0.5 / sqrt(2.0), accuracy: 0.03)
        }

        // An unexpectedly larger input buffer grows the reusable buffer once; subsequent standard callbacks reuse it.
        let largeInput = try makeToneBuffer(frames: 8192)
        let largeOutput = try XCTUnwrap(resampler.convert(largeInput))
        let grownIdentity = resampler.outputBufferIdentity
        XCTAssertNotEqual(grownIdentity, initialIdentity)
        XCTAssertGreaterThan(resampler.outputBufferCapacity, initialCapacity)
        XCTAssertGreaterThan(largeOutput.count, 2_600)

        let nextStandard = try makeToneBuffer(frames: 4096)
        _ = try XCTUnwrap(resampler.convert(nextStandard))
        XCTAssertEqual(resampler.outputBufferIdentity, grownIdentity)
    }

    func testAudioSampleQueueDoubleBufferHandoffOverflowAndRMSAccuracy() {
        // RMS accuracy against Double-precision reference
        XCTAssertEqual(AudioSampleQueue.rms(of: []), 0)
        XCTAssertEqual(AudioSampleQueue.rms(of: [Float](repeating: 0.25, count: 1000)), 0.25, accuracy: 1e-6)
        let mixed: [Float] = [-0.8, 0.2, 0.5, -0.1, 0.9, -0.4, 0.0, 0.3]
        let expectedRMS = Float((mixed.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(mixed.count)).squareRoot())
        XCTAssertEqual(AudioSampleQueue.rms(of: mixed), expectedRMS, accuracy: 1e-6)

        // Double-buffer handoff preserves order, updates RMS on non-empty drains, retains last RMS on empty drains
        let queue = AudioSampleQueue(queueLimit: 10, initialBufferCapacity: 8)
        let t1 = Date(timeIntervalSince1970: 100)
        mixed.withUnsafeBufferPointer { queue.append($0, at: t1) }
        XCTAssertEqual(queue.bufferedSampleCount, mixed.count)

        let first = queue.drain()
        XCTAssertEqual(first.samples, mixed)
        XCTAssertEqual(first.dropped, 0)
        XCTAssertEqual(first.lastAudio, t1)
        XCTAssertEqual(first.rms, expectedRMS, accuracy: 1e-6)
        XCTAssertEqual(queue.bufferedSampleCount, 0)

        let empty = queue.drain()
        XCTAssertTrue(empty.samples.isEmpty)
        XCTAssertEqual(empty.dropped, 0)
        XCTAssertEqual(empty.rms, expectedRMS, accuracy: 1e-6)

        // Overflow drops oldest samples accurately
        let chunkA: [Float] = [1, 2, 3, 4, 5, 6]
        let chunkB: [Float] = [7, 8, 9, 10, 11, 12]
        chunkA.withUnsafeBufferPointer { queue.append($0) }
        chunkB.withUnsafeBufferPointer { queue.append($0) }
        let overflowed = queue.drain()
        XCTAssertEqual(overflowed.samples, [3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
        XCTAssertEqual(overflowed.dropped, 2)

        // Single append larger than queueLimit keeps only the newest queueLimit samples
        let huge = (0..<15).map(Float.init)
        huge.withUnsafeBufferPointer { queue.append($0) }
        let hugeDrain = queue.drain()
        XCTAssertEqual(hugeDrain.samples, (5..<15).map(Float.init))
        XCTAssertEqual(hugeDrain.dropped, 5)
    }

    func testSpeechPipelineIncrementalVADRunsOnlyOnNewAudioAndPreservesUncommittedTail() async throws {
        let settings = makeSettings()
        let vadCallSampleCounts = OSAllocatedUnfairLock(initialState: [Int]())

        // 3 seconds = 48,000 samples -> 12 Silero chunks of 4096 samples (0.256s each).
        // Job 1 (offset 0..3s): speech only in the uncommitted tail (chunks 10..11 => 2.56s..3.0s).
        var job1Probs = [Float](repeating: 0.01, count: 12)
        job1Probs[10] = 0.92
        job1Probs[11] = 0.88
        // Job 3 (offset 6..9s): audible noise above silenceLevel, VAD says no speech.
        let job3Probs = [Float](repeating: 0.04, count: 12)
        // Job 4 (offset 9..12s): speech only in uncommitted tail (chunk 9 => 11.30s..11.56s).
        var job4Probs = [Float](repeating: 0.01, count: 12)
        job4Probs[9] = 0.85

        let vadScript = OSAllocatedUnfairLock(initialState: [job1Probs, job3Probs, job4Probs])

        // Mock ASR outputs for the 4 jobs where ASR should run:
        // 1. Job 1 (0..3s, commit [0, 1)): hears "tail" at 2.6..2.9s (held in tail, not committed yet)
        // 2. Job 2 (3..6s silent, commit [1, 4)): hears "tail" at 2.6..2.9s (committed!)
        // 3. Job 4 (9..12s, commit [7, 10)): hears "finalword" at 11.3..11.6s (bufferOffset=5 => 6.3..6.6s)
        // 4. Job 5 (12s empty final, commit [10, 12]): hears "finalword" at 11.3..11.6s (bufferOffset=8 => 3.3..3.6s)
        let mockEngine = MockRecognitionEngine(responses: [
            [WordTiming(word: "tail", startTime: 2.6, endTime: 2.9)],
            [WordTiming(word: "tail", startTime: 2.6, endTime: 2.9)],
            [WordTiming(word: "finalword", startTime: 6.3, endTime: 6.6)],
            [WordTiming(word: "finalword", startTime: 3.3, endTime: 3.6)]
        ])

        let pipeline = SpeechPipeline(
            settings: settings,
            engine: mockEngine,
            detectSpeech: { samples in
                vadCallSampleCounts.withLock { $0.append(samples.count) }
                return vadScript.withLock { script in
                    script.isEmpty ? [] : script.removeFirst()
                }
            }
        )

        let startedAt = Date(timeIntervalSince1970: 1_000)
        let audibleBlock = [Float](repeating: 0.05, count: AudioClock.samples(seconds: 3))
        let silentBlock = [Float](repeating: 0, count: AudioClock.samples(seconds: 3))

        // Job 1: 3s audible with speech at tail
        let out1 = try await pipeline.infer(AudioJob(
            sessionID: "s1", startedAt: startedAt, offset: 0, samples: audibleBlock, ticket: UUID(), isFinal: false
        ))
        XCTAssertEqual(out1.text, "")
        XCTAssertEqual(vadCallSampleCounts.withLock { $0 }, [48_000])
        XCTAssertEqual(mockEngine.recognizedSampleCounts, [48_000])

        // Job 2: 3s pure silence -> VAD skipped (0 calls), yet cached tail speech STILL triggers ASR and commits "tail"
        let out2 = try await pipeline.infer(AudioJob(
            sessionID: "s1", startedAt: startedAt, offset: 3, samples: silentBlock, ticket: UUID(), isFinal: false
        ))
        XCTAssertEqual(out2.text, "tail")
        XCTAssertEqual(vadCallSampleCounts.withLock { $0 }, [48_000], "Silent block must not invoke VAD")
        XCTAssertEqual(mockEngine.recognizedSampleCounts, [48_000, 96_000])

        // Job 3: 3s audible noise -> VAD runs ONLY on the 3s new block (48,000 samples, NOT 7s = 112,000),
        // and because prior speech was already committed and pruned, ASR does NOT run.
        let out3 = try await pipeline.infer(AudioJob(
            sessionID: "s1", startedAt: startedAt, offset: 6, samples: audibleBlock, ticket: UUID(), isFinal: false
        ))
        XCTAssertEqual(out3.text, "")
        XCTAssertEqual(vadCallSampleCounts.withLock { $0 }, [48_000, 48_000],
            "Incremental VAD must score only the 3s newly arrived block, never the 7s overlap")
        XCTAssertEqual(mockEngine.recognizedSampleCounts, [48_000, 96_000],
            "Already-committed speech must not re-trigger ASR on later quiet blocks")

        // Job 4: 3s audible with speech at tail (11.3..11.6s) -> VAD runs ONLY on 48,000 samples
        let out4 = try await pipeline.infer(AudioJob(
            sessionID: "s1", startedAt: startedAt, offset: 9, samples: audibleBlock, ticket: UUID(), isFinal: false
        ))
        XCTAssertEqual(out4.text, "")
        XCTAssertEqual(vadCallSampleCounts.withLock { $0 }, [48_000, 48_000, 48_000])
        XCTAssertEqual(mockEngine.recognizedSampleCounts, [48_000, 96_000, 112_000])

        // Job 5: Empty final flush -> 0 VAD calls, yet cached tail speech triggers ASR and commits "finalword"
        let out5 = try await pipeline.infer(AudioJob(
            sessionID: "s1", startedAt: startedAt, offset: 12, samples: [], ticket: UUID(), isFinal: true
        ))
        XCTAssertEqual(out5.text, "finalword")
        XCTAssertEqual(vadCallSampleCounts.withLock { $0 }, [48_000, 48_000, 48_000],
            "Empty final flush must reuse cached tail VAD probabilities without re-running VAD")
        XCTAssertEqual(mockEngine.recognizedSampleCounts, [48_000, 96_000, 112_000, 64_000])
    }

    func testSpeechPipelineRetainsSpeakerProbabilitiesAcross4_5SecondWindow() async throws {
        // Verify retention formula directly: 4.5s behind jobOffset
        XCTAssertEqual(SpeechPipeline.probabilityRetentionSeconds, 4.5)
        XCTAssertEqual(SpeechPipeline.probabilityRetentionStartFrame(jobOffset: 6.0, baseOffset: 0.0), Int(floor(1.5 / 0.08)))
        XCTAssertLessThanOrEqual(SpeechPipeline.probabilityRetentionStartFrame(jobOffset: 6.0, baseOffset: 0.0), Int(2.0 / 0.08))

        let settings = makeSettings()
        let nextModelFrame = OSAllocatedUnfairLock(initialState: 0)
        // Return speaker 0 confident probabilities for every 0.08s frame in each diarized block.
        let mockEngine = MockRecognitionEngine(responses: [
            [],
            [],
            [WordTiming(word: "boundary", startTime: 2.05, endTime: 2.50)] // bufferOffset=2.0 => session 4.05..4.50s
        ])

        let pipeline = SpeechPipeline(
            settings: settings,
            engine: mockEngine,
            detectSpeech: { samples in
                let chunks = max(1, (samples.count + VadManager.chunkSize - 1) / VadManager.chunkSize)
                return [Float](repeating: 0.9, count: chunks)
            },
            diarize: { audio in
                let frameCount = audio.count / 1_280 // 0.08s @ 16 kHz
                let start = nextModelFrame.withLock { current -> Int in
                    let begin = current
                    current += frameCount
                    return begin
                }
                return (0..<frameCount).map { offset in
                    (frame: start + offset, probabilities: [0.95, 0.02, 0.02, 0.01])
                }
            },
            resetDiarizer: {
                nextModelFrame.withLock { $0 = 0 }
            }
        )

        let startedAt = Date(timeIntervalSince1970: 2_000)
        let block = [Float](repeating: 0.05, count: AudioClock.samples(seconds: 3))

        _ = try await pipeline.infer(AudioJob(sessionID: "spk", startedAt: startedAt, offset: 0, samples: block, ticket: UUID(), isFinal: false))
        _ = try await pipeline.infer(AudioJob(sessionID: "spk", startedAt: startedAt, offset: 3, samples: block, ticket: UUID(), isFinal: false))
        let out3 = try await pipeline.infer(AudioJob(sessionID: "spk", startedAt: startedAt, offset: 6, samples: block, ticket: UUID(), isFinal: false))

        let retained = await pipeline.retainedProbabilityFrames
        // At job.offset = 6.0, -4.5s is t = 1.5s (frame 18).
        // Frames at t = 2.0s (frame 25, i.e. -4.0s — pruned under old -2s) MUST be retained.
        XCTAssertNotNil(retained[25], "Speaker probability 4.0s behind job.offset must stay retained under -4.5s window")
        // Frames at t = 3.5s (frame 43, i.e. -2.5s — pruned under old -2s) MUST be retained.
        XCTAssertNotNil(retained[43], "Speaker probability 2.5s behind job.offset must stay retained under -4.5s window")
        // Frames at t = 1.0s (frame 12, i.e. -5.0s — older than -4.5s) MUST be pruned.
        XCTAssertNil(retained[12], "Speaker probability older than 4.5s behind job.offset must be pruned")
        // The word near the left commit boundary was attributed with retained speaker probabilities.
        XCTAssertEqual(out3.text, "boundary")
        XCTAssertEqual(out3.transcripts.first?.speakerID, "speaker-1")
        let transcriptID = try XCTUnwrap(out3.transcripts.first?.id)
        XCTAssertEqual(out3.wordsByTranscript[transcriptID]?.first?.probabilities, [0.95, 0.02, 0.02, 0.01])
    }
}
