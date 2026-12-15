import Foundation
import JotCore
import JotEngine

/// One held dictation at a time: the hold lifecycle, field effects (mute and target highlight), recognition/cleanup
/// orchestration, and field delivery. Durable attempt persistence and recovery live in `DictationRecovery`.
@MainActor
public final class DictationCoordinator {
    /// The listening state, and with it the menu icon, reads this through the service; a change redraws it rather than relying on the notice set nearby.
    public private(set) var isActive = false {
        willSet { stateWillChange() }
        didSet { stateChanged(); ControlEvents.signal() }
    }
    /// The shortcut button, the microphone picker and Update read this through the service, and a release can end with no other service change, so a change redraws them. It changes a few times per hold.
    public private(set) var isPending = false {
        willSet { stateWillChange() }
        didSet { stateChanged(); ControlEvents.signal() }
    }
    /// External controllers read capture, recognition and delivery from this.
    var currentAttempt: DictationAttempt? { recovery.currentAttempt }
    let recovery: DictationRecovery
    private var ticket = UUID()
    private var started = Date()
    private var attemptEndOffset: Double?
    private var recoveryTask: Task<Void, Never>?
    /// The entries enabled when the hold began, so a mid-hold edit does not change what gets inserted.
    private var vocabulary = PersonalVocabulary()
    private let speakerMute = DictationSpeakerMute()
    private let highlight = DictationHighlight()
    /// The service that owns this and its siblings. Nothing is read through it: tasks hold it until they finish, because the closures below and the siblings reach it unowned.
    private unowned let owner: AnyObject
    private let timeline: ListeningTimeline
    private let library: SessionLibrary
    private let cleanup: LiveCleanup
    private let transcriber: Transcriber
    private let input: DictationInput
    private let settings: JotSettings
    private let deliver: @MainActor (DictationInput, String) async throws -> DictationInput.DeliveryResult
    private let now: @MainActor () -> Date
    private let currentVocabulary: () -> PersonalVocabulary
    private let shortcut: () -> DictationShortcut
    private let canHold: () -> Bool
    private let closeChunk: () -> Void
    private let markPerformance: (PerformanceEventKind) -> Void
    private let recordPerformance: (PerformanceJob) -> Void
    private let setNotice: (String) -> Void
    private let setRecoveryNotice: (String) -> Void
    /// Before and after `isActive` or `isPending` changes, for the screens and the shortcut listener that read them.
    private let stateWillChange: () -> Void
    private let stateChanged: () -> Void

    init(owner: AnyObject, timeline: ListeningTimeline, library: SessionLibrary, cleanup: LiveCleanup, transcriber: Transcriber,
         input: DictationInput, settings: JotSettings,
         deliver: @escaping @MainActor (DictationInput, String) async throws -> DictationInput.DeliveryResult,
         now: @escaping @MainActor () -> Date, currentVocabulary: @escaping () -> PersonalVocabulary,
         shortcut: @escaping () -> DictationShortcut, canHold: @escaping () -> Bool, closeChunk: @escaping () -> Void,
         markPerformance: @escaping (PerformanceEventKind) -> Void, recordPerformance: @escaping (PerformanceJob) -> Void,
         setNotice: @escaping (String) -> Void, setRecoveryNotice: @escaping (String) -> Void,
         stateWillChange: @escaping () -> Void, stateChanged: @escaping () -> Void) {
        self.owner = owner; self.timeline = timeline; self.library = library; self.cleanup = cleanup; self.transcriber = transcriber
        self.input = input; self.settings = settings; self.deliver = deliver; self.now = now
        self.currentVocabulary = currentVocabulary; self.shortcut = shortcut; self.canHold = canHold; self.closeChunk = closeChunk
        self.markPerformance = markPerformance; self.recordPerformance = recordPerformance
        self.setNotice = setNotice; self.setRecoveryNotice = setRecoveryNotice
        self.stateWillChange = stateWillChange; self.stateChanged = stateChanged
        self.recovery = DictationRecovery(owner: owner, library: library, now: now, setRecoveryNotice: setRecoveryNotice)
    }

    isolated deinit {
        recoveryTask?.cancel()
        recovery.closeActivePersistence()
    }

    /// True while release work or recovery is still finishing; the harness waits on it.
    var isBusy: Bool { isPending || recoveryTask != nil }
    var recoveryRunning: Bool { recoveryTask != nil }

    func begin() {
        guard canHold(), !isPending, !isActive else { return }
        // Close the pre-gesture chunk so the held range starts on an exact timeline
        // boundary even when the target field could not be acquired.
        closeChunk()
        if settings.bool(JotDefaultsKey.muteSpeakersDuringDictation) { speakerMute.begin() }
        vocabulary = currentVocabulary()
        cleanup.cancelDictationCleanup()
        started = timeline.sessionStarted.addingTimeInterval(timeline.ambientOffset)
        ticket = UUID(); isActive = true
        _ = recovery.beginAttempt(id: ticket.uuidString, sessionID: timeline.sessionID, startedAt: started)
        if settings.bool(JotDefaultsKey.highlightTargetField) { highlight.show(follow: { [weak self] in self?.input.targetFrame() }) }
        markPerformance(.dictationStarted)
        setNotice("Listening for dictation… release \(shortcut().displayName) to insert.")
    }

    /// `releasedAt` is the key event's own time (system uptime). Latency is measured from it, so a stalled main thread that
    /// delays this call lengthens the figure instead of hiding in it. A time that is not from this clock falls back to now.
    func end(releasedAt eventTime: Double = ProcessInfo.processInfo.systemUptime) {
        speakerMute.end()
        guard isActive, recovery.currentAttempt != nil else { highlight.hide(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let released = eventTime <= now && now - eventTime < 5 ? eventTime : now
        closeChunk()
        isActive = false
        isPending = true
        highlight.process()
        markPerformance(.dictationReleased)
        let endedAt = timeline.sessionStarted.addingTimeInterval(timeline.ambientOffset)
        guard let attempt = recovery.beginRecognizing(endedAt: endedAt) else {
            isPending = false
            highlight.hide()
            return
        }
        attemptEndOffset = timeline.ambientOffset
        setNotice("Finishing saved dictation…")
        transcriber.kick()
        recoveryTask?.cancel()
        let owner = self.owner
        recoveryTask = Task { [weak self] in
            defer { withExtendedLifetime(owner) {} }
            await self?.finishAttempt(id: attempt.id, throughOffset: self?.attemptEndOffset ?? 0, releasedAt: released)
        }
    }

    /// A tap explicitly discards only the current held intent. Continuous listening
    /// rows and earlier saved dictations remain untouched. A tap while paused never began a hold, so the finished
    /// attempt still in `currentAttempt`, perhaps one kept for review, is not this tap's to delete.
    func cancelTap() {
        speakerMute.end(); highlight.hide()
        input.discardTarget()
        guard isActive || isPending else { return }
        markPerformance(.dictationCancelled)
        recovery.discardCurrentTap()
        recoveryTask?.cancel(); recoveryTask = nil
        isActive = false; isPending = false; ticket = UUID()
        attemptEndOffset = nil
        setRecoveryNotice("Current dictation discarded. Listening history was kept.")
    }

    /// Lost or dropped audio inside a hold marks the attempt partial; outside a hold there is nothing to mark. Release drains
    /// capture and queues the held tail as a final block before the hold ends; only a full recognition backlog withholds it,
    /// and that marks the gap here first. A gap reported while the attempt is pending is in audio after the release.
    func markGap(_ recoveryNotice: String) {
        guard isActive else { return }
        recovery.markGap(recoveryNotice)
    }

    /// A recognition failure over the held range marks the attempt partial.
    func noteRecognitionFailure(for job: AudioJob) {
        recovery.noteRecognitionFailure(for: job)
    }

    /// Clear in Dictations drops the live attempt along with the rows.
    func discardForHistoryReset() {
        recovery.discardForHistoryReset()
        recoveryTask?.cancel(); recoveryTask = nil
        isActive = false; isPending = false; attemptEndOffset = nil
        speakerMute.end(); highlight.hide(); input.discardTarget()
    }

    /// Rows deleted from Dictations must not come back through a pending attempt built on them.
    func discard(ids: [String]) {
        recovery.discard(ids: ids)
    }

    /// Explicitly invalidates the active hold's incremental recovery cache (e.g. after cleanup, relabel, or deletion).
    func invalidateRecoveryCache() {
        recovery.invalidateCache()
    }

    func waitForRecovery() async {
        if let recoveryTask { await recoveryTask.value }
        await recovery.flush()
    }

    func releaseFieldEffects() { speakerMute.end(); highlight.hide() }
    func endSpeakerMute() { speakerMute.end() }
    func hideHighlight() { highlight.hide() }

    /// One held dictation's timings for `jot diagnostics`, measured from release. Numbers and outcome names only.
    private struct Timing {
        let released: Double
        var holdSeconds = 0.0
        var recognitionSeconds = 0.0
        var cleanupSeconds: Double?
        var cleanupOutcome: String?
        var deliverySeconds: Double?
        var outcome = PerformanceJob.Outcome.cancelled
        var completionSeconds: Double?

        static var now: Double { ProcessInfo.processInfo.systemUptime }
        var sinceRelease: Double { max(0, Self.now - released) }
        mutating func finish(_ outcome: PerformanceJob.Outcome, at uptime: Double = Timing.now) {
            self.outcome = outcome
            completionSeconds = max(0, uptime - released)
        }
        var job: PerformanceJob {
            .init(elapsedSeconds: 0, mode: .dictation, outcome: outcome, audioSeconds: holdSeconds, queueWaitSeconds: recognitionSeconds,
                  inferenceSeconds: nil, completionSeconds: completionSeconds ?? sinceRelease, cleanupSeconds: cleanupSeconds,
                  deliverySeconds: deliverySeconds, cleanupOutcome: cleanupOutcome)
        }
    }

    private func finishAttempt(id: String, throughOffset: Double, releasedAt released: Double) async {
        // The outline stays through recognition, cleanup, and insertion; a newer hold keeps its own.
        defer {
            if recovery.currentAttempt?.id == id {
                input.discardTarget()
                isPending = false
                attemptEndOffset = nil
                recovery.clearIfSessionDeleted(attemptID: id)
                recoveryTask = nil
            }
        }
        defer { if !isActive && recovery.currentAttempt?.id == id { highlight.hide() } }
        // Every released hold records one timing; one that never finishes is recorded as cancelled.
        var timing = Timing(released: released)
        defer {
            let job = timing.job
            recordPerformance(job)
            let latency: [UsageCounter] = job.outcome == .completed ? [.dictationLatency(.init(seconds: job.completionSeconds))] : []
            library.countUsage([.dictation(job.outcome)] + latency)
        }
        guard let started = recovery.currentAttempt, started.id == id else { return }
        timing.holdSeconds = max(0, (started.endedAt ?? started.startedAt).timeIntervalSince(started.startedAt))
        // A stalled recognizer keeps the rest of the hold queued for a restart; what it answered so far is saved for review, as after a gap.
        let stalled = !(await transcriber.waitUntilProcessed(sessionID: started.sessionID, through: throughOffset))
        if stalled { recovery.markStalledGap() }
        timing.recognitionSeconds = timing.sinceRelease
        guard await recovery.isCurrentAfterDeletion(id, session: started.sessionID),
              var attempt = recovery.currentAttempt, attempt.id == id else { return }
        do {
            let raw = try await recovery.readRecoveryText(for: attempt)
            guard await recovery.isCurrentAfterDeletion(id, session: started.sessionID) else { return }
            let prepared = DictationCleanup.prepare(raw, vocabulary: vocabulary)
            var text = prepared.text
            if settings.bool(JotDefaultsKey.cleanUpDictation), prepared.needsProseCleanup, !text.isEmpty {
                let began = Timing.now
                let cleaned = await cleanup.cleanDictation(text)
                text = cleaned.text
                timing.cleanupSeconds = max(0, Timing.now - began)
                timing.cleanupOutcome = cleaned.outcome.rawValue
            }
            guard await recovery.isCurrentAfterDeletion(id, session: started.sessionID) else { return }
            attempt.text = text
            attempt.hasGap = recovery.attemptHadGap
            attempt.updatedAt = now()
            if text.isEmpty || recovery.attemptHadGap {
                attempt.state = .deliveryFailed
                guard try await recovery.persistTransition(attempt) else { return }
                if stalled {
                    setRecoveryNotice("Recognition stalled; the words recognized before it stalled were saved. They were not inserted automatically.")
                    setNotice("Dictation was not finished: recognition stalled. Choose Unload Models, then Resume, to restart it.")
                } else if recovery.attemptHadGap {
                    setRecoveryNotice("Partial dictation was saved after an audio gap. It was not inserted automatically.")
                    setNotice("Dictation has an audio gap; review the saved text before retrying.")
                } else {
                    setRecoveryNotice("No speech was recognized for that hold. Recent listening history is still available.")
                    setNotice("No text to insert.")
                }
                timing.finish(recovery.attemptHadGap ? .failed : .noSpeech)
            } else {
                attempt.state = .ready
                guard try await recovery.persistTransition(attempt) else { return }
                await recovery.appendDictationHistoryRow(for: attempt)
                guard await recovery.isCurrentAfterDeletion(id, session: started.sessionID) else { return }
                if let delivery = await deliverAttempt(attempt) {
                    timing.deliverySeconds = delivery.seconds
                    timing.finish(delivery.outcome, at: delivery.finishedUptime)
                }
            }
        } catch {
            guard await recovery.persistFailureFallback(for: attempt, vocabulary: vocabulary) else { return }
            setRecoveryNotice("Dictation was saved but could not be finished. Choose Review saved dictation to copy the saved text.")
            setNotice("Dictation: \(error.localizedDescription)")
            timing.finish(.failed)
        }
        library.refreshRecent()
    }

    /// Returns how delivery ended and how long insertion took, or nil when the attempt was discarded.
    @discardableResult
    private func deliverAttempt(_ original: DictationAttempt) async -> (outcome: PerformanceJob.Outcome, seconds: Double, finishedUptime: Double)? {
        guard await recovery.isCurrentAfterDeletion(original.id, session: original.sessionID) else { return nil }
        let began = Timing.now
        do {
            let delivery = try await deliver(input, original.text)
            let finished = Timing.now
            library.countUsage([.delivery(verified: delivery.verified, path: delivery.path)])
            let timing = (outcome: delivery.verified ? PerformanceJob.Outcome.completed : .deliveryUnverified,
                          seconds: max(0, finished - began), finishedUptime: finished)
            switch await recovery.persistDeliverySuccess(original, verified: delivery.verified) {
            case .discarded:
                return nil
            case .saveFailed(let error):
                setRecoveryNotice("Text was sent, but its delivery record could not be saved. Check the field before copying saved text to avoid duplicates.")
                setNotice("Could not save delivery status: \(error.localizedDescription)")
                return timing
            case .saved(let attempt):
                if delivery.verified {
                    highlight.finish()
                    setRecoveryNotice(attempt.hasGap ? "Saved partial dictation inserted. Some audio was not recognized; review the text." : "Dictation inserted.")
                } else {
                    setRecoveryNotice(attempt.hasGap
                        ? "Partial dictation was sent, but insertion could not be verified. Check the field before retrying."
                        : "Dictation was saved, but insertion could not be verified. Choose Review saved dictation to copy the saved text.")
                }
                setNotice("")
                return timing
            }
        } catch {
            let finished = Timing.now
            library.countUsage([.insertion(.failed)])
            guard let attempt = await recovery.persistDeliveryFailure(original) else { return nil }
            setRecoveryNotice(attempt.hasGap
                ? "Partial dictation was saved. Choose Review saved dictation to copy the recognized portion."
                : "Dictation was saved. Choose Review saved dictation to copy it.")
            setNotice("Text was not inserted: \(error.localizedDescription)")
            return (.failed, max(0, finished - began), finished)
        }
    }

    /// Each recognized block inside the hold incrementally refreshes the saved attempt text, so a crash mid-hold loses only the unrecognized tail without rescanning the entire hold.
    func updateAttemptText(for job: AudioJob) {
        recovery.updateAttemptText(for: job, isActive: isActive)
    }

    /// A hold cut short by quit saved only the words as recognized. Launch converts symbols, vocabulary, and hesitations once so recovery inserts dictation text; the optional model cleanup that release runs is skipped.
    func finalizeInterruptedAttempts() async throws {
        try await recovery.finalizeInterruptedAttempts(vocabulary: currentVocabulary())
    }

    /// A snapshot for explicit review/copy. It never acquires a field, starts capture, generates text,
    /// consumes the attempt, or substitutes ambient speech. Reopening review reads the store again.
    public func savedDictationForReview() async throws -> DictationAttempt? {
        guard !isActive, !isPending else {
            throw JotError.message("Finish the current dictation before reviewing saved text.")
        }
        return try await recovery.savedAttemptForReview()
    }
}
