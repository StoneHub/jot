import AVFoundation
import CoreMedia
import FluidAudio
import Foundation
import JotCore
import Speech

/// Resolves runtime availability and constructs the configured `RecognitionEngine`.
public enum SpeechEngineCatalog {
    /// True when the running macOS version and hardware support `Speech.SpeechTranscriber`.
    public static var isAppleSpeechAvailable: Bool {
        if #available(macOS 26, *) {
            return AppleSpeechEngine.isAvailable
        }
        return false
    }

    public static func resolvedChoice(for settings: JotSettings) -> RecognitionEngineChoice {
        settings.recognitionEngineChoice.resolved(appleSpeechAvailable: isAppleSpeechAvailable)
    }

    public static func makeEngine(for choice: RecognitionEngineChoice) throws -> any RecognitionEngine {
        switch choice {
        case .parakeet:
            return ParakeetEngine()
        case .apple:
            if #available(macOS 26, *) {
                return AppleSpeechEngine()
            }
            throw JotError.message("Apple Speech requires macOS 26 or later. Switch the speech engine to Parakeet v3 in Models & updates.")
        }
    }
}

/// Pure timed-run splitter shared by `AppleSpeechEngine` and its unit tests without requiring macOS 26 at call sites.
enum SpeechTimingRuns {
    struct Run: Sendable, Equatable {
        let text: String
        let start: Double
        let end: Double
    }

    /// Converts attributed speech runs into single-word `WordTiming` values, adding `offset` (seconds on the session
    /// clock). Multi-word formatted runs (such as compound entities) are split on whitespace and distributed
    /// proportionally across the run's time range.
    static func wordTimings(from runs: [Run], offset: Double = 0) -> [WordTiming] {
        var timings: [WordTiming] = []
        timings.reserveCapacity(runs.count)
        for run in runs {
            let trimmed = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, run.start.isFinite, run.end.isFinite else { continue }
            let start = offset + max(0, run.start)
            let end = offset + max(max(0, run.start), run.end)
            let pieces = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            guard pieces.count > 1 else {
                timings.append(WordTiming(word: trimmed, startTime: start, endTime: end))
                continue
            }
            let totalWeight = Double(pieces.reduce(0) { $0 + max(1, $1.count) })
            let duration = end - start
            var cursor = start
            for (index, piece) in pieces.enumerated() {
                let pieceEnd: Double
                if index == pieces.count - 1 {
                    pieceEnd = end
                } else {
                    let fraction = Double(max(1, piece.count)) / totalWeight
                    pieceEnd = min(end, cursor + duration * fraction)
                }
                timings.append(WordTiming(word: piece, startTime: cursor, endTime: pieceEnd))
                cursor = pieceEnd
            }
        }
        return timings
    }
}

@available(macOS 26, *)
private actor SpeechResultCollector {
    private var runs: [SpeechTimingRuns.Run] = []

    func append(_ batch: [SpeechTimingRuns.Run]) {
        runs.append(contentsOf: batch)
    }

    func drain() -> [SpeechTimingRuns.Run] {
        guard !runs.isEmpty else { return [] }
        let taken = runs
        runs.removeAll(keepingCapacity: true)
        return taken
    }
}

@available(macOS 26, *)
private final class ActiveSpeechStream {
    let originOffset: Double
    let volatile: Bool
    var fedSamples: Int = 0
    let analyzer: SpeechAnalyzer
    let continuation: AsyncStream<AnalyzerInput>.Continuation
    let collector: SpeechResultCollector
    let readTask: Task<Void, Error>

    var expectedOffset: Double {
        originOffset + AudioClock.seconds(samples: fedSamples)
    }

    init(
        originOffset: Double,
        volatile: Bool,
        analyzer: SpeechAnalyzer,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        collector: SpeechResultCollector,
        readTask: Task<Void, Error>
    ) {
        self.originOffset = originOffset
        self.volatile = volatile
        self.analyzer = analyzer
        self.continuation = continuation
        self.collector = collector
        self.readTask = readTask
    }
}

/// macOS 26+ on-device `Speech.SpeechTranscriber` backend. Reuses OS-managed speech assets (zero app-managed
/// STT storage) and streams continuous utterances through a single `SpeechAnalyzer` so cross-chunk acoustic and
/// language context stays intact while emitting per-word `audioTimeRange` timings on the session clock.
@available(macOS 26, *)
public actor AppleSpeechEngine: StreamingRecognitionEngine {
    public static var isAvailable: Bool { SpeechTranscriber.isAvailable }

    private let requestedLocale: Locale
    private var preparedLocale: Locale?
    private var pcmFormat: AVAudioFormat?
    private var activeStream: ActiveSpeechStream?
    private var liveEmissionHandler: (@MainActor @Sendable (LiveSpeechEmission) -> Void)?

    public init(locale: Locale = .current) {
        self.requestedLocale = locale
    }

    public var hasActiveStream: Bool { activeStream != nil }

    public func setLiveEmissionHandler(_ handler: (@MainActor @Sendable (LiveSpeechEmission) -> Void)?) async {
        liveEmissionHandler = handler
    }

    public func load() async throws {
        guard preparedLocale == nil else { return }
        guard SpeechTranscriber.isAvailable else {
            throw JotError.message("Apple Speech is not available on this Mac.")
        }
        let locale: Locale
        if let matched = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) {
            locale = matched
        } else if let english = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) {
            locale = english
        } else {
            throw JotError.message("Apple Speech does not support the current locale on this Mac.")
        }
        let probe = makeTranscriber(for: locale)
        switch await AssetInventory.status(forModules: [probe]) {
        case .installed:
            break
        case .supported, .downloading:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                try await request.downloadAndInstall()
            }
        case .unsupported:
            throw JotError.message("Apple Speech does not support locale \(locale.identifier(.bcp47)).")
        @unknown default:
            throw JotError.message("Apple Speech asset status could not be determined.")
        }
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe])
            ?? Self.defaultInt16Format
        // Pre-warm and retain system speech models in-process-lifetime so the first dictation/ambient block is fast.
        let analyzer = SpeechAnalyzer(
            modules: [probe],
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        try await analyzer.prepareToAnalyze(in: format)
        await analyzer.cancelAndFinishNow()
        preparedLocale = locale
        pcmFormat = format
    }

    public func unload() async {
        await resetStream()
        preparedLocale = nil
        pcmFormat = nil
        await SpeechModels.endRetention()
    }

    public func resetStream() async {
        guard let active = activeStream else { return }
        activeStream = nil
        active.continuation.finish()
        active.readTask.cancel()
        await active.analyzer.cancelAndFinishNow()
        _ = try? await active.readTask.value
        if active.volatile, let handler = liveEmissionHandler {
            await handler(.reset)
        }
    }

    public func stream(samples: [Float], sessionOffset: Double, isFinal: Bool) async throws -> [WordTiming] {
        try await stream(samples: samples, sessionOffset: sessionOffset, isFinal: isFinal, volatile: false)
    }

    public func stream(samples: [Float], sessionOffset: Double, isFinal: Bool, volatile: Bool) async throws -> [WordTiming] {
        guard let locale = preparedLocale, let format = pcmFormat else {
            throw JotError.message("Prepare models before listening.")
        }
        var prefixWords: [WordTiming] = []
        if let existing = activeStream,
           abs(sessionOffset - existing.expectedOffset) > 0.02 || existing.volatile != volatile {
            // Audio jumped past the open stream or switched between ambient and live-volatile mode: flush before reopening.
            prefixWords = try await finishActiveStream(existing)
        }
        if activeStream == nil {
            guard !samples.isEmpty else { return prefixWords }
            activeStream = try await openStream(originOffset: sessionOffset, locale: locale, format: format, volatile: volatile)
        }
        guard let active = activeStream else { return prefixWords }
        if !samples.isEmpty {
            let buffer = try Self.makeBuffer(samples: samples, format: format)
            active.continuation.yield(AnalyzerInput(buffer: buffer))
            active.fedSamples += samples.count
        }
        if isFinal {
            let flushed = try await finishActiveStream(active)
            return prefixWords + flushed
        }
        await Task.yield()
        let runs = await active.collector.drain()
        return prefixWords + SpeechTimingRuns.wordTimings(from: runs, offset: active.originOffset)
    }

    public func recognize(_ samples: [Float]) async throws -> [WordTiming] {
        guard let locale = preparedLocale, let format = pcmFormat else {
            throw JotError.message("Prepare models before listening.")
        }
        guard !samples.isEmpty else { return [] }
        let stream = try await openStream(originOffset: 0, locale: locale, format: format, volatile: false)
        let buffer = try Self.makeBuffer(samples: samples, format: format)
        stream.continuation.yield(AnalyzerInput(buffer: buffer))
        stream.fedSamples += samples.count
        return try await finishStream(stream)
    }

    private func openStream(originOffset: Double, locale: Locale, format: AVAudioFormat, volatile: Bool) async throws -> ActiveSpeechStream {
        let transcriber = makeTranscriber(for: locale, volatile: volatile)
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        try await analyzer.prepareToAnalyze(in: format)
        let collector = SpeechResultCollector()
        let handler = volatile ? liveEmissionHandler : nil
        if let handler {
            await handler(.reset)
        }
        let readTask = Task {
            for try await result in transcriber.results {
                let fallbackStart = result.range.start.seconds
                let fallbackEnd = result.range.end.seconds
                let sessionStart = originOffset + (fallbackStart.isFinite ? max(0, fallbackStart) : 0)
                let sessionEnd = fallbackEnd.isFinite ? originOffset + max(0, fallbackEnd) : originOffset + 0.01
                if result.isFinal {
                    var batch: [SpeechTimingRuns.Run] = []
                    for run in result.text.runs {
                        let text = String(result.text[run.range].characters)
                        let timeRange = run.audioTimeRange
                        let start = timeRange?.start.seconds ?? fallbackStart
                        let end = timeRange?.end.seconds ?? fallbackEnd
                        batch.append(SpeechTimingRuns.Run(text: text, start: start, end: end))
                    }
                    await collector.append(batch)
                    if let handler {
                        let finalText = String(result.text.characters)
                        await handler(.final(text: finalText, sessionStart: sessionStart, sessionEnd: sessionEnd))
                    }
                } else if let handler, fallbackEnd.isFinite {
                    let volatileText = String(result.text.characters)
                    await handler(.volatile(text: volatileText, sessionStart: sessionStart, sessionEnd: sessionEnd))
                }
            }
        }
        let (inputSequence, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        do {
            try await analyzer.start(inputSequence: inputSequence)
        } catch {
            continuation.finish()
            readTask.cancel()
            await analyzer.cancelAndFinishNow()
            _ = try? await readTask.value
            throw error
        }
        return ActiveSpeechStream(
            originOffset: originOffset,
            volatile: volatile,
            analyzer: analyzer,
            continuation: continuation,
            collector: collector,
            readTask: readTask
        )
    }

    private func finishActiveStream(_ active: ActiveSpeechStream) async throws -> [WordTiming] {
        if activeStream === active { activeStream = nil }
        return try await finishStream(active)
    }

    private func finishStream(_ stream: ActiveSpeechStream) async throws -> [WordTiming] {
        stream.continuation.finish()
        do {
            try await stream.analyzer.finalizeAndFinishThroughEndOfInput()
            try await stream.readTask.value
            let runs = await stream.collector.drain()
            return SpeechTimingRuns.wordTimings(from: runs, offset: stream.originOffset)
        } catch {
            stream.readTask.cancel()
            await stream.analyzer.cancelAndFinishNow()
            _ = try? await stream.readTask.value
            throw error
        }
    }

    private func makeTranscriber(for locale: Locale, volatile: Bool = false) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: volatile ? [.volatileResults, .fastResults] : [],
            attributeOptions: [.audioTimeRange]
        )
    }

    private static var defaultInt16Format: AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioClock.sampleRate), channels: 1, interleaved: false)!
    }

    static func makeBuffer(samples: [Float], format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let frameCount = AVAudioFrameCount(samples.count)
        if format.commonFormat == .pcmFormatInt16,
           format.sampleRate == Double(AudioClock.sampleRate),
           format.channelCount == 1,
           !format.isInterleaved {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
                  let destination = buffer.int16ChannelData?[0] else {
                throw JotError.message("Could not allocate speech audio buffer.")
            }
            buffer.frameLength = frameCount
            for index in 0..<samples.count {
                let clamped = max(-1.0 as Float, min(1.0 as Float, samples[index]))
                destination[index] = Int16((clamped * 32767.0).rounded())
            }
            return buffer
        }
        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(AudioClock.sampleRate),
            channels: 1,
            interleaved: false
        ),
              let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount),
              let sourceChannel = sourceBuffer.floatChannelData?[0] else {
            throw JotError.message("Could not allocate source speech audio buffer.")
        }
        sourceBuffer.frameLength = frameCount
        samples.withUnsafeBufferPointer { pointer in
            guard let base = pointer.baseAddress else { return }
            sourceChannel.update(from: base, count: samples.count)
        }
        if sourceFormat.commonFormat == format.commonFormat,
           sourceFormat.sampleRate == format.sampleRate,
           sourceFormat.channelCount == format.channelCount,
           sourceFormat.isInterleaved == format.isInterleaved {
            return sourceBuffer
        }
        guard let converter = AVAudioConverter(from: sourceFormat, to: format) else {
            throw JotError.message("Could not convert audio for Apple Speech.")
        }
        let outputCapacity = AVAudioFrameCount(ceil(Double(samples.count) * format.sampleRate / sourceFormat.sampleRate) + 32)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: outputCapacity) else {
            throw JotError.message("Could not allocate converted speech audio buffer.")
        }
        var supplied = false
        var conversionError: NSError?
        converter.convert(to: outputBuffer, error: &conversionError) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return sourceBuffer
        }
        if let conversionError { throw conversionError }
        return outputBuffer
    }
}
