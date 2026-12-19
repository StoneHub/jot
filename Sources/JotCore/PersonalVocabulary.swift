import Foundation

public struct PersonalVocabulary: Codable, Equatable, Sendable {
    public private(set) var entries: [VocabularyEntry] = []
    public init() {}

    public mutating func save(_ draft: VocabularyEntry) throws {
        var entry = draft
        entry.preferred = draft.preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.heard = draft.heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entry.preferred.isEmpty else { throw VocabularyError.invalid("Enter a preferred spelling.") }
        guard [entry.preferred, entry.heard].allSatisfy({ $0.count <= 200 && $0.rangeOfCharacter(from: .newlines) == nil }) else {
            throw VocabularyError.invalid("Use a single word or phrase, up to 200 characters per field.")
        }
        let key = Self.matchKey(entry.matchPhrase)
        guard !entries.contains(where: { $0.id != entry.id && Self.matchKey($0.matchPhrase) == key }) else {
            throw VocabularyError.invalid("That matching phrase already has an entry. Edit the existing entry instead.")
        }
        if let index = entries.firstIndex(where: { $0.id == entry.id }) { entries[index] = entry }
        else { entries.append(entry) }
    }

    public mutating func remove(_ id: UUID) { entries.removeAll { $0.id == id } }

    /// How two phrases compare: case and runs of whitespace do not count. An import uses it to find entries the list already has.
    static func matchKey(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    /// Compiled patterns keyed by matching phrase; NSCache is thread-safe and evicts on its own, so the Codable form stays as it is.
    private static let patterns = VocabularyPatternCache()

    private static func pattern(for matchPhrase: String) -> NSRegularExpression? {
        if let cached = patterns.object(forKey: matchPhrase as NSString) { return cached }
        let phrase = matchPhrase.split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
        guard !phrase.isEmpty,
              let regex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{M}\\p{N}_])(?:" + phrase + ")(?![\\p{L}\\p{M}\\p{N}_])", options: .caseInsensitive) else { return nil }
        patterns.setObject(regex, forKey: matchPhrase as NSString)
        return regex
    }

    /// Match the original text once: leftmost first, longest at the same position.
    /// Literal insertion avoids regex replacement syntax and cascading corrections.
    public func applying(to text: String) -> String {
        let source = text as NSString
        var candidates: [(range: NSRange, replacement: String, order: Int)] = []
        for (order, entry) in entries.enumerated() where entry.enabled {
            guard let regex = Self.pattern(for: entry.matchPhrase) else { continue }
            for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
                candidates.append((match.range, entry.preferred, order))
            }
        }
        candidates.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            if $0.range.length != $1.range.length { return $0.range.length > $1.range.length }
            return $0.order < $1.order
        }
        var result = "", cursor = 0
        for candidate in candidates where candidate.range.location >= cursor {
            result += source.substring(with: NSRange(location: cursor, length: candidate.range.location - cursor))
            result += candidate.replacement
            cursor = NSMaxRange(candidate.range)
        }
        result += source.substring(from: cursor)
        return result
    }

    /// Converts spoken symbol names for insertion, then applies personal vocabulary.
    public func applyingToDictation(_ text: String) -> String {
        applying(to: SpokenSymbols.applying(to: text))
    }

    /// Proper word prefixes of multi-word spoken symbols and enabled vocabulary phrases so live streaming
    /// does not split a multi-word trigger across chunk boundaries.
    public func dictationMultiWordPrefixes() -> Set<[String]> {
        var prefixes = SpokenSymbols.multiWordPrefixes
        for entry in entries where entry.enabled {
            let words = entry.matchPhrase.split(whereSeparator: \.isWhitespace)
                .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
                .filter { !$0.isEmpty }
            guard words.count > 1 else { continue }
            for length in 1..<words.count {
                prefixes.insert(Array(words[0..<length]))
            }
        }
        return prefixes
    }
}
