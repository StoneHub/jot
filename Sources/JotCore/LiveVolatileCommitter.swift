import Foundation

/// Commits stable leading words from streaming volatile speech hypotheses using two-window local agreement,
/// then splices any remaining tail cleanly when finalized segments arrive.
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
    /// Holds back the trailing token of the shorter window (so partial word fragments never commit) and any
    /// trailing suffix that starts a multi-word symbol or vocabulary phrase in `holdBackPrefixes`.
    public mutating func observeVolatile(
        text: String,
        rangeEnd: Double,
        holdBackPrefixes: Set<[String]> = []
    ) -> String {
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
        // Hold back the final token of the shorter window so a partial fragment at the decode edge never commits.
        let limit = min(previousWords.count, currentWords.count) - 1
        guard limit > committedWords.count else { return "" }

        var agreed = committedWords.count
        while agreed < limit && previousWords[agreed] == currentWords[agreed] {
            agreed += 1
        }
        guard agreed > committedWords.count else { return "" }

        if !holdBackPrefixes.isEmpty {
            let maxPrefixLen = holdBackPrefixes.map(\.count).max() ?? 0
            while agreed > committedWords.count {
                var matchedPrefixLength = 0
                let available = agreed - committedWords.count
                for length in stride(from: min(maxPrefixLen, available), through: 1, by: -1) {
                    let suffix = (agreed - length..<agreed).map { Self.normalize(currentWords[$0]) }
                    if holdBackPrefixes.contains(suffix) {
                        matchedPrefixLength = length
                        break
                    }
                }
                if matchedPrefixLength > 0 {
                    agreed -= matchedPrefixLength
                } else {
                    break
                }
            }
        }
        guard agreed > committedWords.count else { return "" }

        let delta = Array(currentWords[committedWords.count..<agreed])
        committedWords.append(contentsOf: delta)
        return delta.joined(separator: " ")
    }

    /// Feeds a finalized segment, returns only the uncommitted tail words, and resets for the next segment.
    /// When a multi-segment stream finalizes an earlier sentence while volatile commits already ran past it,
    /// retains the extra committed words as the starting prefix for the next segment so they are never duplicated.
    public mutating func observeFinal(text: String) -> String {
        let finalWords = Self.tokenize(text)
        if committedWords.count > finalWords.count,
           let consumed = Self.prefixConsumed(final: finalWords, of: committedWords) {
            let carryover = Array(committedWords[consumed...])
            reset()
            committedWords = carryover
            return ""
        }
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

    /// When `final` covers only a leading subset of `committed` (e.g. sentence 1 finalized while volatile
    /// already committed words from sentence 2), returns the count of `committed` words covered by `final`.
    private static func prefixConsumed(final: [String], of committed: [String]) -> Int? {
        let m = final.count
        guard m > 0, committed.count > m else { return nil }
        let normFinal = final.map(normalize)
        let normCommitted = committed.map(normalize)

        func matchesEnd(length: Int, endingAt end: Int) -> Bool {
            guard length > 0, end >= length, end <= normCommitted.count, m >= length else { return false }
            for i in 0..<length {
                if normFinal[m - length + i] != normCommitted[end - length + i] { return false }
            }
            return true
        }

        let maxAnchor = min(3, m)
        if matchesEnd(length: maxAnchor, endingAt: m) { return m }
        let offsets = [1, -1, 2, -2, 3, -3, 4, -4]
        for anchorLen in stride(from: maxAnchor, through: min(2, maxAnchor), by: -1) {
            for delta in offsets {
                let candidate = m + delta
                if candidate > 0, candidate < committed.count, matchesEnd(length: anchorLen, endingAt: candidate) {
                    return candidate
                }
            }
        }
        if m == 1, normFinal[0] == normCommitted[0] { return 1 }
        return nil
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
