import Foundation

/// Voices the user asked Jot to remember, kept in the transcripts database on the store's shared connection. Deleting a person forgets the voice; session labels already written stay.
public final class PeopleStore: @unchecked Sendable {
    let db: SQLiteConnection

    /// Shares `store`'s connection after `store` created the table.
    public init(sharing store: TranscriptStore) throws {
        db = store.db
    }

    public func list() throws -> [Person] {
        try db.locked {
            try db.query("SELECT id,name,embedding,sample_count,created_at,updated_at FROM people ORDER BY name COLLATE NOCASE, created_at") { row in
                Person(
                    id: try row.string(0),
                    name: try row.string(1),
                    embedding: SpeakerPassStore.floats(try row.blob(2)),
                    sampleCount: try row.int(3),
                    createdAt: try row.date(4),
                    updatedAt: try row.date(5)
                )
            }
        }
    }

    @discardableResult
    public func add(name: String, embedding: [Float], now: Date = Date()) throws -> Person {
        let trimmed = try Self.validName(name)
        guard let unit = PeopleMatcher.normalized(embedding) else { throw StoreError.invalid("A voice needs a finite, nonzero embedding") }
        let person = Person(id: UUID().uuidString, name: trimmed, embedding: unit, sampleCount: 1, createdAt: now, updatedAt: now)
        try db.locked {
            try db.run(
                "INSERT INTO people(id,name,embedding,sample_count,created_at,updated_at) VALUES(?,?,?,1,?,?)",
                [.text(person.id), .text(person.name), .blob(SpeakerPassStore.blob(unit)), .date(now), .date(now)]
            )
        }
        return person
    }

    public func rename(id: String, name: String) throws {
        let trimmed = try Self.validName(name)
        try db.locked {
            try db.run("UPDATE people SET name = ? WHERE id = ?", [.text(trimmed), .text(id)])
            guard db.changes == 1 else { throw StoreError.invalid("No person with that id") }
        }
    }

    public func delete(id: String) throws {
        try db.locked {
            try db.run("DELETE FROM people WHERE id = ?", [.text(id)])
            guard db.changes == 1 else { throw StoreError.invalid("No person with that id") }
        }
    }

    /// Folds one more voice sample into the stored average, weighted by how many it already holds, and keeps the result unit length.
    public func updateEmbedding(id: String, with embedding: [Float], now: Date = Date()) throws {
        guard let unit = PeopleMatcher.normalized(embedding) else { throw StoreError.invalid("A voice needs a finite, nonzero embedding") }
        try db.locked {
            try db.transaction {
                guard let current = try db.queryOne("SELECT embedding,sample_count FROM people WHERE id = ?", [.text(id)], map: {
                    (embedding: SpeakerPassStore.floats(try $0.blob(0)), count: Float(try $0.int64(1)))
                }) else {
                    throw StoreError.invalid("No person with that id")
                }
                guard current.embedding.count == unit.count else { throw StoreError.invalid("Embedding sizes differ") }
                guard let averaged = PeopleMatcher.normalized(zip(current.embedding, unit).map { ($0 * current.count + $1) / (current.count + 1) }) else {
                    throw StoreError.invalid("Embeddings cancel out")
                }
                try db.run(
                    "UPDATE people SET embedding = ?, sample_count = sample_count + 1, updated_at = ? WHERE id = ?",
                    [.blob(SpeakerPassStore.blob(averaged)), .date(now), .text(id)]
                )
            }
        }
    }

    private static func validName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else { throw StoreError.invalid("A name of at most 200 characters is required") }
        return trimmed
    }
}
