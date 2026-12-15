import Foundation

/// Word timing and probabilities for each transcript row, the input to regrouping and the speaker pass.
/// `TranscriptStore` calls these with its connection; a relabel split reuses `validate` and `insert` inside its own transaction.
enum StoredWordRows {
    static func append(_ db: SQLiteConnection, _ words: [StoredWord]) throws {
        guard words.count <= 20_000 else { throw StoreError.invalid("Too many words in one batch") }
        try validate(words)
        try db.locked { try db.transaction { try insert(db, words) } }
    }

    static func words(_ db: SQLiteConnection, sessionID: String) throws -> [StoredWord] {
        try db.locked {
            try db.query(
                "SELECT w.transcript_id,w.position,w.word,w.start_seconds,w.end_seconds,w.p1,w.p2,w.p3,w.p4 FROM transcript_words w JOIN transcripts t ON t.id = w.transcript_id WHERE t.session_id = ? ORDER BY w.start_seconds,w.position",
                [.text(sessionID)]
            ) { row in
                var probabilities: [Float] = []
                for slot in Int32(5)..<9 {
                    guard let value = try row.optionalDouble(slot) else { break }
                    probabilities.append(Float(value))
                }
                return StoredWord(
                    transcriptID: try row.string(0),
                    position: try row.int(1),
                    word: try row.string(2),
                    startSeconds: try row.double(3),
                    endSeconds: try row.double(4),
                    probabilities: probabilities
                )
            }
        }
    }

    static func validate(_ words: [StoredWord]) throws {
        var previous: StoredWord?
        for word in words {
            guard !word.transcriptID.isEmpty, word.word.utf8.count <= 1_000, word.position >= 0,
                  word.startSeconds.isFinite, word.endSeconds.isFinite, word.startSeconds >= 0, word.endSeconds >= word.startSeconds,
                  word.probabilities.count <= 4, word.probabilities.allSatisfy(\.isFinite) else { throw StoreError.invalid("Invalid word fields") }
            if let previous, previous.transcriptID == word.transcriptID {
                guard word.position > previous.position, word.startSeconds >= previous.startSeconds else { throw StoreError.invalid("Words must ascend within a transcript") }
            }
            previous = word
        }
    }

    /// Caller holds the lock and the transaction; the words were validated already.
    static func insert(_ db: SQLiteConnection, _ words: [StoredWord]) throws {
        guard !words.isEmpty else { return }
        try db.withStatement("INSERT INTO transcript_words(transcript_id,position,word,start_seconds,end_seconds,p1,p2,p3,p4) VALUES(?,?,?,?,?,?,?,?,?)") { stmt in
            for word in words {
                var params: [SQLiteValue] = [
                    .text(word.transcriptID),
                    .int(word.position),
                    .text(word.word),
                    .double(word.startSeconds),
                    .double(word.endSeconds),
                ]
                for slot in 0..<4 {
                    if slot < word.probabilities.count {
                        params.append(.double(Double(word.probabilities[slot])))
                    } else {
                        params.append(.null)
                    }
                }
                try stmt.run(params)
            }
        }
    }
}
