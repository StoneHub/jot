import Foundation
import SQLCipher

/// Incremental state for assembling recognized speech over an active dictation hold `[lowerBound, upperBound]`.
/// Advances in O(new/changed rows) using SQLite's `transcript_changes` sequence and `transcript_ambient_end` index,
/// falling back to a single-query full rebuild whenever rows are deleted, relabeled/split, the upper bound moves backward,
/// or the caller explicitly invalidates the window.
public struct RecoveryTextWindow: Sendable {
    fileprivate struct Entry: Sendable, Equatable {
        let id: String
        let startTime: Double
        let text: String

        static func precedes(_ a: Entry, _ b: Entry) -> Bool {
            if a.startTime != b.startTime { return a.startTime < b.startTime }
            return a.id.utf8.lexicographicallyPrecedes(b.id.utf8)
        }
    }

    public let lowerBound: Date
    public fileprivate(set) var upperBound: Date
    public fileprivate(set) var text: String = ""
    public fileprivate(set) var rebuildCount: Int = 0
    public fileprivate(set) var incrementalUpdateCount: Int = 0

    fileprivate var initialized = false
    fileprivate var lastChangeSeq: Int64 = 0
    var lastWordGeneration: UInt64 = 0
    fileprivate var entries: [Entry] = []
    fileprivate var entryIDs: Set<String> = []
    fileprivate var rawJoined: String = ""

    public init(lowerBound: Date) {
        self.lowerBound = lowerBound
        self.upperBound = lowerBound
    }

    /// Forces the next update to rebuild from SQLite in one query.
    public mutating func invalidate() {
        initialized = false
        lastChangeSeq = 0
        lastWordGeneration = 0
        entries.removeAll(keepingCapacity: true)
        entryIDs.removeAll(keepingCapacity: true)
        rawJoined = ""
        text = ""
    }

    fileprivate mutating func setFullEntries(_ newEntries: [Entry], upperBound: Date, changeSeq: Int64, wordGeneration: UInt64) {
        entries = newEntries
        entryIDs = Set(newEntries.map(\.id))
        rawJoined = newEntries.map(\.text).joined(separator: " ")
        text = Self.trimmed(rawJoined)
        self.upperBound = upperBound
        lastChangeSeq = changeSeq
        lastWordGeneration = wordGeneration
        initialized = true
        rebuildCount += 1
    }

    fileprivate mutating func applyDelta(
        candidateIDs: Set<String>,
        fetched: [Entry],
        upperBound: Date,
        changeSeq: Int64,
        wordGeneration: UInt64
    ) {
        let fetchedByID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
        // Fast path: every candidate is a brand-new tail entry arriving in spoken order.
        var canAppendOnly = true
        var tailNew: [Entry] = []
        tailNew.reserveCapacity(fetched.count)
        for id in candidateIDs {
            if entryIDs.contains(id) {
                canAppendOnly = false
                break
            }
        }
        if canAppendOnly {
            for entry in fetched {
                if let last = tailNew.last ?? entries.last, !Entry.precedes(last, entry) {
                    canAppendOnly = false
                    break
                }
                tailNew.append(entry)
            }
        }

        if canAppendOnly {
            for entry in tailNew {
                if !entries.isEmpty { rawJoined.append(" ") }
                rawJoined.append(entry.text)
                entries.append(entry)
                entryIDs.insert(entry.id)
            }
            if !tailNew.isEmpty {
                text = Self.trimmed(rawJoined)
            }
        } else {
            var changed = false
            for id in candidateIDs {
                if entryIDs.remove(id) != nil {
                    changed = true
                }
            }
            if changed {
                entries.removeAll { candidateIDs.contains($0.id) }
            }
            if !fetchedByID.isEmpty {
                for entry in fetched {
                    entries.append(entry)
                    entryIDs.insert(entry.id)
                }
                entries.sort(by: Entry.precedes)
                changed = true
            }
            if changed {
                rawJoined = entries.map(\.text).joined(separator: " ")
                text = Self.trimmed(rawJoined)
            }
        }

        self.upperBound = upperBound
        lastChangeSeq = changeSeq
        lastWordGeneration = wordGeneration
        incrementalUpdateCount += 1
    }

    /// O(whitespace at edges) scalar trim matching Foundation's `.whitespacesAndNewlines`; zero-copy when already trimmed.
    fileprivate static func trimmed(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        let scalars = value.unicodeScalars
        var start = scalars.startIndex
        while start < scalars.endIndex && CharacterSet.whitespacesAndNewlines.contains(scalars[start]) {
            scalars.formIndex(after: &start)
        }
        var end = scalars.endIndex
        while end > start {
            let prev = scalars.index(before: end)
            if CharacterSet.whitespacesAndNewlines.contains(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        if start == scalars.startIndex && end == scalars.endIndex { return value }
        return String(scalars[start..<end])
    }
}

/// Dictation attempts saved for force-quit recovery, and the recognized speech recovery offers in their place.
/// `TranscriptStore` calls these with its connection; no raw audio is read or written.
enum DictationRecoveryRows {
    static func save(_ db: SQLiteConnection, _ attempt: DictationAttempt) throws {
        guard !attempt.id.isEmpty, !attempt.sessionID.isEmpty,
              attempt.startedAt.timeIntervalSince1970.isFinite,
              attempt.endedAt?.timeIntervalSince1970.isFinite ?? true,
              attempt.endedAt.map({ $0 >= attempt.startedAt }) ?? true,
              attempt.updatedAt.timeIntervalSince1970.isFinite,
              attempt.text.utf8.count <= 1_000_000 else {
            throw StoreError.invalid("Invalid dictation attempt")
        }
        try db.locked {
            let stmt = try db.prepare("INSERT INTO dictation_attempts(id,session_id,started_at,ended_at,text,state,has_gap,updated_at) VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET session_id=excluded.session_id,started_at=excluded.started_at,ended_at=excluded.ended_at,text=excluded.text,state=excluded.state,has_gap=excluded.has_gap,updated_at=excluded.updated_at")
            defer { sqlite3_finalize(stmt) }
            db.bind(attempt.id, to: 1, in: stmt); db.bind(attempt.sessionID, to: 2, in: stmt)
            sqlite3_bind_double(stmt, 3, attempt.startedAt.timeIntervalSince1970)
            if let endedAt = attempt.endedAt { sqlite3_bind_double(stmt, 4, endedAt.timeIntervalSince1970) }
            else { sqlite3_bind_null(stmt, 4) }
            db.bind(attempt.text, to: 5, in: stmt); db.bind(attempt.state.rawValue, to: 6, in: stmt)
            sqlite3_bind_int(stmt, 7, attempt.hasGap ? 1 : 0)
            sqlite3_bind_double(stmt, 8, attempt.updatedAt.timeIntervalSince1970)
            try db.finish(stmt)
        }
    }

    static func latestRecoverable(_ db: SQLiteConnection) throws -> DictationAttempt? {
        try db.locked {
            let stmt = try db.prepare("SELECT id,session_id,started_at,ended_at,text,state,has_gap,updated_at FROM dictation_attempts WHERE state IN ('capturing','recognizing','ready','deliveryFailed','deliveryUnverified') AND length(trim(text)) > 0 ORDER BY updated_at DESC,id DESC LIMIT 1")
            defer { sqlite3_finalize(stmt) }
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW, let state = db.column(stmt, 5).flatMap(DictationAttempt.State.init(rawValue:)) else { throw db.error() }
            return DictationAttempt(id: db.column(stmt, 0)!, sessionID: db.column(stmt, 1)!,
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                endedAt: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
                text: db.column(stmt, 4)!, state: state,
                hasGap: sqlite3_column_int(stmt, 6) != 0,
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)))
        }
    }

    static func finalizeInterrupted(_ db: SQLiteConnection, converting: (String) -> String) throws {
        try db.locked {
            let select = try db.prepare("SELECT id,text FROM dictation_attempts WHERE state IN ('capturing','recognizing')")
            defer { sqlite3_finalize(select) }
            var interrupted: [(id: String, text: String)] = []
            while true {
                let status = sqlite3_step(select)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw db.error() }
                interrupted.append((db.column(select, 0)!, db.column(select, 1)!))
            }
            for attempt in interrupted {
                let update = try db.prepare("UPDATE dictation_attempts SET text=?,state='deliveryFailed',has_gap=1,ended_at=COALESCE(ended_at,updated_at) WHERE id=?")
                defer { sqlite3_finalize(update) }
                db.bind(converting(attempt.text), to: 1, in: update)
                db.bind(attempt.id, to: 2, in: update)
                try db.finish(update)
            }
        }
    }

    /// Single-query recovery text over `(lowerBound, upperBound)` using `transcript_ambient_end` and a LEFT JOIN over `transcript_words`.
    static func recoveryText(_ db: SQLiteConnection, from lowerBound: Date, through upperBound: Date) throws -> String {
        guard lowerBound.timeIntervalSince1970.isFinite, upperBound.timeIntervalSince1970.isFinite,
              upperBound >= lowerBound else { throw StoreError.invalid("Invalid recovery window") }
        return try db.locked {
            let entries = try fetchFullEntries(db, lower: lowerBound.timeIntervalSince1970, upper: upperBound.timeIntervalSince1970)
            return RecoveryTextWindow.trimmed(entries.map(\.text).joined(separator: " "))
        }
    }

    /// Incrementally advances `window` through `upperBound`. Caller holds `db.locked`.
    /// `wordUpdatedIDs` is `nil` if the caller's word-mutation ring overflowed, forcing a full single-query rebuild.
    static func updateWindowLocked(
        _ db: SQLiteConnection,
        window: inout RecoveryTextWindow,
        through upperBound: Date,
        wordMutationGeneration: UInt64,
        wordUpdatedIDs: Set<String>?
    ) throws -> String {
        let lower = window.lowerBound.timeIntervalSince1970
        let upper = upperBound.timeIntervalSince1970
        guard lower.isFinite, upper.isFinite, upper >= lower else {
            throw StoreError.invalid("Invalid recovery window")
        }

        let (head, hasDeletion) = try changeFeedStatus(db, since: window.initialized ? window.lastChangeSeq : 0)
        let needsRebuild: Bool
        if !window.initialized || upper < window.upperBound.timeIntervalSince1970 || wordUpdatedIDs == nil {
            needsRebuild = true
        } else if head > window.lastChangeSeq {
            needsRebuild = hasDeletion
        } else {
            needsRebuild = false
        }

        if needsRebuild {
            let entries = try fetchFullEntries(db, lower: lower, upper: upper)
            window.setFullEntries(entries, upperBound: upperBound, changeSeq: head, wordGeneration: wordMutationGeneration)
            return window.text
        }

        let previousUpper = window.upperBound.timeIntervalSince1970
        if head == window.lastChangeSeq && upper == previousUpper && wordMutationGeneration == window.lastWordGeneration {
            window.incrementalUpdateCount += 1
            return window.text
        }

        var candidateIDs = wordUpdatedIDs ?? []
        if head > window.lastChangeSeq {
            let stmt = try db.prepare("SELECT transcript_id FROM transcript_changes WHERE seq > ?1")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, window.lastChangeSeq)
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw db.error() }
                candidateIDs.insert(db.column(stmt, 0)!)
            }
        }
        if upper > previousUpper {
            let stmt = try db.prepare("""
                SELECT t.id FROM transcripts t
                WHERE t.mode = 'ambient'
                  AND (t.started_at + t.end_seconds) > ?1
                  AND (t.started_at + t.start_seconds) < ?2
                """)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, previousUpper)
            sqlite3_bind_double(stmt, 2, upper)
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw db.error() }
                candidateIDs.insert(db.column(stmt, 0)!)
            }
        }

        if candidateIDs.isEmpty {
            window.applyDelta(candidateIDs: [], fetched: [], upperBound: upperBound, changeSeq: head, wordGeneration: wordMutationGeneration)
            return window.text
        }

        let fetched = try fetchEntriesForIDs(db, ids: Array(candidateIDs), lower: lower, upper: upper)
        window.applyDelta(candidateIDs: candidateIDs, fetched: fetched, upperBound: upperBound, changeSeq: head, wordGeneration: wordMutationGeneration)
        return window.text
    }

    private static func changeFeedStatus(_ db: SQLiteConnection, since seq: Int64) throws -> (head: Int64, hasDeletion: Bool) {
        let stmt = try db.prepare("""
            SELECT COALESCE((SELECT seq FROM sqlite_sequence WHERE name = 'transcript_changes'), 0),
                   EXISTS(SELECT 1 FROM transcript_deletions WHERE seq > ?1)
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, seq)
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw db.error() }
        return (sqlite3_column_int64(stmt, 0), sqlite3_column_int(stmt, 1) != 0)
    }

    private static func fetchFullEntries(_ db: SQLiteConnection, lower: Double, upper: Double) throws -> [RecoveryTextWindow.Entry] {
        // Unary '+' on the ORDER BY expression keeps SQLite on `transcript_ambient_end` ((started_at + end_seconds) > ?1)
        // instead of scanning the entire prior history via `transcript_absolute_time` to avoid sorting the active window.
        let stmt = try db.prepare("""
            SELECT t.id, (t.started_at + t.start_seconds), COALESCE(r.text, t.text),
                   EXISTS(SELECT 1 FROM transcript_words e WHERE e.transcript_id = t.id) AS has_words,
                   w.word
            FROM transcripts t
            LEFT JOIN transcript_readable r ON r.transcript_id = t.id
            LEFT JOIN transcript_words w
              ON w.transcript_id = t.id
              AND (t.started_at + w.end_seconds) > ?1
              AND (t.started_at + w.start_seconds) < ?2
            WHERE t.mode = 'ambient'
              AND (t.started_at + t.end_seconds) > ?1
              AND (t.started_at + t.start_seconds) < ?2
            ORDER BY +(t.started_at + t.start_seconds), t.id, w.position
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, lower)
        sqlite3_bind_double(stmt, 2, upper)
        return try collectEntries(db, stmt: stmt)
    }

    private static func fetchEntriesForIDs(_ db: SQLiteConnection, ids: [String], lower: Double, upper: Double) throws -> [RecoveryTextWindow.Entry] {
        var result: [RecoveryTextWindow.Entry] = []
        let chunkSize = 400
        var offset = 0
        while offset < ids.count {
            let chunk = Array(ids[offset..<min(offset + chunkSize, ids.count)])
            offset += chunk.count
            let placeholders = (0..<chunk.count).map { "?\(3 + $0)" }.joined(separator: ",")
            let stmt = try db.prepare("""
                SELECT t.id, (t.started_at + t.start_seconds), COALESCE(r.text, t.text),
                       EXISTS(SELECT 1 FROM transcript_words e WHERE e.transcript_id = t.id) AS has_words,
                       w.word
                FROM transcripts t
                LEFT JOIN transcript_readable r ON r.transcript_id = t.id
                LEFT JOIN transcript_words w
                  ON w.transcript_id = t.id
                  AND (t.started_at + w.end_seconds) > ?1
                  AND (t.started_at + w.start_seconds) < ?2
                WHERE t.id IN (\(placeholders))
                  AND t.mode = 'ambient'
                  AND (t.started_at + t.end_seconds) > ?1
                  AND (t.started_at + t.start_seconds) < ?2
                ORDER BY (t.started_at + t.start_seconds), t.id, w.position
                """)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, lower)
            sqlite3_bind_double(stmt, 2, upper)
            for (index, id) in chunk.enumerated() {
                db.bind(id, to: Int32(3 + index), in: stmt)
            }
            result.append(contentsOf: try collectEntries(db, stmt: stmt))
        }
        if ids.count > chunkSize {
            result.sort(by: RecoveryTextWindow.Entry.precedes)
        }
        return result
    }

    private static func collectEntries(_ db: SQLiteConnection, stmt: OpaquePointer) throws -> [RecoveryTextWindow.Entry] {
        var entries: [RecoveryTextWindow.Entry] = []
        var currentID: String?
        var currentStartTime: Double = 0
        var currentFallback: String = ""
        var currentHasWords = false
        var currentWords: [String] = []

        func flushCurrent() {
            guard let id = currentID else { return }
            if !currentWords.isEmpty {
                entries.append(.init(id: id, startTime: currentStartTime, text: currentWords.joined(separator: " ")))
            } else if !currentHasWords {
                entries.append(.init(id: id, startTime: currentStartTime, text: currentFallback))
            }
            currentWords.removeAll(keepingCapacity: true)
        }

        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw db.error() }
            let id = db.column(stmt, 0)!
            if id != currentID {
                flushCurrent()
                currentID = id
                currentStartTime = sqlite3_column_double(stmt, 1)
                currentFallback = db.column(stmt, 2)!
                currentHasWords = sqlite3_column_int(stmt, 3) != 0
            }
            if let word = db.column(stmt, 4) {
                currentWords.append(word)
            }
        }
        flushCurrent()
        return entries
    }
}
