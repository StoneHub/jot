import Foundation

/// Socket calls counted per local day, program and method, like usage counters: deleting history leaves them, and
/// rows older than `retainedDays` go on write. `TranscriptStore` calls these with its connection.
enum ClientCallRows {
    static let retainedDays = ClientCallSummary.retainedDays
    static let schema = "CREATE TABLE IF NOT EXISTS client_calls (day TEXT NOT NULL CHECK(length(day) = 10), path TEXT NOT NULL, method TEXT NOT NULL CHECK(length(method) <= 64), count INTEGER NOT NULL CHECK(count >= 1), last_at REAL NOT NULL, PRIMARY KEY(day, path, method));"

    static func record(_ db: SQLiteConnection, _ call: ClientCall, at date: Date, calendar: Calendar) throws {
        guard date.timeIntervalSince1970.isFinite,
              let oldest = calendar.date(byAdding: .day, value: -retainedDays, to: calendar.startOfDay(for: date)) else {
            throw StoreError.invalid("Client calls need a finite date")
        }
        let path = call.executablePath.flatMap { $0.isEmpty ? nil : $0 } ?? ClientCallSummary.unknownPath
        try db.locked {
            try db.transaction {
                try db.run(
                    "INSERT INTO client_calls(day,path,method,count,last_at) VALUES(?,?,?,1,?) ON CONFLICT(day,path,method) DO UPDATE SET count=count+1, last_at=excluded.last_at",
                    [
                        .text(UsageCounterRows.day(date, calendar: calendar)),
                        .text(String(path.prefix(1024))),
                        .text(String(call.method.prefix(64))),
                        .date(date),
                    ]
                )
                try db.run("DELETE FROM client_calls WHERE day < ?", [.text(UsageCounterRows.day(oldest, calendar: calendar))])
            }
        }
    }

    /// Programs and methods over the last `days` local days including today, most calls first.
    static func summary(_ db: SQLiteConnection, days: Int, now: Date, calendar: Calendar) throws -> [ClientCallSummary] {
        let span = max(1, min(retainedDays, days))
        guard let first = calendar.date(byAdding: .day, value: 1 - span, to: calendar.startOfDay(for: now)) else {
            throw StoreError.invalid("Client calls need a finite date")
        }
        return try db.locked {
            try db.query(
                "SELECT path, method, SUM(count), MIN(day), MAX(last_at) FROM client_calls WHERE day >= ? GROUP BY path, method ORDER BY SUM(count) DESC, path, method",
                [.text(UsageCounterRows.day(first, calendar: calendar))]
            ) { row in
                ClientCallSummary(
                    path: try row.string(0),
                    method: try row.string(1),
                    count: try row.int(2),
                    firstDay: try row.string(3),
                    lastAt: try row.date(4)
                )
            }
        }
    }
}
