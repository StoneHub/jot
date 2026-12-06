import Foundation

/// One speaker's part of a conversation: who, for how long, and what share of the attributed speech. Live's speaker rail shows these.
public struct SpeakerShare: Equatable, Identifiable, Sendable {
    /// The name when the speaker has one, otherwise the speaker id, so two ids recognised as one person count together.
    public let id: String
    public let name: String
    public let seconds: Double
    /// 0 to 1, of the speech that has a speaker.
    public let share: Double
    /// Order of first appearance, from 0. It picks the speaker's color.
    public let slot: Int

    /// Nil for a row with no single speaker: unattributed speech and overlap.
    public static func key(_ row: Transcript) -> String? {
        if let label = row.speakerLabel, !label.isEmpty { return label }
        guard let speaker = row.speakerID, speaker != "overlap" else { return nil }
        return speaker
    }

    /// Every speaker in the rows, in order of first appearance.
    public static func shares(_ rows: [Transcript]) -> [SpeakerShare] {
        var order: [String] = [], seconds: [String: Double] = [:], names: [String: String] = [:]
        for row in rows {
            guard let key = key(row) else { continue }
            if seconds[key] == nil { order.append(key); names[key] = TranscriptExport.speakerName(row) }
            seconds[key, default: 0] += max(0, row.endSeconds - row.startSeconds)
        }
        let total = seconds.values.reduce(0, +)
        return order.enumerated().map { slot, key in
            SpeakerShare(id: key, name: names[key] ?? key, seconds: seconds[key] ?? 0,
                         share: total > 0 ? (seconds[key] ?? 0) / total : 1 / Double(order.count), slot: slot)
        }
    }
}
