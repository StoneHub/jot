import Foundation

/// A text selection that can run across the rows of a feed. Offsets are UTF-16, the units a text view reports.
/// The anchor is where the drag began and the focus where it is now. Each is a range, so a double-click can anchor a whole word.
public struct FeedSelection: Equatable, Sendable {
    public struct Mark: Equatable, Sendable {
        public var row: Int
        public var lower: Int
        public var upper: Int
        public init(row: Int, lower: Int, upper: Int) { self.row = row; self.lower = lower; self.upper = max(lower, upper) }
        public init(row: Int, offset: Int) { self.init(row: row, lower: offset, upper: offset) }
    }

    public var anchor: Mark
    public var focus: Mark
    public init(anchor: Mark, focus: Mark) { self.anchor = anchor; self.focus = focus }

    /// The mark the selection starts at and the one it ends at, whichever way it was dragged.
    private var first: Mark { (anchor.row, anchor.lower) <= (focus.row, focus.lower) ? anchor : focus }
    private var last: Mark { (anchor.row, anchor.upper) >= (focus.row, focus.upper) ? anchor : focus }

    /// True for a click that selected nothing. A drag between rows is not empty by this test even when it covers no words; `text(in:)` says whether it does.
    public var isEmpty: Bool { first.row == last.row && first.lower >= last.upper }

    /// The selected part of one row whose text is `length` units long; nil when the row has none.
    public func range(inRow row: Int, length: Int) -> Range<Int>? {
        guard !isEmpty, row >= first.row, row <= last.row else { return nil }
        let lower = row == first.row ? min(max(0, first.lower), length) : 0
        let upper = row == last.row ? min(max(0, last.upper), length) : length
        return lower < upper ? lower..<upper : nil
    }

    /// The selected words, one line per row that has any.
    public func text(in rows: [String]) -> String {
        guard !isEmpty, !rows.isEmpty, first.row < rows.count, last.row >= 0 else { return "" }
        return (max(0, first.row)...min(rows.count - 1, max(0, last.row))).compactMap { row -> String? in
            let text = rows[row] as NSString
            guard let range = range(inRow: row, length: text.length) else { return nil }
            return text.substring(with: NSRange(location: range.lowerBound, length: range.count))
        }.joined(separator: "\n")
    }
}
