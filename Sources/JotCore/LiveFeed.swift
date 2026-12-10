import Foundation

/// The paragraphs Live shows for one session. It reads the session once, then takes rows and cleaned text as they are saved, and regroups only from the paragraph a change touches. Grouping follows the same rules as Sessions and export: TranscriptGrouping.foldContinuation, then TranscriptExport.canMerge and merge.
///
/// Live applies the same clock normalization and heard-dictation hiding as Sessions and Markdown:
/// rows are placed on the session's clock (`sessionTimed`), and a dictation row that ambient
/// speech covers at least half of is hidden (`withoutHeardDictation`).
public struct LiveFeed: Sendable {
    /// The session shown; nil shows nothing.
    public private(set) var sessionID: String?
    /// The session's rows folded and merged for reading, oldest first.
    public private(set) var paragraphs: [Transcript] = []
    /// Goes up with every change, so the screen knows to copy the paragraphs.
    public private(set) var revision = 0
    /// Goes up when cleaned text replaces raw text, so the screen can mark the replacement.
    public private(set) var cleanupRevision = 0
    /// All rows saved in the session in their original (unshifted) form, so later appends/cleanups normalize on the same clock as a full read.
    private var rawRows: [Transcript] = []
    /// The session's visible saved rows in spoken order, with speaker names applied.
    private var rows: [Transcript] = []
    /// Each row after the continuation rule, one for one with rows.
    private var folded: [Transcript] = []
    /// Where each paragraph starts in rows.
    private var paragraphStarts: [Int] = []
    /// Speaker names by speaker id, put on every row the way the store joins them.
    private var labels: [String: String] = [:]
    private var gap = 1.5

    public init() {}

    /// Shows one session from a full read: its rows and speaker names, grouped with this paragraph gap.
    /// Applies clock normalization and heard-dictation hiding, matching Sessions and Markdown.
    public mutating func show(sessionID: String?, rows: [Transcript], labels: [String: String], gap: Double) {
        self.sessionID = sessionID
        self.labels = labels
        self.gap = gap
        rawRows = rows
        self.rows = Self.normalizedRows(from: rawRows, labels: labels)
        folded = []
        paragraphs = []
        paragraphStarts = []
        regroup(from: 0)
    }

    /// Adds rows just saved, each at its spoken time. Rows of another session are ignored.
    /// Re-normalizes from the raw saved rows onto the session clock and re-runs heard-dictation hiding,
    /// so a dictation row covered by newly-arrived ambient rows is hidden and the live feed always
    /// agrees with a fresh read.
    public mutating func append(_ saved: [Transcript]) {
        let incoming = saved.filter { $0.sessionID == sessionID }
        guard !incoming.isEmpty else { return }
        rawRows.append(contentsOf: incoming)
        let nextRows = Self.normalizedRows(from: rawRows, labels: labels)
        // Fast path: if every existing visible row is unchanged in place and only new rows arrived at the end,
        // regroup incrementally from the first new row. Otherwise regroup from the first differing index.
        var firstDiff = 0
        while firstDiff < rows.count && firstDiff < nextRows.count && rows[firstDiff] == nextRows[firstDiff] {
            firstDiff += 1
        }
        guard firstDiff < rows.count || firstDiff < nextRows.count else { return }
        rows = nextRows
        regroup(from: firstDiff)
    }

    /// Puts cleaned text in place of the raw text of each row it names by id. Ids not shown are ignored.
    /// If cleanup empties a row (e.g., drops filler), re-filtering `isSpoken` removes it just like a full read.
    public mutating func replace(texts: [String: String]) {
        var matchedRaw = false
        for (id, text) in texts {
            if let rawIndex = rawRows.lastIndex(where: { $0.id == id }) {
                rawRows[rawIndex].text = text
                matchedRaw = true
            }
        }
        guard matchedRaw else { return }
        let nextRows = Self.normalizedRows(from: rawRows, labels: labels)
        var firstDiff = 0
        while firstDiff < rows.count && firstDiff < nextRows.count && rows[firstDiff] == nextRows[firstDiff] {
            firstDiff += 1
        }
        guard firstDiff < rows.count || firstDiff < nextRows.count else { return }
        cleanupRevision += 1
        rows = nextRows
        regroup(from: firstDiff)
    }

    /// Rows before `first` are unchanged, and so is the grouping of every paragraph that ends before it. New rows at the end continue the last paragraph; any other change regroups from the start of the paragraph that holds row `first`.
    private mutating func regroup(from first: Int) {
        let appendsOnly = first == folded.count
        // The paragraphs before `kept` keep their grouping.
        let kept: Int
        if appendsOnly {
            kept = paragraphs.count
        } else {
            // The paragraph that holds row `first`. The first paragraph starts at row 0, so there is always one.
            kept = paragraphStarts.lastIndex(where: { $0 <= first }) ?? 0
        }
        let start = kept < paragraphs.count ? paragraphStarts[kept] : first
        paragraphs.removeSubrange(kept...)
        paragraphStarts.removeSubrange(kept...)
        folded.removeSubrange(start...)
        for index in start..<rows.count {
            var row = rows[index]
            if let previous = folded.last {
                row = TranscriptGrouping.foldContinuation(row, after: previous, gap: gap)
            }
            folded.append(row)
            if let last = paragraphs.indices.last, TranscriptExport.canMerge(row, into: paragraphs[last], within: gap) {
                TranscriptExport.merge(row, into: &paragraphs[last])
            } else {
                paragraphs.append(row)
                paragraphStarts.append(index)
            }
        }
        revision += 1
    }

    /// The name shown for a speaker of the session on screen; nil when it has none.
    public func label(for speakerID: String?) -> String? { speakerID.flatMap { labels[$0] } }

    private static func normalizedRows(from rawRows: [Transcript], labels: [String: String]) -> [Transcript] {
        let timed = TranscriptExport.sessionTimed(rawRows)
        let spoken = timed.filter(TranscriptExport.isSpoken)
        let visible = TranscriptExport.withoutHeardDictation(spoken)
        return visible.map { row in
            var named = row
            named.speakerLabel = row.speakerID.flatMap { labels[$0] }
            return named
        }.sorted(by: Self.spokenBefore)
    }

    /// The order TranscriptStore.session(id:) reads: absolute start time, then id.
    private static func spokenBefore(_ row: Transcript, _ other: Transcript) -> Bool {
        let rowStart = row.startedAt.addingTimeInterval(row.startSeconds)
        let otherStart = other.startedAt.addingTimeInterval(other.startSeconds)
        return rowStart == otherStart ? row.id < other.id : rowStart < otherStart
    }
}