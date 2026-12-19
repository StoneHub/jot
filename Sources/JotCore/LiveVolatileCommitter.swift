import Foundation

/// Commits stable leading words from streaming volatile speech hypotheses using two-window local agreement,
/// then splices any remaining tail cleanly when finalized segments arrive.
public struct LiveVolatileCommitter: Sendable, Equatable {
    private var previousRangeEnd: Double = -1
    private var previousWords: [String] = []
    private var currentRangeEnd: Double = -1
    private var currentWords: [String] = []
    private var committedWords: [String] = []
    /// True when `committedWords` was carried over from an earlier finalized segment in a multi-segment stream.
    private var committedFromCarryover = false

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
        committedFromCarryover = false
    }

    /// Feeds one volatile hypothesis and returns any newly stabilized words ready to insert, or an empty string.
    /// Aligns both windows against the committed prefix by normalized tail-anchor matching (tolerating merges/splits),
    /// holds back the trailing token of the shorter window (preventing partial word fragments), and holds back any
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

        let prevStart = Self.spliceIndex(committed: committedWords, final: previousWords, requireAnchor: committedFromCarryover)
        let curStart = Self.spliceIndex(committed: committedWords, final: currentWords, requireAnchor: committedFromCarryover)
        let prevRemaining = previousWords.count - prevStart
        let curRemaining = currentWords.count - curStart
        // Hold back the final token of the shorter window so a partial fragment at the decode edge never commits.
        let maxNew = min(prevRemaining, curRemaining) - 1
        guard maxNew > 0 else { return "" }

        var agreedNew = 0
        while agreedNew < maxNew && previousWords[prevStart + agreedNew] == currentWords[curStart + agreedNew] {
            agreedNew += 1
        }
        guard agreedNew > 0 else { return "" }

        if !holdBackPrefixes.isEmpty {
            let maxPrefixLen = holdBackPrefixes.map(\.count).max() ?? 0
            while agreedNew > 0 {
                var matchedPrefixLength = 0
                for length in stride(from: min(maxPrefixLen, agreedNew), through: 1, by: -1) {
                    let suffix = (curStart + agreedNew - length..<curStart + agreedNew).map { Self.normalize(currentWords[$0]) }
                    if holdBackPrefixes.contains(suffix) {
                        matchedPrefixLength = length
                        break
                    }
                }
                if matchedPrefixLength > 0 {
                    agreedNew -= matchedPrefixLength
                } else {
                    break
                }
            }
        }
        guard agreedNew > 0 else { return "" }

        let delta = Array(currentWords[curStart..<(curStart + agreedNew)])
        committedWords.append(contentsOf: delta)
        committedFromCarryover = false
        return delta.joined(separator: " ")
    }

    /// Feeds a finalized segment, returns only the uncommitted tail words, and resets for the next segment.
    /// When a multi-segment stream finalizes an earlier sentence while volatile commits already ran past it,
    /// retains the extra committed words as the starting prefix for the next segment so they are never duplicated.
    public mutating func observeFinal(text: String) -> String {
        let finalWords = Self.tokenize(text)
        if committedWords.count > finalWords.count {
            let consumed = Self.prefixConsumed(final: finalWords, of: committedWords) ?? finalWords.count
            let carryover = Array(committedWords[consumed...])
            reset()
            if !carryover.isEmpty {
                committedWords = carryover
                committedFromCarryover = true
            }
            return ""
        }
        let startIndex = Self.spliceIndex(committed: committedWords, final: finalWords, requireAnchor: committedFromCarryover)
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
    private static func spliceIndex(committed: [String], final: [String], requireAnchor: Bool = false) -> Int {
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
        return requireAnchor ? 0 : min(n, final.count)
    }
}
