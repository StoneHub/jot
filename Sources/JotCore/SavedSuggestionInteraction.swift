import Foundation

/// Adds a flag when a prior run ended before recording the request's final action.
/// Kept for IPC wire-format compatibility; in the in-memory ring buffer, `interrupted` is always `false`.
public struct SavedSuggestionInteraction: Codable, Sendable, Equatable {
    public let entry: SuggestionHistoryEntry
    public let interrupted: Bool
}