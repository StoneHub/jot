import Foundation

/// Per-session speaker names and the speaker each row was given.
/// `TranscriptStore` calls these with its connection; each takes the lock itself.
enum SpeakerLabelRows {
    static func label(_ db: SQLiteConnection, sessionID: String, speakerID: String, name: String) throws {
        guard !sessionID.isEmpty, !speakerID.isEmpty, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 200 else { throw StoreError.invalid("Session, speaker, and a name of at most 200 characters are required") }
        try db.locked {
            try db.run(
                "INSERT INTO speaker_labels(session_id,speaker_id,name) VALUES(?,?,?) ON CONFLICT(session_id,speaker_id) DO UPDATE SET name=excluded.name",
                [.text(sessionID), .text(speakerID), .text(name)]
            )
        }
    }

    static func labels(_ db: SQLiteConnection, sessionID: String) throws -> [String: String] {
        try db.locked {
            var result: [String: String] = [:]
            try db.forEach("SELECT speaker_id,name FROM speaker_labels WHERE session_id = ?", [.text(sessionID)]) { row in
                result[try row.string(0)] = try row.string(1)
            }
            return result
        }
    }

    static func replace(_ db: SQLiteConnection, sessionID: String, _ labels: [String: String]) throws {
        try db.locked {
            try db.transaction {
                var removed: [String] = []
                try db.forEach("SELECT speaker_id FROM speaker_labels WHERE session_id = ?", [.text(sessionID)]) { row in
                    let speaker = try row.string(0)
                    if labels[speaker] == nil { removed.append(speaker) }
                }
                if !removed.isEmpty {
                    try db.withStatement("DELETE FROM speaker_labels WHERE session_id = ? AND speaker_id = ?") { delete in
                        for speaker in removed {
                            try delete.run([.text(sessionID), .text(speaker)])
                        }
                    }
                }
                if !labels.isEmpty {
                    try db.withStatement("INSERT INTO speaker_labels(session_id,speaker_id,name) VALUES(?,?,?) ON CONFLICT(session_id,speaker_id) DO UPDATE SET name=excluded.name") { insert in
                        for (speakerID, name) in labels {
                            try insert.run([.text(sessionID), .text(speakerID), .text(name)])
                        }
                    }
                }
            }
        }
    }

    static func speakerIDs(_ db: SQLiteConnection, sessionID: String) throws -> [String: String] {
        try db.locked {
            var result: [String: String] = [:]
            try db.forEach("SELECT id,speaker_id FROM transcripts WHERE session_id = ? AND speaker_id IS NOT NULL", [.text(sessionID)]) { row in
                result[try row.string(0)] = try row.string(1)
            }
            return result
        }
    }
}
