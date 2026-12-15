import Foundation

/// Speaker pass rows, kept in the transcripts database next to the session's text on the store's shared connection.
public final class SpeakerPassStore: @unchecked Sendable {
    public struct Speaker: Sendable, Equatable {
        public let speakerID: String
        public let embedding: [Float]
        public let durationSeconds: Double
    }
    public struct Segment: Sendable, Equatable {
        public let speakerID: String
        public let start: Double
        public let end: Double
    }
    let db: SQLiteConnection

    /// Shares `store`'s connection after `store` created the tables.
    public init(sharing store: TranscriptStore) throws {
        db = store.db
    }

    /// Replaces whatever an earlier pass stored for the session. A speaker's duration is the sum of its segments.
    public func replace(sessionID: String, result: SpeakerPassResult) throws {
        guard !sessionID.isEmpty, result.segments.allSatisfy({ !$0.speaker.isEmpty && $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start }),
              result.speakers.allSatisfy({ !$0.key.isEmpty && !$0.value.isEmpty && $0.value.allSatisfy(\.isFinite) }) else { throw StoreError.invalid("Invalid speaker pass fields") }
        var durations: [String: Double] = [:]
        for segment in result.segments { durations[segment.speaker, default: 0] += segment.end - segment.start }
        try db.locked {
            try db.transaction {
                for table in ["session_speakers", "session_segments"] {
                    try db.run("DELETE FROM \(table) WHERE session_id = ?", [.text(sessionID)])
                }
                try db.withStatement("INSERT INTO session_speakers(session_id,speaker_id,embedding,duration_seconds) VALUES(?,?,?,?)") { stmt in
                    for (speaker, embedding) in result.speakers.sorted(by: { $0.key < $1.key }) {
                        try stmt.run([.text(sessionID), .text(speaker), .blob(Self.blob(embedding)), .double(durations[speaker] ?? 0)])
                    }
                }
                try db.withStatement("INSERT INTO session_segments(session_id,speaker_id,start_seconds,end_seconds) VALUES(?,?,?,?)") { stmt in
                    for segment in result.segments {
                        try stmt.run([.text(sessionID), .text(segment.speaker), .double(segment.start), .double(segment.end)])
                    }
                }
            }
        }
    }

    public func speakers(sessionID: String) throws -> [Speaker] {
        try db.locked {
            try db.query(
                "SELECT speaker_id,embedding,duration_seconds FROM session_speakers WHERE session_id = ? ORDER BY speaker_id",
                [.text(sessionID)]
            ) { row in
                Speaker(speakerID: try row.string(0), embedding: Self.floats(try row.blob(1)), durationSeconds: try row.double(2))
            }
        }
    }

    public func segments(sessionID: String) throws -> [Segment] {
        try db.locked {
            try db.query(
                "SELECT speaker_id,start_seconds,end_seconds FROM session_segments WHERE session_id = ? ORDER BY start_seconds,end_seconds,speaker_id",
                [.text(sessionID)]
            ) { row in
                Segment(speakerID: try row.string(0), start: try row.double(1), end: try row.double(2))
            }
        }
    }

    static func blob(_ embedding: [Float]) -> Data {
        var bytes = Data(capacity: embedding.count * 4)
        for value in embedding { withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
        return bytes
    }

    static func floats(_ data: Data) -> [Float] {
        stride(from: 0, to: data.count - data.count % 4, by: 4).map { offset in
            Float(bitPattern: UInt32(littleEndian: data[offset..<offset + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
        }
    }
}
