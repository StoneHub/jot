import Foundation

/// One anonymous report of finished days' usage counters, in the shape the analytics Worker accepts
/// (services/analytics, docs/ANALYTICS.md). It carries counter names and counts, the Jot and macOS versions and the
/// CPU architecture: no install ID, text, app names or anything else that could identify a Mac or what was said.
public struct UsageReport: Codable, Sendable, Equatable {
    public struct Day: Codable, Sendable, Equatable {
        public let day: String
        public let counters: [String: Int]
    }

    public let schema: Int
    public let app: String
    public let os: String
    public let arch: String
    public let days: [Day]

    /// The deployed Worker's report URL (services/analytics). Nothing is sent while it is nil.
    public static let endpoint = URL(string: "https://jot-analytics.monroesawesome.workers.dev/v1/usage")
    /// The Worker refuses more days than this in one report and days older than `maximumAgeDays`; the reporter reads a
    /// little less than that, since the Worker's date can run up to a day ahead of the Mac's.
    public static let maximumDays = 7
    public static let maximumAgeDays = 35

    /// Days to send: finished local days after `reportedThrough`, newest `maximumDays` of them, skipping days with no
    /// counts. Day keys are `yyyy-MM-dd`, so they compare as text. Nil when nothing is due or a version string is one
    /// the Worker would refuse.
    public static func due(counts: [String: [String: Int]], today: String, reportedThrough: String,
                           app: String, os: String, arch: String) -> UsageReport? {
        guard [app, os].allSatisfy(isVersion), ["arm64", "x86_64"].contains(arch) else { return nil }
        let names = Set(UsageCounter.allCases.map(\.name))
        let days = counts.keys.filter { $0 > reportedThrough && $0 < today }.sorted().compactMap { day -> Day? in
            // Only names this build can produce; the Worker refuses a report with any other.
            let counters = (counts[day] ?? [:]).filter { names.contains($0.key) && $0.value > 0 }
            return counters.isEmpty ? nil : Day(day: day, counters: counters)
        }.suffix(maximumDays)
        return days.isEmpty ? nil : UsageReport(schema: 1, app: app, os: os, arch: arch, days: Array(days))
    }

    /// Digits and dots only, as the Worker requires: "0.3.4", "26.1".
    static func isVersion(_ value: String) -> Bool {
        value.range(of: #"^\d{1,4}(\.\d{1,4}){0,3}$"#, options: .regularExpression) != nil
    }

    /// This Mac's macOS version as major.minor, with the patch when there is one.
    public static var osVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.patchVersion > 0 ? "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            : "\(version.majorVersion).\(version.minorVersion)"
    }

    public static var arch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    /// The result of sending one encoded usage report to the analytics endpoint.
    public enum Delivery: Sendable {
        case response(status: Int, body: Data)
        case failed(detail: String)
    }

    /// Runs one reporting check: skips opted-out days through today without sending, reads finished days' counts
    /// asynchronously, re-checks consent and the reported watermark after the read, and sends at most one report.
    /// Returns the outcome recorded to `usageLastReport`, or `nil` when nothing needed to run or consent changed mid-read.
    @MainActor public static func run(
        settings: JotSettings,
        now: @Sendable () -> Date = { Date() },
        calendar: @Sendable () -> Calendar = { .current },
        endpoint: URL? = UsageReport.endpoint,
        app: String = JotVersion.current,
        os: String = UsageReport.osVersion,
        arch: String = UsageReport.arch,
        readCounts: @MainActor (_ from: String, _ through: String) async throws -> [String: [String: Int]]?,
        send: @MainActor (_ request: URLRequest, _ report: UsageReport) async -> Delivery
    ) async -> UsageReportOutcome? {
        let currentCalendar = calendar()
        let startedAt = now()
        guard let yesterdayDate = currentCalendar.date(byAdding: .day, value: -1, to: startedAt),
              let oldestDate = currentCalendar.date(byAdding: .day, value: 2 - maximumAgeDays, to: startedAt) else { return nil }
        let today = TranscriptStore.usageDay(startedAt, calendar: currentCalendar)
        let yesterday = TranscriptStore.usageDay(yesterdayDate, calendar: currentCalendar)

        // Check sharing before first-run or already-reported guards so opted-out days are always marked through today.
        guard settings.bool(JotDefaultsKey.shareUsage), let endpoint else {
            guard settings.markUsageThrough(today) else { return nil }
            return record(UsageReportOutcome(at: startedAt, result: .sharingOff), in: settings)
        }
        guard let reportedThrough = settings.defaults.object(forKey: JotDefaultsKey.usageReportedThrough) as? String else {
            settings.markUsageThrough(yesterday)
            return record(UsageReportOutcome(at: startedAt, result: .firstRun), in: settings)
        }
        guard reportedThrough < yesterday else { return nil }

        let first = max(reportedThrough, TranscriptStore.usageDay(oldestDate, calendar: currentCalendar))
        let counts: [String: [String: Int]]?
        do {
            counts = try await readCounts(first, yesterday)
        } catch {
            return record(UsageReportOutcome(at: now(), result: .failed, detail: "could not read usage counts"), in: settings)
        }
        // A toggle off and back on during the read advances the cutoff even if consent is now true.
        let afterReadAt = now()
        guard !Task.isCancelled, settings.bool(JotDefaultsKey.shareUsage),
              settings.defaults.object(forKey: JotDefaultsKey.usageReportedThrough) as? String == reportedThrough else {
            return nil
        }
        guard let counts else {
            return record(UsageReportOutcome(at: afterReadAt, result: .failed, detail: "history is not open"), in: settings)
        }
        guard let report = due(counts: counts, today: today, reportedThrough: reportedThrough,
                               app: app, os: os, arch: arch),
              let body = try? JSONEncoder().encode(report) else {
            settings.markUsageThrough(yesterday)
            return record(UsageReportOutcome(at: afterReadAt, result: .nothingToSend), in: settings)
        }

        let days = report.days.map(\.day)
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let delivery = await send(request, report)
        let finishedAt = now()
        let outcome: UsageReportOutcome
        switch delivery {
        case .response(let status, let data):
            outcome = UsageReportOutcome.answer(status, body: data, days: days, at: finishedAt)
        case .failed(let detail):
            outcome = UsageReportOutcome(at: finishedAt, result: .failed, days: days, detail: detail)
        }
        // A refused report would be refused again, so it is marked like an accepted one. Anything else that is not 2xx retries later.
        // Always advance monotonically so an opt-out during the request is never rewound.
        if outcome.marksDays { settings.markUsageThrough(yesterday) }
        if !settings.bool(JotDefaultsKey.shareUsage) {
            settings.markUsageThrough(TranscriptStore.usageDay(finishedAt, calendar: calendar()))
        }
        return record(outcome, in: settings)
    }

    private static func record(_ outcome: UsageReportOutcome, in settings: JotSettings) -> UsageReportOutcome {
        if let data = outcome.encoded() { settings.defaults.set(data, forKey: JotDefaultsKey.usageLastReport) }
        return outcome
    }
}

extension TranscriptStore {
    /// The local day key for a date, as the usage counters store it.
    public static func usageDay(_ date: Date, calendar: Calendar = .current) -> String {
        UsageCounterRows.day(date, calendar: calendar)
    }
}
