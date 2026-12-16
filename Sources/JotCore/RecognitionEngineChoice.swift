import Foundation

/// Which local speech-to-text backend turns audio into timed words.
/// macOS 26+ defaults to Apple Speech (OS-managed assets, zero app-managed STT download);
/// Parakeet v3 remains available as an optional download and as the macOS 14–25 fallback.
public enum RecognitionEngineChoice: String, CaseIterable, Sendable, Identifiable {
    case apple
    case parakeet

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .apple: "Apple Speech"
        case .parakeet: "Parakeet v3"
        }
    }

    /// Default engine for the running OS: Apple Speech on macOS 26+, Parakeet v3 on macOS 14–25.
    public static var defaultChoice: RecognitionEngineChoice {
        if #available(macOS 26, *) { return .apple }
        return .parakeet
    }

    public init(saved: String) {
        self = Self(rawValue: saved.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? Self.defaultChoice
    }

    /// Resolves the choice against runtime Apple Speech availability, falling back to Parakeet when unavailable.
    public func resolved(appleSpeechAvailable: Bool) -> RecognitionEngineChoice {
        switch self {
        case .parakeet: .parakeet
        case .apple: appleSpeechAvailable ? .apple : .parakeet
        }
    }
}
