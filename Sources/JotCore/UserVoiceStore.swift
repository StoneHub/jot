import Foundation

/// The user's own voice, kept in the encrypted transcripts database on the store's shared connection. Forgetting deletes
/// the row; labels already written into sessions stay.
public final class UserVoiceStore: @unchecked Sendable {
    let db: SQLiteConnection

    /// Shares `store`'s connection after `store` created the `user_voice` table.
    public init(sharing store: TranscriptStore) throws {
        db = store.db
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

    private func loadLocked() throws -> UserVoice? {
        guard let loaded = try db.queryOne("SELECT embedding,sample_count,held_seconds,updated_at FROM user_voice WHERE singleton = 1", map: { row -> UserVoice? in
            let embedding = SpeakerPassStore.floats(try row.blob(0))
            let sampleCount = try row.int(1)
            let heldSeconds = try row.double(2)
            let updatedAt = try row.date(3)
            guard sampleCount >= 1, heldSeconds >= 0, PeopleMatcher.normalized(embedding) != nil else { return nil }
            return UserVoice(embedding: embedding, sampleCount: sampleCount, heldSeconds: heldSeconds, updatedAt: updatedAt)
        }) else {
            return nil
        }
        return loaded
    }

    private func saveLocked(_ voice: UserVoice) throws {
        try db.run(
            """
            INSERT INTO user_voice(singleton,embedding,sample_count,held_seconds,updated_at) VALUES(1,?,?,?,?)
            ON CONFLICT(singleton) DO UPDATE SET
                embedding=excluded.embedding,
                sample_count=excluded.sample_count,
                held_seconds=excluded.held_seconds,
                updated_at=excluded.updated_at
            """,
            [.blob(SpeakerPassStore.blob(voice.embedding)), .int(voice.sampleCount), .double(voice.heldSeconds), .date(voice.updatedAt)]
        )
    }
}
