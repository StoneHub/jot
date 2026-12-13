import Foundation

/// Deterministic bounding over one request's sources. When the bounds force a choice, the field's own
/// context (visible screen text and its matched conversation), the user's own words, and the sources that
/// share the field's terms come before the rest; time never makes a source relevant and only breaks ties.
/// Whole sources are kept or excluded, never truncated, so a negation or prerequisite cannot be cut off.
public enum SourceSelector {
    /// Ten minutes of speech and agent messages come as many short pieces. Still inside the on-device context window;
    /// the selector keeps the newest when the bound forces a choice.
    public static let maximumSources = 12
    public static let maximumSourceBytes = 6000

    public static func select(_ input: SuggestionRequest,
                              maximumSources: Int = SourceSelector.maximumSources,
                              maximumSourceBytes: Int = SourceSelector.maximumSourceBytes) -> SourceSelection {
        func ownContext(_ source: SuggestionSource) -> Bool {
            source.kind == ScreenContext.kind
                || (source.scope.conversation != nil && source.scope.conversation == input.target.conversation)
        }
        var reasons: [String: ExclusionReason] = [:]
        let eligible = input.sources.filter { source in
            if let sourceProject = source.scope.project, let targetProject = input.target.project,
               sourceProject != targetProject {
                reasons[source.id] = .unrelatedScope
                return false
            }
            return true
        }
        let query = HeardSpeech.Terms(([input.target.before, input.target.after, input.target.seed ?? ""]
            + eligible.filter(ownContext).map(\.text)).joined(separator: " "))
        struct Ranked { let offset: Int; let source: SuggestionSource; let ownContext: Bool; let own: Bool; let relevance: Int }
        let ranked = eligible.enumerated().map { offset, source -> Ranked in
            // One shared word is noise ("until", "tonight"); two, or a shared run, says the source is about the same thing.
            let shared = HeardSpeech.Terms(source.text).shared(with: query)
            let relevance = shared.words >= 2 || shared.runs > 0 ? shared.words + 2 * shared.runs : 0
            return Ranked(offset: offset, source: source, ownContext: ownContext(source),
                          own: source.role == "user", relevance: relevance)
        }.sorted { a, b in
            if a.ownContext != b.ownContext { return a.ownContext }
            if a.own != b.own { return a.own }
            if a.relevance != b.relevance { return a.relevance > b.relevance }
            if a.source.timestamp != b.source.timestamp { return a.source.timestamp > b.source.timestamp }
            return a.offset < b.offset
        }.map(\.source)
        var kept: Set<String> = []
        var bytes = 0
        for source in ranked {
            let size = source.text.utf8.count
            if kept.count < maximumSources, bytes + size <= maximumSourceBytes {
                kept.insert(source.id)
                bytes += size
            } else {
                reasons[source.id] = .overLimit
            }
        }
        let selected = input.sources.enumerated().filter { kept.contains($0.element.id) }.sorted { first, second in
            first.element.timestamp != second.element.timestamp
                ? first.element.timestamp < second.element.timestamp : first.offset < second.offset
        }.map(\.element)
        let excluded = input.sources.compactMap { source in
            reasons[source.id].map { SourceSelection.Exclusion(id: source.id, reason: $0) }
        }
        return SourceSelection(selected: selected, excluded: excluded)
    }
}
