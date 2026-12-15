import Foundation

/// The row insert shared by `append` and a relabel split.
enum TranscriptRows {
    /// Caller holds the lock; one statement serves every row.
    static func insert(_ db: SQLiteConnection, _ transcripts: [Transcript]) throws {
        try db.withStatement("INSERT INTO transcripts(id,session_id,started_at,start_seconds,end_seconds,text,speaker_id,mode) VALUES(?,?,?,?,?,?,?,?)") { stmt in
            for transcript in transcripts {
                try stmt.run([
                    .text(transcript.id),
                    .text(transcript.sessionID),
                    .date(transcript.startedAt),
                    .double(transcript.startSeconds),
                    .double(transcript.endSeconds),
                    .text(transcript.text),
                    .optionalText(transcript.speakerID),
                    .text(transcript.mode),
                ])
            }
        }
    }
}
