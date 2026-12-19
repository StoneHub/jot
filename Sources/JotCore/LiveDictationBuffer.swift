import Foundation

/// Accumulates incrementally inserted live-tap dictation chunks, joining them with clean spacing
/// and tracking the full text already typed into the target field.
public struct LiveDictationBuffer: Sendable, Equatable {
    public private(set) var fullText = ""

    public init() {}

    /// Appends a cleaned chunk and returns the exact delta to type into the field (including any
    /// separating space), or an empty string when the chunk had nothing to insert.
    public mutating func append(_ chunk: String) -> String {
        let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard !fullText.isEmpty else {
            fullText = trimmed
            return trimmed
        }
        let delta = Self.needsSpace(after: fullText, before: trimmed) ? " " + trimmed : trimmed
        fullText += delta
        return delta
    }

    public static func needsSpace(after existing: String, before next: String) -> Bool {
        guard let last = existing.last, let first = next.first else { return false }
        if last.isWhitespace || first.isWhitespace { return false }
        let attachingLeading: Set<Character> = [".", ",", "!", "?", ";", ":", ")", "]", "}", "”", "’", "…"]
        let attachingTrailing: Set<Character> = ["(", "[", "{", "“", "‘"]
        if attachingLeading.contains(first) || attachingTrailing.contains(last) { return false }
        return true
    }
}
