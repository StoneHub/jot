import Foundation

/// All database access is serialized by the connection's lock. No raw audio is stored.
/// The file is encrypted with SQLCipher under `key`; a plaintext file from an earlier build is encrypted in place, once, before it is read.
public final class TranscriptStore: @unchecked Sendable {
    /// The earliest persisted format this build migrates forward from.
    static let minimumSupportedFormat: Int64 = 7
    /// The format this build reads and writes, kept in the file's `PRAGMA user_version`: format 8's schema in an encrypted file.
    static let format: Int64 = 9
    /// The plaintext formats earlier builds wrote, which the one-time encryption accepts.
    static let plaintextFormats: Set<Int64> = [7, 8]
    /// Formats accepted on an encrypted file (7 and 8 can appear if a crash interrupted migration right after encryption).
    static let supportedFormats: Set<Int64> = [7, 8, 9]

    /// One explicit, ordered version transition applied inside the startup migration transaction.
    struct Migration: Sendable {
        let fromVersion: Int64
        let toVersion: Int64
        let name: String
        let apply: @Sendable (SQLiteConnection) throws -> Void
    }

    /// Explicit version migration ladder from `minimumSupportedFormat` through `format`.
    static let migrations: [Migration] = [
        Migration(fromVersion: 7, toVersion: 8, name: "backfill-change-feed") { db in
            // Rows saved at format 7 join the change feed once, in spoken order. The triggers keep it current from then on.
            try db.execute("INSERT INTO transcript_changes(transcript_id) SELECT t.id FROM transcripts t WHERE NOT EXISTS (SELECT 1 FROM transcript_changes c WHERE c.transcript_id = t.id) ORDER BY (t.started_at + t.start_seconds), t.id")
        },
        Migration(fromVersion: 8, toVersion: 9, name: "commit-encrypted-format-9") { db in
            try db.execute("PRAGMA user_version=\(TranscriptStore.format)")
        },
    ]

    let db: SQLiteConnection
    let databaseURL: URL
    let key: StoreKey
    public let generation: String
    public var tuningAudioKey: AudioEncryptionKey { .derived(from: key, purpose: "jot.tuning-audio.v1") }
    /// Protected by `db.locked`: tracks recent `appendWords` batches so incremental recovery windows
    /// re-evaluate any transcript row that receives word evidence after an earlier read.
    private var wordMutationGeneration: UInt64 = 0
    private var recentWordMutations: [(generation: UInt64, ids: Set<String>)] = []
    private static let maxTrackedWordMutations = 64

    static func unsupported(_ version: Int64) -> StoreError {
        .invalid("Saved history is in unsupported format \(version). This version of Jot reads formats \(Self.minimumSupportedFormat) through \(Self.format). Your history has been preserved; open it with a compatible version of Jot.")
    }

    /// True when `directory` holds a database this build cannot read without its key: not a plaintext file of an earlier build and not empty.
    public static func hasEncryptedDatabase(in directory: URL) throws -> Bool {
        let url = directory.appendingPathComponent("transcripts.sqlite3")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path), ((attributes[.size] as? NSNumber)?.int64Value ?? 0) > 0 else { return false }
        return try !StoreEncryption.isPlaintext(url)
    }

    /// `key` unlocks the file; the app passes the keychain's (`StoreKeyStore`), disposable stores pass `.scratch`.
    public init(directory: URL, key: StoreKey) throws {
        try preparePrivateDirectory(directory)
        databaseURL = directory.appendingPathComponent("transcripts.sqlite3")
        self.key = key
        let exists = FileManager.default.fileExists(atPath: databaseURL.path)
        if exists {
            let attributes = try FileManager.default.attributesOfItem(atPath: databaseURL.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                throw StoreError.invalid("Transcript database must be a regular file owned by this user")
            }
        }
        // Inspect an existing file before chmod, WAL setup, schema writes, or a checkpoint.
        // SQLite's read-only connection includes committed WAL frames; reading just the
        // main file's header could mistake an older header for the current format.
        // A plaintext file is encrypted first, in place, keeping its format for the steps below.
        let version: Int64
        let isFresh: Bool
        if exists {
            if try StoreEncryption.isPlaintext(databaseURL) { try StoreEncryption.encrypt(databaseURL, key: key) }
            let inspection = try SQLiteConnection(url: databaseURL, key: key, readOnly: true)
            defer { inspection.close() }
            version = try Self.unlocked { try inspection.integer("PRAGMA user_version") }
            let empty = try inspection.integer("SELECT COUNT(*) FROM sqlite_master") == 0
            guard empty || Self.supportedFormats.contains(version) else { throw Self.unsupported(version) }
            isFresh = empty
        } else {
            version = 0
            isFresh = true
        }
        let connection = try SQLiteConnection(url: databaseURL, key: key)
        db = connection
        // Schema, version migrations and format commit together. Run one by one, a crash after the tables
        // but before the format left a version-0 file that every later launch refused.
        try Self.migrate(connection, from: version, isFresh: isFresh)
        guard let generation = try connection.queryOne(
            "SELECT generation FROM transcript_feed_identity WHERE singleton = 1",
            map: { try $0.string(0) }
        ) else {
            throw StoreError.database("Missing transcript feed identity")
        }
        self.generation = generation
    }

    private static func migrate(_ connection: SQLiteConnection, from initialVersion: Int64, isFresh: Bool) throws {
        try connection.transaction {
            try connection.execute(Self.schema)
            try connection.execute(TranscriptChangeFeed.schema)
            try SessionSummaryRows.prepare(connection)
            if isFresh {
                try connection.execute("PRAGMA user_version=\(Self.format)")
            } else {
                var current = initialVersion
                for step in Self.migrations where step.fromVersion == current {
                    try step.apply(connection)
                    current = step.toVersion
                }
                guard current == Self.format else { throw Self.unsupported(initialVersion) }
            }
            try TranscriptChangeFeed.pruneDeletions(connection)
        }
    }

    /// The first read of an encrypted file says "file is not a database" when the key is wrong; the person needs to hear about the key, not SQLite.
    private static func unlocked<T>(_ read: () throws -> T) throws -> T {
        do { return try read() } catch StoreError.database(let message) where message.localizedCaseInsensitiveContains("not a database") {
            throw StoreError.invalid("Saved history could not be unlocked with the history key in this Mac's keychain. If the history was copied from another Mac, enter that Mac's history key in Settings → Privacy, then reopen Jot. Your history has been preserved.")
        }
    }

    /// The files whose sizes contribute to local storage diagnostics.
    static func files(of databaseURL: URL) -> [String] {
        [databaseURL.path + "-wal", databaseURL.path + "-shm", databaseURL.path]
    }

    /// Every table and index. Opening an existing database changes nothing, since each statement is IF NOT EXISTS; additive format-9 tables and indexes (such as usage_counters, user_voice, or transcript_dictation_time) need no format change, because older builds of the same format ignore them. SpeakerPassStore, PeopleStore and UserVoiceStore share this store's connection.
    /// A session speaker's embedding is 256 Float32 little-endian, the size WeSpeaker produces, and its duration is that speaker's total speech in the session. A person's embedding is the same kind of vector at unit length, and sample_count is how many were averaged into it.
    static let schema = """
        CREATE TABLE IF NOT EXISTS transcripts (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, started_at REAL NOT NULL, start_seconds REAL NOT NULL, end_seconds REAL NOT NULL, text TEXT NOT NULL, speaker_id TEXT, mode TEXT NOT NULL CHECK(mode IN ('ambient','dictation')));
        CREATE INDEX IF NOT EXISTS transcript_absolute_time ON transcripts((started_at + start_seconds) DESC, id DESC);
        CREATE INDEX IF NOT EXISTS transcript_session_time ON transcripts(session_id, (started_at + start_seconds), id);
        CREATE INDEX IF NOT EXISTS transcript_ambient_end ON transcripts((started_at + end_seconds)) WHERE mode = 'ambient';
        CREATE INDEX IF NOT EXISTS transcript_dictation_time ON transcripts((started_at + start_seconds) DESC, id DESC) WHERE mode = 'dictation';
        CREATE TABLE IF NOT EXISTS speaker_labels (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY(session_id,speaker_id));
        CREATE TABLE IF NOT EXISTS capture_events (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, timestamp REAL NOT NULL, kind TEXT NOT NULL, detail TEXT NOT NULL, duration_seconds REAL CHECK(duration_seconds >= 0));
        CREATE INDEX IF NOT EXISTS capture_event_time ON capture_events(timestamp DESC,id DESC);
        CREATE INDEX IF NOT EXISTS capture_event_session_time ON capture_events(session_id,timestamp DESC,id DESC);
        CREATE TABLE IF NOT EXISTS session_titles (session_id TEXT PRIMARY KEY, title TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS transcript_readable (transcript_id TEXT PRIMARY KEY REFERENCES transcripts(id) ON DELETE CASCADE, text TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS session_speakers (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, embedding BLOB NOT NULL, duration_seconds REAL NOT NULL CHECK(duration_seconds >= 0), PRIMARY KEY(session_id, speaker_id));
        CREATE TABLE IF NOT EXISTS session_segments (session_id TEXT NOT NULL, speaker_id TEXT NOT NULL, start_seconds REAL NOT NULL CHECK(start_seconds >= 0), end_seconds REAL NOT NULL CHECK(end_seconds >= start_seconds));
        CREATE INDEX IF NOT EXISTS session_segment_time ON session_segments(session_id, start_seconds);
        CREATE TABLE IF NOT EXISTS transcript_words (transcript_id TEXT NOT NULL REFERENCES transcripts(id) ON DELETE CASCADE, position INTEGER NOT NULL, word TEXT NOT NULL, start_seconds REAL NOT NULL, end_seconds REAL NOT NULL, p1 REAL, p2 REAL, p3 REAL, p4 REAL, PRIMARY KEY(transcript_id, position));
        CREATE TABLE IF NOT EXISTS dictation_attempts (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, started_at REAL NOT NULL, ended_at REAL, text TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('capturing','recognizing','ready','deliveryFailed','deliveryUnverified','delivered','discarded')), has_gap INTEGER NOT NULL DEFAULT 0, updated_at REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS dictation_attempt_state_time ON dictation_attempts(state, updated_at DESC);
        CREATE TABLE IF NOT EXISTS people (id TEXT PRIMARY KEY, name TEXT NOT NULL, embedding BLOB NOT NULL, sample_count INTEGER NOT NULL CHECK(sample_count >= 1), created_at REAL NOT NULL, updated_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS user_voice (singleton INTEGER PRIMARY KEY CHECK(singleton = 1), embedding BLOB NOT NULL, sample_count INTEGER NOT NULL CHECK(sample_count >= 1), held_seconds REAL NOT NULL CHECK(held_seconds >= 0), updated_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS usage_counters (day TEXT NOT NULL CHECK(length(day) = 10), name TEXT NOT NULL CHECK(length(name) <= 64), count INTEGER NOT NULL CHECK(count >= 0), PRIMARY KEY(day, name));
        """ + ClientCallRows.schema

    /// Omit the cursor to subscribe at the current head; explicit 0 replays retained history. Pass the returned generation alongside the numeric cursor to detect a rebuilt database even after its new head passes the old cursor. Legacy numeric cursors retain their behavior. Rows and tombstones share the page limit and sequence order; a session filter still advances over unrelated changes.
    public func changes(since cursor: Int64? = nil, generation expectedGeneration: String? = nil, sessionID: String? = nil, limit: Int = 50) throws -> TranscriptChanges {
        guard cursor == nil || cursor! >= 0 else { throw StoreError.invalid("Cursor must be a nonnegative integer") }
        guard expectedGeneration == nil || expectedGeneration?.isEmpty == false else { throw StoreError.invalid("Generation must be a nonempty string") }
        return try TranscriptChangeFeed.page(db, generation: generation, since: cursor, expectedGeneration: expectedGeneration, sessionID: sessionID, limit: clamp(limit))
    }

    public func append(_ transcript: Transcript) throws {
        guard !transcript.id.isEmpty, !transcript.sessionID.isEmpty,
              transcript.startSeconds.isFinite, transcript.endSeconds.isFinite,
              transcript.startedAt.timeIntervalSince1970.isFinite,
              transcript.startSeconds >= 0, transcript.endSeconds >= transcript.startSeconds,
              ["ambient", "dictation"].contains(transcript.mode),
              transcript.text.utf8.count <= 1_000_000 else { throw StoreError.invalid("Invalid transcript fields") }
        try db.locked { try TranscriptRows.insert(db, [transcript]) }
    }

    /// Saves delivery state and recognized text for force-quit recovery. Raw audio is
    /// intentionally never written by this API.
    public func saveDictationAttempt(_ attempt: DictationAttempt) throws {
        try DictationRecoveryRows.save(db, attempt)
    }

    public func latestRecoverableDictationAttempt() throws -> DictationAttempt? {
        try DictationRecoveryRows.latestRecoverable(db)
    }

    /// A process exit cannot recover unsaved raw audio, but already recognized text
    /// remains a retryable delivery instead of looking like an active capture forever.
    /// A hold saves the words as recognized, so `converting` turns them into the text
    /// to insert in the same update that ends the hold; no attempt is converted twice.
    public func finalizeInterruptedDictationAttempts(converting: (String) -> String) throws {
        try DictationRecoveryRows.finalizeInterrupted(db, converting: converting)
    }

    public func deleteDictationAttempt(id: String) throws {
        try db.locked {
            try deletion {
                try db.run("DELETE FROM dictation_attempts WHERE id = ?", [.text(id)])
            }
        }
    }

    /// Recognized speech overlapping an absolute time window, in spoken order. When
    /// word timing exists it clips at the word boundary; older rows are included whole
    /// rather than risking a missing edge.
    public func recoveryText(from lowerBound: Date, through upperBound: Date) throws -> String {
        try DictationRecoveryRows.recoveryText(db, from: lowerBound, through: upperBound)
    }

    /// Incrementally advances `window` through `upperBound`, scanning only newly changed or boundary-crossing rows.
    /// Automatically rebuilds in a single indexed query when rows are deleted, relabeled/split, or `upperBound` moves backward.
    @discardableResult
    public func updateRecoveryText(_ window: inout RecoveryTextWindow, through upperBound: Date) throws -> String {
        try db.locked {
            let ids = wordUpdatedIDsLocked(since: window.lastWordGeneration)
            return try DictationRecoveryRows.updateWindowLocked(
                db, window: &window, through: upperBound,
                wordMutationGeneration: wordMutationGeneration,
                wordUpdatedIDs: ids
            )
        }
    }

    /// Caller holds `db.locked`. Returns nil if the word-mutation ring overflowed since `since`.
    private func wordUpdatedIDsLocked(since previousGeneration: UInt64) -> Set<String>? {
        guard wordMutationGeneration != previousGeneration else { return [] }
        if wordMutationGeneration < previousGeneration { return nil }
        if let oldest = recentWordMutations.first?.generation, previousGeneration + 1 < oldest {
            return nil
        }
        var ids = Set<String>()
        for entry in recentWordMutations where entry.generation > previousGeneration {
            ids.formUnion(entry.ids)
        }
        return ids
    }

    /// Relabels one finished session's ambient rows from one speaker per stored word. A row whose words keep one speaker keeps its id and cleaned text and takes that speaker; a row whose speaker changes inside it is replaced by one row per speaker, each with its words and its share of the cleaned text. Speaker names, the title, and events stay. `speakers` runs without the lock. The plan is written in batches, releasing the lock between them so a reader never waits long: a reader can see a partly relabeled session, but every row is consistent. False when the session has no stored words: it was deleted, or recorded before words were kept.
    @discardableResult
    public func relabelSession(_ id: String, speakers: ([StoredWord]) -> [String?]) throws -> Bool {
        try SessionRelabel.run(db, sessionID: id, speakers: speakers)
    }

    /// Cleaned text by row id, for one session's rows that have it.
    public func readableTexts(sessionID: String) throws -> [String: String] {
        try ReadableTextRows.texts(db, sessionID: sessionID)
    }

    /// A phrase may remove all the filler from one constituent row. Apply the
    /// complete edit atomically, only if every original row still exists unchanged.
    @discardableResult public func setReadablePhrase(_ texts: [String], for sources: [Transcript]) throws -> Bool {
        try ReadableTextRows.setPhrase(db, texts, for: sources)
    }

    /// The words one inference block produced, in one transaction. Each word must belong to a saved transcript; positions and start times must ascend within a transcript.
    public func appendWords(_ words: [StoredWord]) throws {
        guard words.count <= 20_000 else { throw StoreError.invalid("Too many words in one batch") }
        try StoredWordRows.validate(words)
        guard !words.isEmpty else { return }
        let ids = Set(words.map(\.transcriptID))
        try db.locked {
            try db.transaction { try StoredWordRows.insert(db, words) }
            wordMutationGeneration &+= 1
            recentWordMutations.append((generation: wordMutationGeneration, ids: ids))
            if recentWordMutations.count > Self.maxTrackedWordMutations {
                recentWordMutations.removeFirst(recentWordMutations.count - Self.maxTrackedWordMutations)
            }
        }
    }

    /// Every stored word of one session in time order, the input for regrouping or a later speaker pass.
    public func words(sessionID: String) throws -> [StoredWord] {
        try StoredWordRows.words(db, sessionID: sessionID)
    }

    /// Pass mode "dictation" or "ambient" to read one kind of row; nil reads both.
    public func search(_ query: String, mode: String? = nil, limit: Int = 50, offset: Int = 0) throws -> [Transcript] {
        try db.locked {
            let escaped = query.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
            return try rows(where: "WHERE COALESCE(r.text,t.text) LIKE ? ESCAPE '\\'" + modeClause(mode), params: [.text("%" + escaped + "%")], limit: clamp(limit), offset: offset)
        }
    }

    public func appendEvent(_ event: CaptureEvent) throws {
        try CaptureEventRows.append(db, event)
    }

    public func events(sessionID: String? = nil, limit: Int = 50, offset: Int = 0) throws -> [CaptureEvent] {
        try CaptureEventRows.events(db, sessionID: sessionID, limit: clamp(limit), offset: offset)
    }

    /// Bounded explicit-request context: recent dictation plus only the latest ambient session.
    /// Time predicates use the existing absolute-time index; the query never returns an entire session.
    /// Every row spoken in the last `window` seconds, dictation and ambient alike, with the title of the newest session among them.
    /// `userVoice`, when trusted, names the pass speakers in the window whose voice is the user's, so their rows take the
    /// user role even in a session with no dictation hold.
    public func suggestionContext(window: TimeInterval = 600, now: Date = Date(), userVoice: UserVoice? = nil) throws -> SuggestionContext {
        try db.locked {
            let cutoff = now.addingTimeInterval(-window).timeIntervalSince1970
            let clause = """
                WHERE (t.started_at + t.start_seconds) >= ?
                  AND (t.started_at + t.start_seconds) <= ?
                """
            let selected = try rows(where: clause, params: [.double(cutoff), .double(now.timeIntervalSince1970)], limit: 200, offset: 0)
            var title: String?
            if let session = selected.first(where: { $0.mode == "ambient" })?.sessionID {
                title = try db.queryOne("SELECT title FROM session_titles WHERE session_id = ?", [.text(session)], map: { try $0.string(0) })
            }
            var userSpeakers: Set<String> = []
            if let userVoice, userVoice.trusted {
                try db.withStatement("SELECT speaker_id,embedding FROM session_speakers WHERE session_id = ?") { stmt in
                    for session in Set(selected.filter { $0.mode == "ambient" }.map(\.sessionID)).sorted() {
                        try stmt.forEach([.text(session)]) { row in
                            if userVoice.matches(SpeakerPassStore.floats(try row.blob(1))) {
                                userSpeakers.insert(SuggestionContext.userSpeakerKey(session: session, speaker: try row.string(0)))
                            }
                        }
                    }
                }
            }
            return SuggestionContext(rows: selected, sessionTitle: title, userSpeakers: userSpeakers)
        }
    }

    /// Ambient rows from any session that started in the last `lookback`, newest first, with cleaned text and speaker
    /// labels, for `HeardSpeech.match`. One bounded query on the absolute-time index.
    public func heardRows(now: Date = Date(), lookback: TimeInterval = HeardSpeech.lookback,
                          limit: Int = HeardSpeech.candidateLimit) throws -> [Transcript] {
        try db.locked {
            let clause = """
                WHERE (t.started_at + t.start_seconds) >= ?
                  AND (t.started_at + t.start_seconds) <= ? AND t.mode = 'ambient'
                """
            return try rows(
                where: clause,
                params: [.double(now.addingTimeInterval(-lookback).timeIntervalSince1970), .double(now.timeIntervalSince1970)],
                limit: max(1, limit),
                offset: 0
            )
        }
    }

    /// Atomic readback of the selected rows only, including current cleaned text and speaker labels.
    public func suggestionRowsUnchanged(_ expected: [Transcript]) throws -> Bool {
        try db.locked {
            for row in expected {
                guard try rows(where: "WHERE t.id = ?", params: [.text(row.id)], limit: 1, offset: 0).first == row else { return false }
            }
            return true
        }
    }

    public func recent(mode: String? = nil, limit: Int = 50, offset: Int = 0) throws -> [Transcript] {
        try db.locked { try rows(where: modeWhereClause(mode), limit: clamp(limit), offset: offset) }
    }

    /// How many rows of one kind exist, for the sidebar counts; nil counts both kinds.
    public func count(mode: String? = nil) throws -> Int {
        try db.locked {
            Int(try db.integer("SELECT COUNT(*) FROM transcripts t" + modeWhereClause(mode)))
        }
    }

    private func modeClause(_ mode: String?) -> String {
        switch mode { case "dictation"?: return " AND t.mode = 'dictation'"; case "ambient"?: return " AND t.mode = 'ambient'"; default: return "" }
    }

    private func modeWhereClause(_ mode: String?) -> String {
        switch mode { case "dictation"?: return " WHERE t.mode = 'dictation'"; case "ambient"?: return " WHERE t.mode = 'ambient'"; default: return "" }
    }

    /// Every row of one session in spoken order (absolute start time, then id), for Live, Sessions, and export. One query on the session's time index. Unbounded, so an all-day session exports whole; the IPC server refuses a response over its frame limit rather than this read cutting the start off.
    public func session(id: String) throws -> [Transcript] {
        try db.locked { try rows(where: "WHERE t.session_id = ?", params: [.text(id)], limit: -1, offset: 0, oldestFirst: true) }
    }

    public func read(id: String) throws -> Transcript? {
        try db.locked { try rows(where: "WHERE t.id = ?", params: [.text(id)], limit: 1, offset: 0).first }
    }

    /// Reads any existing rows matching `ids` in a single query per batch, returning each unique matching row once in store order.
    public func read(ids: [String]) throws -> [Transcript] {
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else { return [] }
        return try db.locked {
            var result: [Transcript] = []
            let chunkSize = 400
            var offset = 0
            while offset < unique.count {
                let chunk = Array(unique[offset..<min(offset + chunkSize, unique.count)])
                offset += chunk.count
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = "\(Self.transcriptSelect) WHERE t.id IN (\(placeholders)) ORDER BY (t.started_at + t.start_seconds) DESC,t.id DESC"
                result.append(contentsOf: try db.query(sql, chunk.map(SQLiteValue.text), map: Self.transcript(from:)))
            }
            if unique.count > chunkSize {
                result.sort(by: LibraryRows.isNewer)
            }
            return result
        }
    }

    /// Ambient and meeting captures only. Each Fn dictation carries its own session id and belongs in History, not here.
    public func sessions(limit: Int = 50) throws -> [TranscriptSession] {
        try SessionSummaryRows.sessions(db, limit: clamp(limit))
    }

    /// One session by id with no list limit, so export still finds a session older than the newest 200. Ambient only, like sessions().
    public func sessionSummary(id: String) throws -> TranscriptSession? {
        try SessionSummaryRows.summary(db, id: id)
    }

    /// Reference full-SQL summary queries over `transcripts`, used by tests to assert exact parity with `session_summaries`.
    func fullSQLSessions(limit: Int = 50) throws -> [TranscriptSession] {
        try SessionSummaryRows.fullSQLSessions(db, limit: clamp(limit))
    }

    func fullSQLSessionSummary(id: String) throws -> TranscriptSession? {
        try SessionSummaryRows.fullSQLSummary(db, id: id)
    }

    /// A title names a session for the Sessions list and export file; an empty title removes it.
    public func setTitle(sessionID: String, title: String) throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        try db.locked {
            if trimmed.isEmpty {
                try db.run("DELETE FROM session_titles WHERE session_id = ?", [.text(sessionID)])
            } else {
                try db.run(
                    "INSERT INTO session_titles(session_id,title) VALUES(?,?) ON CONFLICT(session_id) DO UPDATE SET title=excluded.title",
                    [.text(sessionID), .text(String(trimmed.prefix(200)))]
                )
            }
        }
    }

    /// Labels are per session. The app remembers the voice behind a name through PeopleStore once the speaker pass has one.
    public func label(sessionID: String, speakerID: String, name: String) throws {
        try SpeakerLabelRows.label(db, sessionID: sessionID, speakerID: speakerID, name: name)
    }

    /// The names given so far in one session, by speaker id.
    public func labels(sessionID: String) throws -> [String: String] {
        try SpeakerLabelRows.labels(db, sessionID: sessionID)
    }

    /// Replaces one session's names with these in one transaction, so a reader never sees a name on two voices.
    public func replaceLabels(sessionID: String, _ labels: [String: String]) throws {
        try SpeakerLabelRows.replace(db, sessionID: sessionID, labels)
    }

    /// The speaker of each of one session's rows that has one, by row id.
    public func speakerIDs(sessionID: String) throws -> [String: String] {
        try SpeakerLabelRows.speakerIDs(db, sessionID: sessionID)
    }

    /// Clears the dictation rows History alone owns. Ambient rows belong to their session and are deleted from Sessions.
    public func clearHistory() throws {
        try db.locked {
            try deletion {
                try db.execute("DELETE FROM dictation_attempts")
                for table in ["session_titles", "speaker_labels", "capture_events", "session_speakers", "session_segments"] {
                    try db.execute("DELETE FROM \(table) WHERE session_id IN (SELECT session_id FROM transcripts WHERE mode = 'dictation') AND session_id NOT IN (SELECT session_id FROM transcripts WHERE mode = 'ambient')")
                }
                try db.execute("DELETE FROM transcripts WHERE mode = 'dictation'")
            }
        }
    }

    public func deleteSession(id: String) throws {
        try db.locked {
            try deletion {
                try db.run("DELETE FROM dictation_attempts WHERE session_id = ?", [.text(id)])
                for table in ["transcripts", "session_summaries", "session_titles", "speaker_labels", "capture_events", "session_speakers", "session_segments"] {
                    try db.run("DELETE FROM \(table) WHERE session_id = ?", [.text(id)])
                }
            }
        }
    }

    /// A displayed history card may contain several original rows.
    public func deleteTranscripts(ids: [String]) throws {
        let uniqueIDs = Set(ids)
        guard !uniqueIDs.isEmpty else { return }
        try db.locked {
            try deletion {
                var sessions = Set<String>()
                try db.withStatement("DELETE FROM dictation_attempts WHERE id = ?") { attempt in
                    try db.withStatement("SELECT session_id FROM transcripts WHERE id = ?") { find in
                        try db.withStatement("DELETE FROM transcripts WHERE id = ?") { remove in
                            for id in uniqueIDs {
                                try attempt.run([.text(id)])
                                if let session = try find.queryOne([.text(id)], map: { try $0.string(0) }) {
                                    sessions.insert(session)
                                }
                                try remove.run([.text(id)])
                            }
                        }
                    }
                }
                if !sessions.isEmpty {
                    for table in ["session_titles", "speaker_labels", "capture_events", "session_speakers", "session_segments"] {
                        try db.withStatement("DELETE FROM \(table) WHERE session_id = ? AND NOT EXISTS (SELECT 1 FROM transcripts WHERE session_id = ?)") { cleanup in
                            for session in sessions {
                                try cleanup.run([.text(session), .text(session)])
                            }
                        }
                    }
                }
            }
        }
    }

    private func deletion(_ body: () throws -> Void) throws {
        try db.transaction {
            try body()
            try TranscriptChangeFeed.pruneDeletions(db)
        }
        // Reclaim the WAL when no other reader holds it; deletion is already committed.
        try? db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    /// Reads only rows starting in the bounded local calendar window. The existing
    /// absolute-time index bounds the read; no history, capture, or schema is changed.
    public func activity(days: Int = 7, now: Date = Date(), calendar: Calendar = .current) throws -> ActivityReport {
        try ActivityQuery.report(db, days: days, now: now, calendar: calendar)
    }

    /// Adds one to each counter for the local day of `date`. Counters carry names only, never text, and history deletion leaves them.
    public func countUsage(_ counters: [UsageCounter], at date: Date = Date(), calendar: Calendar = .current) throws {
        try UsageCounterRows.add(db, counters, at: date, calendar: calendar)
    }

    /// Starts the usage counters over. Saved history is unchanged.
    public func resetUsage() throws {
        try UsageCounterRows.reset(db)
    }

    /// Counts one socket call for the local day of `date`. Deleting history leaves the counts; rows older than 90 days go.
    public func recordClientCall(_ call: ClientCall, at date: Date = Date(), calendar: Calendar = .current) throws {
        try ClientCallRows.record(db, call, at: date, calendar: calendar)
    }

    /// Which programs called which methods over the last `days` local days (1 to 90), most calls first.
    public func clientCalls(days: Int = 7, now: Date = Date(), calendar: Calendar = .current) throws -> [ClientCallSummary] {
        try ClientCallRows.summary(db, days: days, now: now, calendar: calendar)
    }

    /// Usage counts by local day key and name for days from `first` through `last`, both `yyyy-MM-dd`.
    public func usageCounts(from first: String, through last: String) throws -> [String: [String: Int]] {
        try db.locked { try UsageCounterRows.counts(db, days: [first, last]) }
    }

    /// Starts capturing SQLite statement, row, and VM-step counters on this store's connection.
    public func beginQueryMetrics() { db.beginQueryMetrics() }

    /// Stops capturing query metrics and returns the accumulated counts since `beginQueryMetrics()`.
    public func endQueryMetrics() -> SQLiteQueryMetrics { db.endQueryMetrics() }

    public func metrics() throws -> StoreMetrics {
        try db.locked {
            guard let counts = try db.queryOne("SELECT COUNT(*),COUNT(DISTINCT session_id) FROM transcripts", map: {
                (try $0.int(0), try $0.int(1))
            }) else {
                throw StoreError.database("Could not read store metrics")
            }
            var bytes: Int64 = 0
            for path in Self.files(of: databaseURL) {
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                bytes += (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            }
            return StoreMetrics(transcriptCount: counts.0, sessionCount: counts.1, databaseBytes: bytes)
        }
    }

    private static let transcriptSelect = "SELECT t.id,t.session_id,t.started_at,t.start_seconds,t.end_seconds,COALESCE(r.text,t.text),t.speaker_id,t.mode,l.name FROM transcripts t LEFT JOIN transcript_readable r ON r.transcript_id=t.id LEFT JOIN speaker_labels l ON t.session_id=l.session_id AND t.speaker_id=l.speaker_id"

    private static func transcript(from row: SQLiteRow) throws -> Transcript {
        Transcript(
            id: try row.string(0),
            sessionID: try row.string(1),
            startedAt: try row.date(2),
            startSeconds: try row.double(3),
            endSeconds: try row.double(4),
            text: try row.string(5),
            speakerID: try row.optionalString(6),
            mode: try row.string(7),
            speakerLabel: try row.optionalString(8)
        )
    }

    /// Newest first unless `oldestFirst`. A negative limit reads every matching row.
    private func rows(where clause: String = "", params: [SQLiteValue] = [], limit: Int, offset: Int, oldestFirst: Bool = false) throws -> [Transcript] {
        let order = oldestFirst ? "ASC" : "DESC"
        let trimmedClause = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        let whereSQL = trimmedClause.isEmpty ? "" : " \(trimmedClause)"
        let sql = "\(Self.transcriptSelect)\(whereSQL) ORDER BY (t.started_at + t.start_seconds) \(order),t.id \(order) LIMIT ? OFFSET ?"
        return try db.query(sql, params + [.int(limit), .int(max(0, offset))], map: Self.transcript(from:))
    }

    private func clamp(_ limit: Int) -> Int { max(1, min(200, limit)) }
}

/// Refuse symlinks and foreign ownership; only this user's processes may access the service data.
func preparePrivateDirectory(_ url: URL) throws {
    var info = stat()
    if lstat(url.path, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw StoreError.invalid("Service directory must be a directory owned by this user") }
    } else {
        guard errno == ENOENT else { throw StoreError.invalid("Cannot inspect service directory") }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    guard chmod(url.path, 0o700) == 0 else { throw StoreError.invalid("Cannot restrict service directory permissions") }
}
