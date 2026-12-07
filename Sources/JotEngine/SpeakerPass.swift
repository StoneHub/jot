import CoreML
import FluidAudio
import Foundation
import JotCore

/// The offline speaker pass: pyannote segmentation, WeSpeaker embeddings, and VBx clustering over a whole session. Its own actor, so a pass over a two-hour file never holds up live inference.
public actor SpeakerPass {
    private var manager: PreparedSpeakerModels?

    public init() {}

    /// Makes sure the models are on disk, so a pass after the network goes away still runs. Loading waits for the first pass,
    /// which releases them when it finishes: a listening day without a session end never holds the speaker models in memory.
    func ensureDownloaded() async throws {
        let directory = OfflineDiarizerModels.defaultModelsDirectory()
        let repo = directory.appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)
        let missing = ModelNames.OfflineDiarizer.requiredModels.contains {
            !FileManager.default.fileExists(atPath: repo.appendingPathComponent($0).path)
        }
        guard missing else { return }
        try await ModelHub.download(.diarizer, to: directory, variant: "offline")
    }

    public func unload() { manager = nil }

    /// Reads an encrypted session file from disk and deletes it whatever happens. A silent session is a result with no speakers, not an error.
    public func run(url: URL, key: AudioEncryptionKey) async throws -> SpeakerPassResult {
        defer { try? FileManager.default.removeItem(at: url) }
        return try await run(source: try EncryptedFloat32Source(url: url, key: key))
    }

    /// Runs the pass directly over samples already held in memory without writing a temporary file.
    public func run(samples: [Float]) async throws -> SpeakerPassResult {
        try await run(source: ArrayFloat32Source(samples: samples))
    }

    private func run(source: any AudioSampleSource) async throws -> SpeakerPassResult {
        // Nothing keeps the models loaded between passes: each pass loads them and lets go of them when done.
        let loadedForThisPass = manager == nil
        let manager = try await loadedManager()
        defer { if loadedForThisPass, self.manager === manager { self.manager = nil } }
        let durationSeconds = AudioClock.seconds(samples: source.sampleCount)
        let began = Date()
        do {
            let result = try await manager.value.process(audioSource: source, audioLoadingSeconds: 0)
            var speakers = result.speakerDatabase ?? [:]
            for segment in result.segments where speakers[segment.speakerId] == nil { speakers[segment.speakerId] = segment.embedding }
            return SpeakerPassResult(segments: result.segments.map { ($0.speakerId, Double($0.startTimeSeconds), Double($0.endTimeSeconds)) },
                speakers: speakers, durationSeconds: durationSeconds, processingSeconds: Date().timeIntervalSince(began))
        } catch OfflineDiarizationError.noSpeechDetected {
            return SpeakerPassResult(segments: [], speakers: [:], durationSeconds: durationSeconds, processingSeconds: Date().timeIntervalSince(began))
        }
    }

    private func loadedManager() async throws -> PreparedSpeakerModels {
        if let manager { return manager }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let loaded = OfflineDiarizerManager()
        try await loaded.prepareModels(configuration: configuration)
        let prepared = PreparedSpeakerModels(manager: loaded)
        manager = prepared
        return prepared
    }
}
