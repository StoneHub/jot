import XCTest
@testable import JotCore

final class UsageReportTests: XCTestCase {
    private let counts: [String: [String: Int]] = [
        "2026-10-18": ["dictation.completed": 2],
        "2026-10-19": ["dictation.completed": 3, "insertion.accessibility": 3, "insertion.failed": 0],
        "2026-10-20": [:],
        "2026-10-21": ["dictation.completed": 1],
    ]

    func testSendsOnlyFinishedDaysAfterTheLastReport() throws {
        let report = try XCTUnwrap(UsageReport.due(counts: counts, today: "2026-10-21", reportedThrough: "2026-10-18",
                                                   app: "0.3.4", os: "26.1", arch: "arm64"))
        XCTAssertEqual(report.days, [.init(day: "2026-10-19", counters: ["dictation.completed": 3, "insertion.accessibility": 3])],
                       "The reported day, an empty day, zero counts and today are left out")
        XCTAssertNil(UsageReport.due(counts: counts, today: "2026-10-21", reportedThrough: "2026-10-20", app: "0.3.4", os: "26.1", arch: "arm64"))
    }

    func testKeepsTheNewestWeekAndOnlyNamesTheWorkerAccepts() throws {
        var many: [String: [String: Int]] = [:]
        for day in 1...10 { many[String(format: "2026-10-%02ld", day)] = ["dictation.completed": day, "dictation.madeUp": 1] }
        let report = try XCTUnwrap(UsageReport.due(counts: many, today: "2026-10-11", reportedThrough: "2026-09-30",
                                                   app: "0.3.4", os: "26.1", arch: "arm64"))
        XCTAssertEqual(report.days.map(\.day), (4...10).map { String(format: "2026-10-%02ld", $0) })
        XCTAssertTrue(report.days.allSatisfy { $0.counters.keys.sorted() == ["dictation.completed"] })
    }

    func testRefusesVersionsTheWorkerWouldRefuse() {
        for (app, os, arch) in [("0.3.4-beta", "26.1", "arm64"), ("0.3.4", "Darwin 26", "arm64"), ("0.3.4", "26.1", "ppc")] {
            XCTAssertNil(UsageReport.due(counts: counts, today: "2026-10-21", reportedThrough: "2026-10-01", app: app, os: os, arch: arch))
        }
        XCTAssertTrue(UsageReport.isVersion(UsageReport.osVersion), UsageReport.osVersion)
        XCTAssertTrue(UsageReport.isVersion(JotVersion.current))
    }

    /// The exact keys the Worker checks: any other field is refused there.
    func testJSONHasOnlyTheWorkerFields() throws {
        let report = try XCTUnwrap(UsageReport.due(counts: counts, today: "2026-10-21", reportedThrough: "2026-10-01",
                                                   app: "0.3.4", os: "26.1", arch: "arm64"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
        XCTAssertEqual(json.keys.sorted(), ["app", "arch", "days", "os", "schema"])
        XCTAssertEqual(json["schema"] as? Int, 1)
        let day = try XCTUnwrap((json["days"] as? [[String: Any]])?.first)
        XCTAssertEqual(day.keys.sorted(), ["counters", "day"])
    }

    func testStoreReadsCountsForADayRange() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jot-usage-report-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let store = try TranscriptStore(directory: directory, key: .scratch)
        for day in [18, 19, 21] {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: 12)))
            try store.countUsage([.suggestionRequested], at: date, calendar: calendar)
        }
        XCTAssertEqual(try store.usageCounts(from: "2026-10-19", through: "2026-10-20"), ["2026-10-19": ["suggestion.requested": 1]])
    }

    /// The Worker answers only POST /v1/usage, over HTTPS.
    func testEndpointIsTheWorkersReportRoute() throws {
        let endpoint = try XCTUnwrap(UsageReport.endpoint)
        XCTAssertEqual(endpoint.scheme, "https")
        XCTAssertEqual(endpoint.path, "/v1/usage")
    }


    private final class Clock: @unchecked Sendable {
        let calendar = Calendar(identifier: .gregorian)
        private let lock = NSLock()
        private var date = Date()
        func now() -> Date { lock.withLock { date } }
        func set(_ day: Int, hour: Int = 9) throws {
            let next = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour)))
            lock.withLock { date = next }
        }
    }

    @MainActor func testOptOutAcrossMidnightSkipsBothDaysButKeepsActivity() async throws {
        let clock = Clock(), defaults = MemoryDefaults()
        let settings = JotSettings(defaults: defaults, now: clock.now, calendar: { clock.calendar })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TranscriptStore(directory: directory, key: .scratch)
        for day in 19...21 {
            try clock.set(day)
            try store.countUsage([.dictation(.completed)], at: clock.now(), calendar: clock.calendar)
        }
        var sent: [String] = []
        func tick() async -> UsageReportOutcome.Result? {
            let outcome = await UsageReport.run(settings: settings, now: clock.now, calendar: { clock.calendar },
                app: "0.3.9", readCounts: { try store.usageCounts(from: $0, through: $1) },
                send: { request, report in
                    XCTAssertEqual(request.httpBody.flatMap { try? JSONDecoder().decode(UsageReport.self, from: $0) }, report)
                    sent += report.days.map(\.day)
                    return .response(status: 204, body: Data())
                })
            return outcome?.result
        }
        try clock.set(19, hour: 21)
        defaults.set(false, forKey: JotDefaultsKey.shareUsage)
        let off = await tick()
        XCTAssertEqual(off, .sharingOff)
        try clock.set(20, hour: 3)
        settings.set(JotDefaultsKey.shareUsage, true)
        _ = await tick()
        try clock.set(21)
        _ = await tick()
        XCTAssertTrue(sent.isEmpty)
        try clock.set(22)
        let result = await tick()
        XCTAssertEqual(result, .sent)
        XCTAssertEqual(sent, ["2026-10-21"])
        XCTAssertEqual(try store.usageCounts(from: "2026-10-19", through: "2026-10-21").count, 3)
    }

    func testConsentChangesWithoutReporterTick() throws {
        let clock = Clock(), defaults = MemoryDefaults()
        let settings = JotSettings(defaults: defaults, now: clock.now, calendar: { clock.calendar })
        let key = JotDefaultsKey.shareUsage
        func cutoff() -> String? { defaults.object(forKey: JotDefaultsKey.usageReportedThrough) as? String }
        try clock.set(19)
        try settings.set(key, raw: "off")
        XCTAssertEqual(cutoff(), "2026-10-19")
        try clock.set(20)
        try settings.reset(key)
        XCTAssertEqual(cutoff(), "2026-10-20")
        try clock.set(21)
        try settings.set(key, raw: "true")
        try settings.reset(key)
        XCTAssertEqual(cutoff(), "2026-10-20")
        settings.set(key, false)
        settings.set(key, true)
        XCTAssertEqual(cutoff(), "2026-10-21")
        settings.set(key, false)
        try clock.set(22)
        settings.applyRevisions([JotSettings.revision + 1: [key]], through: JotSettings.revision + 1)
        XCTAssertTrue(settings.bool(key))
        XCTAssertEqual(cutoff(), "2026-10-22")
    }

    @MainActor func testOptOutDuringReadOrDeliveryCannotSendLateOrRewindCutoff() async throws {
        enum Change: CaseIterable { case duringRead, resetDuringRead, duringSend }
        for change in Change.allCases {
            let clock = Clock(), defaults = MemoryDefaults()
            let settings = JotSettings(defaults: defaults, now: clock.now, calendar: { clock.calendar })
            try clock.set(19)
            let first = await UsageReport.run(settings: settings, now: clock.now, calendar: { clock.calendar },
                readCounts: { _, _ in XCTFail(); return nil }, send: { _, _ in XCTFail(); return .failed(detail: "") })
            XCTAssertEqual(first?.result, .firstRun)
            try clock.set(20)
            var sent = false
            _ = await UsageReport.run(settings: settings, now: clock.now, calendar: { clock.calendar }, app: "0.3.9",
                readCounts: { _, _ in
                    if change != .duringSend { settings.set(JotDefaultsKey.shareUsage, false) }
                    if change == .resetDuringRead { try settings.reset(JotDefaultsKey.shareUsage) }
                    return ["2026-10-19": ["dictation.completed": 1]]
                }, send: { _, report in
                    XCTAssertEqual(report.days.map(\.day), ["2026-10-19"])
                    sent = true
                    settings.set(JotDefaultsKey.shareUsage, false)
                    return .response(status: 204, body: Data())
                })
            XCTAssertEqual(sent, change == .duringSend)
            XCTAssertEqual(defaults.object(forKey: JotDefaultsKey.usageReportedThrough) as? String, "2026-10-20")
        }
    }
}
