import Foundation

/// Renders one session as a readable document. Rows are folded and merged for reading; SQLite keeps the originals.
public enum TranscriptExport {
    /// Consecutive rows from the same speaker join into one paragraph unless the pause between them reaches `mergeWithin` seconds.
    public static func paragraphs(_ rows: [Transcript], mergeWithin: Double = 1.5) -> [Transcript] {
        var result: [Transcript] = []
        for row in rows {
            if let last = result.indices.last, canMerge(row, into: result[last], within: mergeWithin) {
                merge(row, into: &result[last])
            } else { result.append(row) }
        }
        return result
    }

    /// One row of paragraphs: whether the row joins the paragraph before it rather than starting a new one.
    public static func canMerge(_ row: Transcript, into paragraph: Transcript, within mergeWithin: Double) -> Bool {
        paragraph.speakerID == row.speakerID && paragraph.speakerLabel == row.speakerLabel
            && paragraph.sessionID == row.sessionID && paragraph.mode == row.mode
            && row.startSeconds - paragraph.endSeconds >= -0.1
            && row.startSeconds - paragraph.endSeconds < mergeWithin
    }

    /// Joins the row's text and end onto the paragraph. The text is added in place, so a long paragraph is built in time proportional to its length rather than its square.
    public static func merge(_ row: Transcript, into paragraph: inout Transcript) {
        let text = row.text.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty && !paragraph.text.isEmpty {
            paragraph.text += " "
        }
        paragraph.text += text
        paragraph.endSeconds = max(paragraph.endSeconds, row.endSeconds)
    }

    /// The paragraphs Sessions shows and Markdown exports: rows put on the session's clock, rows that cleanup emptied left out, continuations folded, and rows merged at the tuning's paragraph pause.
    public static func readingParagraphs(_ rows: [Transcript], tuning: TranscriptionTuning) -> [Transcript] {
        let pause = tuning.bounded.paragraphPause
        let spoken = withoutHeardDictation(sessionTimed(rows).filter(isSpoken))
        return paragraphs(TranscriptGrouping.foldContinuations(spoken, gap: pause), mergeWithin: pause)
    }

    /// Ambient rows share the session's start and count seconds from it, but a dictation row saved into a listening session keeps its hold's own start with an offset of 0. Every row is moved onto the start of the session's earliest ambient row, so a dictation shows when it was spoken rather than at 0:00:00. A row spoken before that start moves the clock back to it, so no two rows share a clamped 0:00:00. A session without ambient rows is returned as it is.
    public static func sessionTimed(_ rows: [Transcript]) -> [Transcript] {
        guard let ambient = rows.filter({ $0.mode == "ambient" }).map(\.startedAt).min() else { return rows }
        let start = rows.map { $0.startedAt.addingTimeInterval($0.startSeconds) }.reduce(ambient) { min($0, $1) }
        return rows.map { row in
            let shift = row.startedAt.timeIntervalSince(start)
            guard shift != 0 else { return row }
            var timed = row
            timed.startedAt = start
            timed.startSeconds = max(0, row.startSeconds + shift)
            timed.endSeconds = max(timed.startSeconds, row.endSeconds + shift)
            return timed
        }
    }

    /// Dictation needs listening on, so ambient capture also hears every hold. A dictation row whose time is at least half covered by ambient rows is the same speech twice; reading views keep the ambient rows, which carry speakers. SQLite keeps both.
    /// Expects rows already on the session's clock (`sessionTimed`).
    public static func withoutHeardDictation(_ rows: [Transcript]) -> [Transcript] {
        let ambient = rows.filter { $0.mode == "ambient" && isSpoken($0) }
        guard !ambient.isEmpty else { return rows }
        return rows.filter { row in
            guard row.mode == "dictation" else { return true }
            let length = row.endSeconds - row.startSeconds
            guard length > 0 else { return true }
            let covered = ambient.reduce(0.0) { total, heard in
                total + max(0, min(row.endSeconds, heard.endSeconds) - max(row.startSeconds, heard.startSeconds))
            }
            return covered < length / 2
        }
    }

    /// False for a row that phrase cleanup emptied; it has nothing to show.
    static func isSpoken(_ row: Transcript) -> Bool { !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public static func markdown(session: TranscriptSession, rows: [Transcript], tuning: TranscriptionTuning = TranscriptionTuning()) -> String {
        let timed = sessionTimed(rows)
        let merged = readingParagraphs(timed, tuning: tuning)
        let duration = timed.map(\.endSeconds).max() ?? 0
        let segments = withoutHeardDictation(timed.filter(isSpoken)).count
        var lines = ["# \(session.title ?? "Session") \(timestamp(session.startedAt))", "",
                     "Session \(session.sessionID). \(segments) segments, \(clock(duration)) of audio, ending \(timestamp(session.lastTranscriptAt)).",
                     "Speakers without a name are Jot's automatic groupings. Timestamps are offsets from session start.", ""]
        for row in merged {
            lines.append("**[\(clock(row.startSeconds))] \(speakerName(row)):** \(row.text)")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// Filesystem-safe name such as "2026-09-08 11-41 Webex review.md".
    public static func fileName(for session: TranscriptSession) -> String {
        let stamp = fileStamp.string(from: session.startedAt)
        let unsafe = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.newlines)
        let title = fileTitle((session.title ?? "").components(separatedBy: unsafe).joined(separator: " ").split(separator: " ", omittingEmptySubsequences: true).joined(separator: " "))
        return (title.isEmpty ? "\(stamp) Session" : "\(stamp) \(title)") + ".md"
    }

    /// macOS allows 255 bytes in a file name, counted in the decomposed UTF-8 the file system stores, and 80 characters of emoji or Hangul can be far more. The title keeps whole characters within 200 of those bytes, which leaves room for the stamp, a " (2)" suffix and the extension.
    static func fileTitle(_ title: String) -> String {
        var kept = title.prefix(80)
        while String(kept).decomposedStringWithCanonicalMapping.utf8.count > 200 { kept.removeLast() }
        return kept.trimmingCharacters(in: .whitespaces)
    }

    /// Exclusive creation preserves earlier exports, including files edited outside Jot.
    public static func write(session: TranscriptSession, rows: [Transcript], directory: URL, tuning: TranscriptionTuning = TranscriptionTuning()) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = URL(fileURLWithPath: fileName(for: session)).deletingPathExtension().lastPathComponent
        let data = Data(markdown(session: session, rows: rows, tuning: tuning).utf8)
        var attempt = 1
        while true {
            let suffix = attempt == 1 ? "" : " (\(attempt))"
            let url = directory.appendingPathComponent("\(base)\(suffix).md")
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                attempt += 1
            }
        }
    }

    public static func speakerName(_ row: Transcript) -> String {
        if let label = row.speakerLabel, !label.isEmpty { return label }
        switch row.speakerID {
        case nil: return "Unattributed"
        case "overlap"?: return "Overlap"
        case let id?: return id.replacingOccurrences(of: "speaker-", with: "Speaker ")
        }
    }

    /// History wording for a row with no speaker; exports keep "Unattributed" so saved Markdown does not change.
    public static func historyName(_ row: Transcript) -> String {
        guard row.speakerID == nil, (row.speakerLabel ?? "").isEmpty else { return speakerName(row) }
        return row.mode == "dictation" ? "Dictation" : "Unknown speaker"
    }

    public static func clock(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
    }

    // Shared formatters: DateFormatter has been thread-safe since macOS 10.9, and the callers are the main actor and the CLI anyway.
    private static let fileStamp: DateFormatter = { let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH-mm"; return formatter }()
    private static let headerStamp: DateFormatter = { let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"; return formatter }()

    private static func timestamp(_ date: Date) -> String { headerStamp.string(from: date) }
}
