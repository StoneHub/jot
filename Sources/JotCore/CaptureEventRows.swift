import Foundation

/// Capture lifecycle events, kept per session. They carry metadata only, never transcript text or audio.
/// `TranscriptStore` calls these with its connection and passes an already clamped limit.
enum CaptureEventRows {
    static func append(_ db: SQLiteConnection, _ event: CaptureEvent) throws {
        guard !event.id.isEmpty, !event.sessionID.isEmpty, !event.kind.isEmpty,
              event.kind.utf8.count <= 100, event.detail.utf8.count <= 2000,
              event.timestamp.timeIntervalSince1970.isFinite,
              event.durationSeconds.map({ $0.isFinite && $0 >= 0 }) ?? true else { throw StoreError.invalid("Invalid capture event fields") }
        try db.locked {
            try db.run(
                "INSERT INTO capture_events(id,session_id,timestamp,kind,detail,duration_seconds) VALUES(?,?,?,?,?,?)",
                [
                    .text(event.id),
                    .text(event.sessionID),
                    .date(event.timestamp),
                    .text(event.kind),
                    .text(event.detail),
                    .optionalDouble(event.durationSeconds),
                ]
            )
        }
    }

    static func events(_ db: SQLiteConnection, sessionID: String?, limit: Int, offset: Int) throws -> [CaptureEvent] {
        try db.locked {
            let clause = sessionID == nil ? "" : "WHERE session_id = ?"
            let params: [SQLiteValue] = (sessionID.map { [.text($0)] } ?? []) + [.int(limit), .int(max(0, offset))]
            return try db.query(
                "SELECT id,session_id,timestamp,kind,detail,duration_seconds FROM capture_events \(clause) ORDER BY timestamp DESC,id DESC LIMIT ? OFFSET ?",
                params
            ) { row in
                CaptureEvent(
                    id: try row.string(0),
                    sessionID: try row.string(1),
                    timestamp: try row.date(2),
                    kind: try row.string(3),
                    detail: try row.string(4),
                    durationSeconds: try row.optionalDouble(5)
                )
            }
        }
    }
}
