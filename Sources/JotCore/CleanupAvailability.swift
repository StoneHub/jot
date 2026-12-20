import Foundation

public enum CleanupAvailability: String, Sendable, CaseIterable {
    case available, olderSystem, deviceNotEligible, notEnabled, modelNotReady
    /// The selected provider outside Apple Intelligence is disabled, missing a valid endpoint/model, missing its CLI binary, or gated for this feature.
    case notConfigured

    public var explanation: String {
        switch self {
        case .available: return "Uses the selected cleanup provider to make captured speech more readable."
        case .olderSystem: return "Apple cleanup requires macOS 26 or later. Transcription works without it."
        case .deviceNotEligible: return "Apple cleanup is unavailable on this Mac. Transcription works without it."
        case .notEnabled: return "Apple Intelligence is off in macOS. Transcription works without cleanup."
        case .modelNotReady: return "Apple Intelligence is not ready. Transcription works without cleanup."
        case .notConfigured: return "The selected cleanup provider needs configuration in Settings → Providers. Transcription works without cleanup."
        }
    }

    public var notesBlocker: String? {
        switch self {
        case .available: return nil
        case .olderSystem: return "Session notes require macOS 26 or later, or another provider in Settings → Providers."
        case .deviceNotEligible: return "Apple Intelligence is unavailable on this Mac. Pick another provider for notes in Settings → Providers."
        case .notEnabled: return "Apple Intelligence is off in macOS. Turn it on, or pick another provider for notes in Settings → Providers."
        case .modelNotReady: return "Apple Intelligence is not ready. Try again later."
        case .notConfigured: return "The selected notes provider needs configuration in Settings → Providers."
        }
    }

    public var typoFixBlocker: String? {
        switch self {
        case .available: return nil
        case .olderSystem: return "Fix typos requires macOS 26 or later, or another provider in Settings → Providers."
        case .deviceNotEligible: return "Apple Intelligence is unavailable on this Mac. Pick another provider for Fix typos in Settings → Providers."
        case .notEnabled: return "Apple Intelligence is off in macOS. Turn it on, or pick another provider for Fix typos in Settings → Providers."
        case .modelNotReady: return "Apple Intelligence is not ready. Try again later."
        case .notConfigured: return "The selected Fix typos provider needs configuration in Settings → Providers."
        }
    }

    public var suggestionBlocker: String? {
        switch self {
        case .available: return nil
        case .olderSystem: return "Suggestions require macOS 26 or later, or another provider in Settings → Providers. Dictation and saved text still work."
        case .deviceNotEligible: return "Suggestions are unavailable on this Mac. Dictation and saved text still work."
        case .notEnabled: return "Apple Intelligence is off in macOS. Dictation and saved text still work."
        case .modelNotReady: return "Apple Intelligence is not ready. Dictation and saved text still work."
        case .notConfigured: return "The selected suggestions provider needs configuration in Settings → Providers. Dictation and saved text still work."
        }
    }
}
