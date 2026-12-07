import Foundation
import JotCore

/// Rewrites saved recognition into readable text: live rows as whole phrases, one phrase at a time, and a held dictation's text before insertion.
@MainActor
public final class LiveCleanup {
    private var cleanupTasks: [UUID: Task<Void, Never>] = [:]
    private var phraseCleanup = PhraseCleanup()
    private var cleanupQueue: [PhraseCleanup.Phrase] = []
    /// The session of the phrase the worker is cleaning now.
    private var runningSession: String?
    /// Set by `shutdown`: a block that fails while Jot quits must not start a new worker.
    private var isShutDown = false
    private let liveTranscriptCleanup: TranscriptCleanup
    private let transcriptCleanup: TranscriptCleanup
    // A live phrase carries up to 2000 bytes; measured on-device cleanup of that
    // length returns in about 9 seconds.
    static let livePhraseCleanupTimeout = Duration.seconds(12)
    // Dictation waits for cleanup like Live does; the deadline only keeps a stalled model from blocking every later press.
    static let dictationCleanupTimeout = livePhraseCleanupTimeout
    private(set) var cleanupRequestedCount = 0
    private(set) var cleanupCompletedCount = 0
    private(set) var cleanupAppliedCount = 0
    private(set) var cleanupBypassedCount = 0
    public private(set) var cleanupOutcomeCounts: [String: Int] = [:]
    /// Tasks retain the owner until they finish; no settings or actions are read through it.
    private unowned let owner: AnyObject
    private let library: SessionLibrary
    private let settings: JotSettings
    private let clean: @MainActor (TranscriptCleanup, [String], Duration) async -> CleanupResult
    private let lowPowerMode: () -> Bool
    private let activityChanged: () -> Void
    private let workerFinished: () -> Void

    init(owner: AnyObject, library: SessionLibrary, settings: JotSettings,
         clean: @escaping @MainActor (TranscriptCleanup, [String], Duration) async -> CleanupResult,
         availability: @escaping @MainActor () -> CleanupAvailability, lowPowerMode: @escaping () -> Bool,
         activityChanged: @escaping () -> Void, workerFinished: @escaping () -> Void) {
        self.owner = owner
        self.library = library
        self.settings = settings
        self.clean = clean
        self.lowPowerMode = lowPowerMode
        self.activityChanged = activityChanged
        self.workerFinished = workerFinished
        let model = ChosenModel(.cleanup, settings: settings)
        liveTranscriptCleanup = TranscriptCleanup(settings: settings, provider: model, availability: availability)
        transcriptCleanup = TranscriptCleanup(settings: settings, purpose: .dictation, provider: model, availability: availability)
    }

    /// A phrase worker is running; Install Update and the harness wait for it.
    var isRunning: Bool { !cleanupTasks.isEmpty }
    /// Phrases being cleaned or waiting, for the recovery diagnostics.
    var pendingCount: Int { cleanupTasks.count + cleanupQueue.count }
    /// Rows held until their phrase is complete.
    var bufferedRowCount: Int { phraseCleanup.pendingCount }

    /// True while a phrase of the session is being cleaned or waits in the queue. Rows still buffered for a phrase do not count: the session's final recognition job moves them into the queue.
    func isCleaning(session: String) -> Bool {
        runningSession == session || cleanupQueue.contains { $0.sources.first?.sessionID == session }
    }

    /// Live rows stay as recognized while the setting is off or macOS Low Power Mode is on; dictation cleanup is separate.
    private var cleanupWanted: Bool { settings.bool(JotDefaultsKey.cleanUpTranscriptions) && !lowPowerMode() }

    func scheduleCleanup(sources: [Transcript], final: Bool) {
        guard !isShutDown else { return }
        guard cleanupWanted else { phraseCleanup = PhraseCleanup(); return }
        phraseCleanup.limits.pauseSeconds = settings.double(JotSettings.phrasePause)
        phraseCleanup.limits.maximumSeconds = settings.double(JotSettings.phraseMaximumSeconds)
        phraseCleanup.limits.minimumSentenceWords = settings.int(JotSettings.phraseMinimumWords)
        for phrase in phraseCleanup.append(sources, final: final) {
            cleanupRequestedCount += 1
            if cleanupQueue.count < 8 { cleanupQueue.append(phrase) }
            else {
                cleanupBypassedCount += 1; cleanupCompletedCount += 1
                cleanupOutcomeCounts[CleanupResult.Outcome.busy.rawValue, default: 0] += 1
                library.countUsage([.liveCleanup(applied: false)])
            }
        }
        guard cleanupTasks.isEmpty, !cleanupQueue.isEmpty else { return }
        let id = UUID()
        let owner = owner
        cleanupTasks[id] = Task { [weak self] in
            defer { withExtendedLifetime(owner) {} }
            guard let self else { return }
            defer {
                cleanupTasks[id] = nil
                activityChanged()
                // Install Update waits for this worker, which can outlast Pause, and nothing else publishes when it ends. Only an ending that allows the update redraws, so listening never does; a cancelled worker is quitting.
                if !Task.isCancelled { workerFinished() }
            }
            while !Task.isCancelled, !cleanupQueue.isEmpty {
                let phrase = cleanupQueue.removeFirst()
                runningSession = phrase.sources.first?.sessionID
                var phraseApplied = false
                defer { runningSession = nil; library.countUsage([.liveCleanup(applied: phraseApplied)]) }
                guard cleanupWanted, let session = phrase.sources.first?.sessionID,
                      !library.sessionIsDeleted(session) else {
                    cleanupBypassedCount += 1; cleanupCompletedCount += 1; continue
                }
                if await library.waitForDeletion(session) {
                    cleanupBypassedCount += 1; cleanupCompletedCount += 1; continue
                }
                var cleanup = await clean(liveTranscriptCleanup, [phrase.text], Self.livePhraseCleanupTimeout)
                // A timed-out generator may still be relinquishing the local model.
                // Retain the phrase briefly instead of dropping the next request.
                for _ in 0..<5 where cleanup.outcome == .busy && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(200))
                    cleanup = await clean(liveTranscriptCleanup, [phrase.text], Self.livePhraseCleanupTimeout)
                }
                cleanupOutcomeCounts[cleanup.outcome.rawValue, default: 0] += 1
                defer { cleanupCompletedCount += 1 }
                guard !Task.isCancelled, settings.bool(JotDefaultsKey.cleanUpTranscriptions), !library.sessionIsDeleted(session),
                      let text = cleanup.texts.first, text != phrase.text else {
                    cleanupBypassedCount += 1; continue
                }
                if await library.waitForDeletion(session) { cleanupBypassedCount += 1; continue }
                do {
                    let readable = PhraseCleanup.distribute(text, over: phrase.sources.map(\.text))
                    let store = library.store
                    let applied = try await library.storeExecutor.submit { try store?.setReadablePhrase(readable, for: phrase.sources) == true }.value
                    guard !(await library.waitForDeletion(session)) else { cleanupBypassedCount += 1; continue }
                    if applied {
                        cleanupAppliedCount += 1; phraseApplied = true
                        let texts = Dictionary(uniqueKeysWithValues: zip(phrase.sources.map(\.id), readable))
                        library.replaceLive(texts: texts)
                        library.didClean(phrase.sources, texts: texts)
                    } else { cleanupBypassedCount += 1 }
                } catch { cleanupBypassedCount += 1 }
            }
        }
        activityChanged()
    }

    /// Ends the session's phrase without a row, for a final block that failed: the rows buffered for it are cleaned now, while the
    /// session still counts as cleaning for a relabel. Another session's buffered rows wait for their own final block.
    func endPhrase(session: String) {
        guard phraseCleanup.pendingSessionID == session else { return }
        scheduleCleanup(sources: [], final: true)
    }

    /// One dictation row through cleanup, counted with the live phrases in the recovery diagnostics and in the usage counters.
    func cleanDictation(_ text: String) async -> (text: String, outcome: CleanupResult.Outcome) {
        cleanupRequestedCount += 1
        let cleanup = await clean(transcriptCleanup, [text], Self.dictationCleanupTimeout)
        cleanupCompletedCount += 1
        cleanupOutcomeCounts[cleanup.outcome.rawValue, default: 0] += 1
        library.countUsage([.dictationCleanup(cleanup.outcome)])
        if let first = cleanup.texts.first, first != text { cleanupAppliedCount += 1; return (first, cleanup.outcome) }
        cleanupBypassedCount += 1
        return (text, cleanup.outcome)
    }

    func cancelDictationCleanup() { transcriptCleanup.cancel() }

    /// Quitting cancels the running phrase and drops the queue; recognized text is already saved.
    func shutdown() {
        isShutDown = true
        for task in cleanupTasks.values { task.cancel() }
        cleanupQueue.removeAll(); phraseCleanup = PhraseCleanup()
    }
}
