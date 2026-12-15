import Foundation
import JotCore
import OSLog

/// Sends finished days' usage counters to Jot's analytics Worker every few hours, while sharing is on and the Worker is
/// deployed (`UsageReport.endpoint`). A day is sent once. Opted-out days are marked as skipped through today,
/// so turning sharing back on never backfills them, and the first run after install only marks yesterday as done.
@MainActor
final class UsageReporter {
    private static let log = Logger(subsystem: "space.jot.app", category: "usage-report")
    private let library: SessionLibrary
    private let settings: JotSettings
    private let now: @Sendable () -> Date
    private let calendar: @Sendable () -> Calendar
    private var loop: Task<Void, Never>?
    private var running = false
    /// No cookies, cache or credentials: a report carries only its JSON body.
    private let session = URLSession(configuration: .ephemeral)

    init(library: SessionLibrary,
         settings: JotSettings,
         now: @escaping @Sendable () -> Date = { Date() },
         calendar: @escaping @Sendable () -> Calendar = { .current }) {
        self.library = library
        self.settings = settings
        self.now = now
        self.calendar = calendar
    }

    deinit {
        loop?.cancel()
        session.invalidateAndCancel()
    }

    /// A minute after launch, then every six hours. The hour of tolerance lets macOS fold the wake into other work.
    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            while !Task.isCancelled {
                if let self { self.countFeatures(); await self.report() } else { return }
                do { try await Task.sleep(for: .seconds(6 * 60 * 60), tolerance: .seconds(60 * 60)) } catch { return }
            }
        }
    }

    func stop() { loop?.cancel(); loop = nil }

    /// Counts the features that are on, once a local day, so each day Jot ran says which features this Mac kept on.
    private func countFeatures() {
        let today = TranscriptStore.usageDay(now(), calendar: calendar())
        guard settings.defaults.string(forKey: JotDefaultsKey.featuresCountedDay) != today else { return }
        settings.defaults.set(today, forKey: JotDefaultsKey.featuresCountedDay)
        library.countUsage(UsageCounter.features(in: settings))
    }

    func report() async {
        guard !running else { return }
        running = true
        defer { running = false }
        let store = library.store
        let executor = library.storeExecutor
        let session = self.session
        let outcome = await UsageReport.run(
            settings: settings,
            now: now,
            calendar: calendar,
            readCounts: { first, last in
                guard let store else { return nil }
                return try await executor.perform { try store.usageCounts(from: first, through: last) }
            },
            send: { request, _ in
                do {
                    let (data, response) = try await session.data(for: request)
                    guard let status = (response as? HTTPURLResponse)?.statusCode else {
                        return .failed(detail: "no HTTP response")
                    }
                    return .response(status: status, body: data)
                } catch {
                    let code = (error as? URLError)?.code.rawValue ?? 0
                    return .failed(detail: "network error \(code)")
                }
            }
        )
        // `UsageReport.run` stores the outcome under `usageLastReport`; log it here for
        // `log show --predicate 'subsystem == "space.jot.app" AND category == "usage-report"'`.
        if let outcome { Self.log.notice("usage report \(outcome.summary, privacy: .public)") }
    }
}
