import Foundation

/// Commits stable leading words from streaming volatile speech hypotheses using two-window local agreement,
/// then splices any remaining tail cleanly when the finalized utterance arrives.
public struct LiveVolatileCommitter: Sendable, Equatable {
    private var previousRangeEnd: Double = -1
    private var previousWords: [String] = []
    private var currentRangeEnd: Double = -1
    private var currentWords: [String] = []
    private var committedWords: [String] = []

    /// Minimum advance in audio `rangeEnd` (seconds) required to treat an emission as a new decode window
    /// rather than another token update within the same window.
    public static let minimumWindowAdvance: Double = 0.05

    public init() {}

    public mutating func reset() {
        previousRangeEnd = -1
        previousWords.removeAll(keepingCapacity: true)
        currentRangeEnd = -1
        currentWords.removeAll(keepingCapacity: true)
        committedWords.removeAll(keepingCapacity: true)
    }

    /// Feeds one volatile hypothesis and returns any newly stabilized words ready to insert, or an empty string.
    public mutating func observeVolatile(text: String, rangeEnd: Double) -> String {
        let words = Self.tokenize(text)
        guard !words.isEmpty else { return "" }
        if rangeEnd > currentRangeEnd + Self.minimumWindowAdvance {
            previousRangeEnd = currentRangeEnd
            previousWords = currentWords
            currentRangeEnd = rangeEnd
            currentWords = words
        } else {
            currentWords = words
        }
        guard previousRangeEnd >= 0 else { return "" }
        let limit = min(previousWords.count, currentWords.count)
        guard limit > committedWords.count else { return "" }

        var agreed = 0
        while agreed < limit {
            let matches: Bool
            if agreed < committedWords.count {
                matches = Self.normalize(previousWords[agreed]) == Self.normalize(currentWords[agreed])
            } else {
                matches = previousWords[agreed] == currentWords[agreed]
            }
            guard matches else { break }
            agreed += 1
        }
        guard agreed > committedWords.count else { return "" }
        let delta = Array(currentWords[committedWords.count..<agreed])
        committedWords.append(contentsOf: delta)
        return delta.joined(separator: " ")
    }

    /// Feeds the finalized utterance, returns only the uncommitted tail words, and resets for the next utterance.
    public mutating func observeFinal(text: String) -> String {
        let finalWords = Self.tokenize(text)
        let startIndex = Self.spliceIndex(committed: committedWords, final: finalWords)
        reset()
        guard startIndex < finalWords.count else { return "" }
        return finalWords[startIndex...].joined(separator: " ")
    }

    private static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func normalize(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    /// Finds the index in `final` right after the already-committed prefix, tolerating minor punctuation/casing
    /// changes or word splits/merges via normalized tail-anchor matching.
    private static func spliceIndex(committed: [String], final: [String]) -> Int {
        let n = committed.count
        guard n > 0 else { return 0 }
        guard !final.isEmpty else { return 0 }

        let normCommitted = committed.map(normalize)
        let normFinal = final.map(normalize)

        func matchesTail(length: Int, endingAt end: Int) -> Bool {
            guard length > 0, end >= length, end <= normFinal.count, n >= length else { return false }
            for i in 0..<length {
                if normCommitted[n - length + i] != normFinal[end - length + i] { return false }
            }
            return true
        }

        let maxAnchor = min(3, n)
        if matchesTail(length: maxAnchor, endingAt: n) { return n }

        let offsets = [0, 1, -1, 2, -2, 3, -3, 4, -4]
        for anchorLen in stride(from: maxAnchor, through: min(2, maxAnchor), by: -1) {
            for delta in offsets {
                let candidate = n + delta
                if matchesTail(length: anchorLen, endingAt: candidate) { return candidate }
            }
        }
        for delta in [0, 1, -1, 2, -2] {
            let candidate = n + delta
            if matchesTail(length: 1, endingAt: candidate) { return candidate }
        }
        return min(n, final.count)
    }
}
