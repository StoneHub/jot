import AppKit

/// The macOS spell checker, the one behind the red underlines: a deterministic list of words to point the typo model at
/// and to check its result against. It respects words the user taught it. Main actor, because `NSSpellChecker` is.
@MainActor
enum TypoSpellCheck {
    /// Misspelled words in reading order, each once, at most `limit`.
    static func flaggedWords(in text: String, limit: Int = 40) -> [String] {
        let ns = text as NSString
        let results = NSSpellChecker.shared.check(text, range: NSRange(location: 0, length: ns.length),
                                                  types: NSTextCheckingResult.CheckingType.spelling.rawValue,
                                                  options: nil, inSpellDocumentWithTag: 0, orthography: nil, wordCount: nil)
        var seen = Set<String>(), words: [String] = []
        for result in results where result.resultType == .spelling {
            let word = ns.substring(with: result.range)
            if seen.insert(word).inserted { words.append(word) }
            if words.count == limit { break }
        }
        return words
    }

    /// Flagged words that look like typos rather than names: capitalized words are left to the model's judgement.
    static func likelyTypos(in text: String) -> [String] {
        flaggedWords(in: text).filter { $0.first?.isLowercase == true }
    }
}
