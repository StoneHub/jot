import Foundation

/// Text-free usage counts, one row per local day and counter name. Deleting history leaves them: they count what
/// happened, not what is retained. Rows older than `retainedDays` are pruned on write.
/// `TranscriptStore` calls these with its connection.
enum UsageCounterRows {
    static let retainedDays = 400

    /// The local calendar day a count belongs to, as `yyyy-MM-dd`.
    static func day(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04ld-%02ld-%02ld", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Adds one to each counter, in one transaction. A counter listed twice counts twice.
    static func add(_ db: SQLiteConnection, _ counters: [UsageCounter], at date: Date, calendar: Calendar) throws {
        guard !counters.isEmpty else { return }
        guard date.timeIntervalSince1970.isFinite,
              let oldest = calendar.date(byAdding: .day, value: -retainedDays, to: calendar.startOfDay(for: date)) else {
            throw StoreError.invalid("Usage counters need a finite date")
        }
        let today = day(date, calendar: calendar)
        try db.locked {
            try db.transaction {
                let sql = "INSERT INTO usage_counters(day,name,count) VALUES(?,?,1) ON CONFLICT(day,name) DO UPDATE SET count=count+1"
                try db.withStatement(sql) { statement in
                    for counter in counters {
                        try statement.run([.text(today), .text(counter.name)])
                    }
                }
                try db.run("DELETE FROM usage_counters WHERE day < ?", [.text(day(oldest, calendar: calendar))])
            }
        }
    }

    /// Deletes every count. History and everything else in the database stay.
    static func reset(_ db: SQLiteConnection) throws {
        try db.locked { try db.execute("DELETE FROM usage_counters") }
    }

    /// Counts by day key and name for the given days. Caller holds the lock.
    static func counts(_ db: SQLiteConnection, days: [String]) throws -> [String: [String: Int]] {
        guard let first = days.min(), let last = days.max() else { return [:] }
        var result: [String: [String: Int]] = [:]
        try db.forEach("SELECT day,name,count FROM usage_counters WHERE day >= ? AND day <= ?", [.text(first), .text(last)]) { row in
            let day = try row.string(0), name = try row.string(1)
            result[day, default: [:]][name] = try row.int(2)
        }
        return result
    }
}
