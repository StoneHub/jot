import Foundation

/// The on-disk cache FluidAudio fills the first time Jot prepares models.
public enum ModelCache {
    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }

    /// Measured from a completed first download on 2026-09-08 against the FluidAudio revision pinned in project.yml. The speaker pass rows were measured on 2026-09-16 from the same revision: pyannote is Segmentation.mlmodelc, WeSpeaker is the rest of the speaker-diarization folder (Embedding, FBank, PldaRho, and the PLDA and xvector JSON files).
    public static let appleSpeech = ModelDownload(name: "Apple Speech", purpose: "Turns speech into words (built into macOS)", bytes: 0)
    public static let parakeet = ModelDownload(name: "Parakeet v3", purpose: "Turns speech into words", bytes: 483_257_242)
    public static let diarizationAndVAD: [ModelDownload] = [
        ModelDownload(name: "Sortformer", purpose: "Separates who is speaking", bytes: 240_559_364),
        ModelDownload(name: "Silero", purpose: "Detects when speech starts and stops", bytes: 1_063_427),
        ModelDownload(name: "Pyannote segmentation", purpose: "Finds each speaker's turns after a session ends", bytes: 6_006_888),
        ModelDownload(name: "WeSpeaker", purpose: "Tells the voices in a session apart", bytes: 15_770_030)
    ]

    public static func expected(for engine: RecognitionEngineChoice) -> [ModelDownload] {
        switch engine {
        case .apple: [appleSpeech] + diarizationAndVAD
        case .parakeet: [parakeet] + diarizationAndVAD
        }
    }

    public static func expectedBytes(for engine: RecognitionEngineChoice) -> Int64 {
        expected(for: engine).reduce(0) { $0 + $1.bytes }
    }

    public static var expected: [ModelDownload] { expected(for: RecognitionEngineChoice.defaultChoice) }
    public static var expectedBytes: Int64 { expectedBytes(for: RecognitionEngineChoice.defaultChoice) }

    /// Total size of every cached file. Zero when nothing has been downloaded.
    public static func bytesOnDisk(at root: URL? = nil) -> Int64 {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(at: root ?? directory, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    public static func formatted(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = bytes < 1_000_000_000 ? [.useMB] : [.useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
