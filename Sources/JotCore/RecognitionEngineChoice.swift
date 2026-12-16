import Foundation

/// Which local speech-to-text backend turns audio into timed words.
/// Parakeet v3 is the default; Apple Speech is an opt-in macOS 26+ backend that uses OS-managed assets.
public enum RecognitionEngineChoice: String, CaseIterable, Sendable, Identifiable {
    case parakeet
    case apple

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .parakeet: "Parakeet v3"
        case .apple: "Apple Speech"
        }
    }

    public init(saved: String) {
        self = Self(rawValue: saved.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .parakeet
    }

    /// Resolves the choice against runtime Apple Speech availability, falling back to Parakeet on older macOS.
    public func resolved(appleSpeechAvailable: Bool) -> RecognitionEngineChoice {
        switch self {
        case .parakeet: .parakeet
        case .apple: appleSpeechAvailable ? .apple : .parakeet
        }
    }
}
