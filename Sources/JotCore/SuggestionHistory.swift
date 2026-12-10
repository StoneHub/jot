import Foundation

/// Bounded in-memory ring buffer for suggestion diagnostics. Actor-isolated and thread-safe.
/// Replaces the previous SQLite-backed storage to cut ~300 LOC and eliminate disk I/O for telemetry.
public actor SuggestionHistory {
    public static let maximumRows = 200

    /// Entries in insertion order, oldest first. Capped at `maximumRows`.
    private var entries: [EntryRecord] = []

    private struct EntryRecord {
        let entry: SuggestionHistoryEntry
        var interrupted: Bool
    }

    public init() {}

    /// Upsert an entry by id. Only advances when the incoming revision is strictly higher.
    /// Evicts the oldest entry when the buffer exceeds `maximumRows`.
    public func save(_ entry: SuggestionHistoryEntry, now: Date = Date()) throws {
        try entry.validate()
        let payload = try JSONEncoder().encode(entry)
        guard payload.count <= 4096 else {
            throw StoreError.invalid("Suggestion diagnostics exceed 4 KiB")
        }

        if let index = entries.firstIndex(where: { $0.entry.id == entry.id }) {
            // Upsert: only advance if revision is higher.
            guard entry.revision > entries[index].entry.revision else { return }
            entries[index] = EntryRecord(entry: entry, interrupted: false)
        } else {
            entries.append(EntryRecord(entry: entry, interrupted: false))
            if entries.count > Self.maximumRows {
                entries.removeFirst()
            }
        }
    }

    /// Return the most recent entries sorted by `startedAt DESC, id DESC`, limited to `limit`.
    public func recent(limit: Int = 20, now: Date = Date()) throws -> [SavedSuggestionInteraction] {
        guard (1...Self.maximumRows).contains(limit) else {
            throw StoreError.invalid("Suggestion limit must be 1...\(Self.maximumRows)")
        }
        return entries
            .sorted { ($0.entry.startedAt, $0.entry.id.uuidString) > ($1.entry.startedAt, $1.entry.id.uuidString) }
            .prefix(limit)
            .map { SavedSuggestionInteraction(entry: $0.entry, interrupted: $0.interrupted) }
    }

    /// Mark all incomplete entries as interrupted. In-memory buffer: always false since there is no process restart.
    /// Kept for API compatibility; does nothing.
    public func markInterruptedIfNeeded() {
        // No-op: in-memory entries never survive a restart, so nothing can be "interrupted from a prior process".
    }
}