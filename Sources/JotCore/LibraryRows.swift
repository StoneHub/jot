import Foundation

/// The newest rows and the Sessions list the screens show. A read takes them from the store in full; after that, each committed recognition block is folded in via `addCommitted` using a single batch read plus O(1) session summary lookups, and phrase cleanup updates text in place without re-reading the store. Any other edit to saved rows (a delete, a regroup, a speaker name, a title) reads them in full again.
public struct LibraryRows: Sendable {
    public static let recentLimit = 20
    public static let sessionLimit = 200

    public private(set) var recent: [Transcript] = []
    public private(set) var sessions: [TranscriptSession] = []
    /// False until a read succeeds, and again after a read or a fold fails; the next fold then reads in full.
    private var recentIsCurrent = false
    private var sessionsAreCurrent = false

    public init() {}

    /// The newest rows of either kind, as `TranscriptStore.recent` returns them.
    public mutating func readRecent(from store: TranscriptStore?) throws {
        recentIsCurrent = false
        recent = try store?.recent(limit: Self.recentLimit) ?? []
        recentIsCurrent = true
    }

    /// The ambient sessions, as `TranscriptStore.sessions` returns them.
    public mutating func readSessions(from store: TranscriptStore?) throws {
        sessionsAreCurrent = false
        sessions = try store?.sessions(limit: Self.sessionLimit) ?? []
        sessionsAreCurrent = true
    }

    /// Folds a committed block after an asynchronous read. Another snapshot may
    /// already include these ids, or cleanup may already have edited their text.
    /// Batch-reads only this block's unique rows and O(1) session summaries, then replaces by identity.
    public mutating func addCommitted(_ saved: [Transcript], savedTo store: TranscriptStore) throws {
        do {
            guard !saved.isEmpty else {
                if !recentIsCurrent { try readRecent(from: store) }
                if !sessionsAreCurrent { try readSessions(from: store) }
                return
            }
            var submittedIDs = Set<String>()
            let uniqueIDs = saved.map(\.id).filter { submittedIDs.insert($0).inserted }
            let committed = try store.read(ids: uniqueIDs)
            if recentIsCurrent {
                let committedIDs = Set(committed.map(\.id))
                let deletedFromFullRecent = recent.count >= Self.recentLimit &&
                    recent.contains { submittedIDs.contains($0.id) && !committedIDs.contains($0.id) }
                if deletedFromFullRecent {
                    try readRecent(from: store)
                } else {
                    recent = Self.newest(committed, merging: recent.filter { !submittedIDs.contains($0.id) }, limit: Self.recentLimit)
                }
            } else {
                try readRecent(from: store)
            }
            if !sessionsAreCurrent { try readSessions(from: store); return }
            let hadFullSessionList = sessions.count >= Self.sessionLimit
            var removedExistingSession = false
            var emptyAmbientSessions = Set<String>()
            var affectedSessions = Set<String>()
            for row in saved where row.mode == "ambient" { affectedSessions.insert(row.sessionID) }
            for row in committed where row.mode == "ambient" { affectedSessions.insert(row.sessionID) }
            for id in affectedSessions {
                let beforeCount = sessions.count
                sessions.removeAll { $0.sessionID == id }
                if let summary = try store.sessionSummary(id: id) {
                    sessions.append(summary)
                } else {
                    emptyAmbientSessions.insert(id)
                    if sessions.count < beforeCount {
                        removedExistingSession = true
                    }
                }
            }
            if !emptyAmbientSessions.isEmpty && recentIsCurrent {
                let hadMatchingRecent = recent.contains { $0.mode == "ambient" && emptyAmbientSessions.contains($0.sessionID) }
                if hadMatchingRecent {
                    if recent.count >= Self.recentLimit {
                        try readRecent(from: store)
                    } else {
                        recent.removeAll { $0.mode == "ambient" && emptyAmbientSessions.contains($0.sessionID) }
                    }
                }
            }
            if removedExistingSession && hadFullSessionList {
                try readSessions(from: store)
                return
            }
            sessions = Array(sessions.sorted {
                if $0.lastTranscriptAt != $1.lastTranscriptAt { return $0.lastTranscriptAt > $1.lastTranscriptAt }
                return $0.sessionID.utf8.lexicographicallyPrecedes($1.sessionID.utf8)
            }.prefix(Self.sessionLimit))
        } catch {
            recentIsCurrent = false; sessionsAreCurrent = false
            throw error
        }
    }

    /// Cleaned text a phrase has just saved, by row id. The rows keep their places; Sessions holds no text.
    public mutating func replace(texts: [String: String]) {
        recent = Self.replacing(texts, in: recent)
    }

    /// The newest `limit` of `rows` (already newest first) and `saved`, in the store's order: absolute start, then id, both descending.
    public static func newest(_ saved: [Transcript], merging rows: [Transcript], limit: Int) -> [Transcript] {
        let replaced = Set(saved.map(\.id))
        return Array((rows.filter { !replaced.contains($0.id) } + saved).sorted(by: isNewer).prefix(limit))
    }

    /// The store's row order: `(started_at + start_seconds) DESC, id DESC`, ids compared bytewise as SQLite does.
    public static func isNewer(_ a: Transcript, than b: Transcript) -> Bool {
        let first = a.startedAt.timeIntervalSince1970 + a.startSeconds, second = b.startedAt.timeIntervalSince1970 + b.startSeconds
        if first != second { return first > second }
        return b.id.utf8.lexicographicallyPrecedes(a.id.utf8)
    }

    public static func replacing(_ texts: [String: String], in rows: [Transcript]) -> [Transcript] {
        guard !texts.isEmpty else { return rows }
        return rows.map { row in
            guard let text = texts[row.id] else { return row }
            var cleaned = row; cleaned.text = text; return cleaned
        }
    }
}
