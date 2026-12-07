import Darwin
import Foundation
import SQLCipher

/// The user's own voice, kept in the encrypted transcripts database on a connection of its own. Forgetting deletes
/// the row; labels already written into sessions stay. Pre-upgrade installs migrate `you.json` once on first launch.
public final class UserVoiceStore: @unchecked Sendable {
    public enum LegacyMigration: Equatable, Sendable {
        case none
        case migrated
        case invalid
    }

    public static let fileName = "you.json"
    private let db: SQLiteConnection

    /// Opens after `store`, which created the `user_voice` table.
    public init(sharing store: TranscriptStore) throws {
        db = try SQLiteConnection(url: store.databaseURL, key: store.key)
    }

    public func load() -> UserVoice? {
        try? db.locked { try loadLocked() }
    }

    /// Folds one session's held voice into the average, weighted by the samples already held, and keeps it unit length.
    /// An embedding of another size than the stored one starts over, as a new speaker model would.
    @discardableResult
    public func learn(_ embedding: [Float], heldSeconds: Double, now: Date = Date()) throws -> UserVoice {
        guard let unit = PeopleMatcher.normalized(embedding) else { throw StoreError.invalid("A voice needs a finite, nonzero embedding") }
        guard heldSeconds > 0, heldSeconds.isFinite else { throw StoreError.invalid("A voice is learned from held speech") }
        return try db.locked {
            try db.transaction {
                let voice: UserVoice
                if let current = try loadLocked(), current.embedding.count == unit.count {
                    let count = Float(current.sampleCount)
                    guard let averaged = PeopleMatcher.normalized(zip(current.embedding, unit).map { ($0 * count + $1) / (count + 1) }) else {
                        throw StoreError.invalid("Embeddings cancel out")
                    }
                    voice = UserVoice(embedding: averaged, sampleCount: current.sampleCount + 1,
                                      heldSeconds: current.heldSeconds + heldSeconds, updatedAt: now)
                } else {
                    voice = UserVoice(embedding: unit, sampleCount: 1, heldSeconds: heldSeconds, updatedAt: now)
                }
                try saveLocked(voice)
                return voice
            }
        }
    }

    /// Forget. Labels already written into sessions stay, as they do for a person.
    public func forget() throws {
        try db.locked {
            try db.execute("DELETE FROM user_voice WHERE singleton = 1")
        }
    }

    /// Migrates a pre-upgrade plaintext `you.json` file into encrypted SQLite once, then removes `you.json`.
    /// Invalid or wrong-version files are left untouched so nothing is silently discarded.
    @discardableResult
    public func migrateLegacyFile(in directory: URL) throws -> LegacyMigration {
        let url = directory.appendingPathComponent(Self.fileName, isDirectory: false)
        var info = stat()
        if lstat(url.path, &info) != 0 {
            return errno == ENOENT ? .none : .invalid
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(UserVoice.self, from: data),
              decoded.version == UserVoice.currentVersion,
              decoded.sampleCount >= 1,
              decoded.heldSeconds.isFinite, decoded.heldSeconds >= 0,
              decoded.updatedAt.timeIntervalSince1970.isFinite,
              let unit = PeopleMatcher.normalized(decoded.embedding) else {
            return .invalid
        }
        let migratedVoice = UserVoice(
            embedding: unit,
            sampleCount: decoded.sampleCount,
            heldSeconds: decoded.heldSeconds,
            updatedAt: decoded.updatedAt
        )
        try db.locked {
            try db.transaction {
                if try loadLocked() == nil {
                    try saveLocked(migratedVoice)
                }
            }
            guard try loadLocked() != nil else {
                throw StoreError.database("Could not verify migrated user voice row.")
            }
        }
        try FileManager.default.removeItem(at: url)
        return .migrated
    }

    private func loadLocked() throws -> UserVoice? {
        let stmt = try db.prepare("SELECT embedding,sample_count,held_seconds,updated_at FROM user_voice WHERE singleton = 1")
        defer { sqlite3_finalize(stmt) }
        let status = sqlite3_step(stmt)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw db.error() }
        let embedding = SpeakerPassStore.floats(db.blob(stmt, 0))
        let sampleCount = Int(sqlite3_column_int64(stmt, 1))
        let heldSeconds = sqlite3_column_double(stmt, 2)
        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
        guard sampleCount >= 1, heldSeconds >= 0, PeopleMatcher.normalized(embedding) != nil else { return nil }
        return UserVoice(embedding: embedding, sampleCount: sampleCount, heldSeconds: heldSeconds, updatedAt: updatedAt)
    }

    private func saveLocked(_ voice: UserVoice) throws {
        let stmt = try db.prepare("""
            INSERT INTO user_voice(singleton,embedding,sample_count,held_seconds,updated_at) VALUES(1,?,?,?,?)
            ON CONFLICT(singleton) DO UPDATE SET
                embedding=excluded.embedding,
                sample_count=excluded.sample_count,
                held_seconds=excluded.held_seconds,
                updated_at=excluded.updated_at
            """)
        defer { sqlite3_finalize(stmt) }
        db.bind(SpeakerPassStore.blob(voice.embedding), to: 1, in: stmt)
        sqlite3_bind_int64(stmt, 2, Int64(voice.sampleCount))
        sqlite3_bind_double(stmt, 3, voice.heldSeconds)
        sqlite3_bind_double(stmt, 4, voice.updatedAt.timeIntervalSince1970)
        try db.finish(stmt)
    }
}
