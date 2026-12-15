import Foundation

/// Cleaned text kept beside each transcript row. `TranscriptStore` calls these with its connection; a relabel split reuses `insert` inside its own transaction.
enum ReadableTextRows {
    static func texts(_ db: SQLiteConnection, sessionID: String) throws -> [String: String] {
        try db.locked {
            var result: [String: String] = [:]
            try db.forEach(
                "SELECT r.transcript_id,r.text FROM transcript_readable r JOIN transcripts t ON t.id = r.transcript_id WHERE t.session_id = ?",
                [.text(sessionID)]
            ) { row in
                result[try row.string(0)] = try row.optionalString(1) ?? ""
            }
            return result
        }
    }

    /// Caller holds the lock and the transaction.
    static func insert(_ db: SQLiteConnection, _ texts: [(transcriptID: String, text: String)]) throws {
        guard !texts.isEmpty else { return }
        try db.withStatement("INSERT INTO transcript_readable(transcript_id,text) VALUES(?,?)") { stmt in
            for readable in texts {
                try stmt.run([.text(readable.transcriptID), .text(readable.text)])
            }
        }
    }

    static func setPhrase(_ db: SQLiteConnection, _ texts: [String], for sources: [Transcript]) throws -> Bool {
        guard texts.count == sources.count, !sources.isEmpty,
              texts.reduce(0, { $0 + $1.utf8.count }) <= 1_000_000 else {
            throw StoreError.invalid("Invalid readable phrase")
        }
        return try db.locked {
            try db.transaction { () -> Bool in
                let allMatch = try db.withStatement("SELECT 1 FROM transcripts WHERE id=? AND text=?") { check in
                    for source in sources {
                        guard try check.queryOne([.text(source.id), .text(source.text)], map: { _ in true }) == true else {
                            return false
                        }
                    }
                    return true
                }
                guard allMatch else { return false }
                try db.withStatement("INSERT OR REPLACE INTO transcript_readable(transcript_id,text) VALUES(?,?)") { stmt in
                    for (source, text) in zip(sources, texts) {
                        try stmt.run([.text(source.id), .text(text)])
                    }
                }
                return true
            }
        }
    }
}
