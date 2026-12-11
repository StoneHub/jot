import AppKit
import Foundation
import JotCore
import JotEngine

/// One held dictation at a time: the attempt record it saves while the key is down, the text it gathers from the listening timeline on release, the insertion, and the saved text available for explicit review.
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
    private var ticket = UUID()
    private var started = Date()
    /// External controllers read capture, recognition and delivery from this; the hint lets them read at once.
    private(set) var currentAttempt: DictationAttempt? { didSet { if oldValue?.state != currentAttempt?.state { ControlEvents.signal() } } }
    private var attemptEndOffset: Double?
    private var recoveryTask: Task<Void, Never>?
    private var discardedAttemptIDs = Set<String>()
    private var attemptHadGap = false
    /// Incremental, coalescing recovery persistence state for the active hold.
    private var activePersistence: AttemptPersistenceState?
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
    }

    /// True while release work or recovery is still finishing; the harness waits on it.
    var isBusy: Bool { isPending || recoveryTask != nil }
    var recoveryRunning: Bool { recoveryTask != nil }

    /// Submission happens before returning to the key callback, preserving its order
    /// against recognition writes and an explicit discard on the same store queue.
    private func submitSave(_ attempt: DictationAttempt) -> StoreOperation<Void>? {
        guard let store = library.store else { return nil }
        return library.storeExecutor.submit { try store.saveDictationAttempt(attempt) }
    }

    private func save(_ attempt: DictationAttempt) async throws {
        guard !(await library.waitForDeletion(attempt.sessionID)) else { throw CancellationError() }
        if let operation = submitSave(attempt) { try await operation.value }
    }

    private func isCurrent(_ id: String, session: String) -> Bool {
        !Task.isCancelled && !discardedAttemptIDs.contains(id) &&
        !library.sessionIsDeleted(session) && currentAttempt?.id == id
    }

    private func isCurrentAfterDeletion(_ id: String, session: String) async -> Bool {
        guard !(await library.waitForDeletion(session)) else { return false }
        return isCurrent(id, session: session)
    }

    func begin() {
        guard canHold(), !isPending, !isActive else { return }
        // Close the pre-gesture chunk so the held range starts on an exact timeline
        // boundary even when the target field could not be acquired.
        closeChunk()
        if settings.bool(JotDefaultsKey.muteSpeakersDuringDictation) { speakerMute.begin() }
        vocabulary = currentVocabulary()
        cleanup.cancelDictationCleanup()
        started = timeline.sessionStarted.addingTimeInterval(timeline.ambientOffset)
        ticket = UUID(); isActive = true; attemptHadGap = false
        let attempt = DictationAttempt(id: ticket.uuidString, sessionID: timeline.sessionID,
            startedAt: started, state: .capturing, updatedAt: started)
        currentAttempt = attempt
        activePersistence?.close()
        activePersistence = AttemptPersistenceState(attempt: attempt)
        if let operation = submitSave(attempt) {
            let owner = self.owner
            Task { [weak self] in
                defer { withExtendedLifetime(owner) {} }
                do { try await operation.value }
                catch {
                    guard let self, await self.isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return }
                    setRecoveryNotice("Dictation started, but its recovery record could not be saved.")
                }
            }
        }
        if settings.bool(JotDefaultsKey.highlightTargetField) { highlight.show(follow: { [weak self] in self?.input.targetFrame() }) }
        markPerformance(.dictationStarted)
        setNotice("Listening for dictation… release \(shortcut().displayName) to insert.")
    }

    /// `releasedAt` is the key event's own time (system uptime). Latency is measured from it, so a stalled main thread that
    /// delays this call lengthens the figure instead of hiding in it. A time that is not from this clock falls back to now.
    func end(releasedAt eventTime: Double = ProcessInfo.processInfo.systemUptime) {
        speakerMute.end()
        guard isActive, var attempt = currentAttempt else { highlight.hide(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let released = eventTime <= now && now - eventTime < 5 ? eventTime : now
        closeChunk()
        isActive = false
        isPending = true
        highlight.process()
        markPerformance(.dictationReleased)
        attempt.endedAt = max(attempt.startedAt, timeline.sessionStarted.addingTimeInterval(timeline.ambientOffset))
        attempt.state = .recognizing
        attempt.updatedAt = attempt.endedAt!
        if attempt.text.isEmpty, let savedText = activePersistence?.latestSavedText, !savedText.isEmpty {
            attempt.text = savedText
        }
        currentAttempt = attempt
        attemptEndOffset = timeline.ambientOffset
        activePersistence?.transitionToRecognizing(endedAt: attempt.endedAt!)
        if let operation = submitSave(attempt) {
            let owner = self.owner
            Task { [weak self] in
                defer { withExtendedLifetime(owner) {} }
                do { try await operation.value }
                catch {
                    guard let self, await self.isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return }
                    setRecoveryNotice("Dictation ended, but its recovery record could not be updated.")
                }
            }
        }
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
        if let id = currentAttempt?.id {
            discardedAttemptIDs.insert(id)
            activePersistence?.close()
            activePersistence = nil
            if let store = library.store {
                let operation = library.storeExecutor.submit { try store.deleteDictationAttempt(id: id) }
                Task { try? await operation.value }
            }
        }
        recoveryTask?.cancel(); recoveryTask = nil
        isActive = false; isPending = false; ticket = UUID()
        currentAttempt = nil; attemptEndOffset = nil
        attemptHadGap = false
        setRecoveryNotice("Current dictation discarded. Listening history was kept.")
    }

    /// Lost or dropped audio inside a hold marks the attempt partial; outside a hold there is nothing to mark. Release drains
    /// capture and queues the held tail as a final block before the hold ends; only a full recognition backlog withholds it,
    /// and that marks the gap here first. A gap reported while the attempt is pending is in audio after the release.
    func markGap(_ recoveryNotice: String) {
        guard isActive else { return }
        attemptHadGap = true
        setRecoveryNotice(recoveryNotice)
    }

    /// A recognition failure over the held range marks the attempt partial.
    func noteRecognitionFailure(for job: AudioJob) {
        guard let attempt = currentAttempt, attempt.sessionID == job.sessionID,
              attempt.state == .capturing || attempt.state == .recognizing,
              job.startedAt.addingTimeInterval(job.offset + AudioClock.seconds(samples: job.samples.count)) > attempt.startedAt,
              job.startedAt.addingTimeInterval(job.offset - (job.isFinal ? 2 : 0)) < (attempt.endedAt ?? .distantFuture) else { return }
        attemptHadGap = true
        setRecoveryNotice("Some dictation could not be recognized. The recognized parts were kept for review.")
    }

    /// Clear in Dictations drops the live attempt along with the rows.
    func discardForHistoryReset() {
        if let id = currentAttempt?.id { discardedAttemptIDs.insert(id) }
        activePersistence?.close(); activePersistence = nil
        recoveryTask?.cancel(); recoveryTask = nil
        currentAttempt = nil; isActive = false; isPending = false
        speakerMute.end(); highlight.hide(); input.discardTarget()
    }

    /// Rows deleted from Dictations must not come back through a pending attempt built on them.
    func discard(ids: [String]) {
        discardedAttemptIDs.formUnion(ids)
        if let id = currentAttempt?.id, ids.contains(id) {
            activePersistence?.close()
            activePersistence = nil
        }
    }

    /// Explicitly invalidates the active hold's incremental recovery cache (e.g. after cleanup, relabel, or deletion).
    func invalidateRecoveryCache() {
        activePersistence?.invalidate()
    }

    func waitForRecovery() async {
        if let recoveryTask { await recoveryTask.value }
        await library.storeExecutor.flush()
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
            if currentAttempt?.id == id {
                input.discardTarget()
                isPending = false
                attemptEndOffset = nil
                if let session = currentAttempt?.sessionID, library.sessionIsDeleted(session) { currentAttempt = nil }
                recoveryTask = nil
            }
        }
        defer { if !isActive && currentAttempt?.id == id { highlight.hide() } }
        // Every released hold records one timing; one that never finishes is recorded as cancelled.
        var timing = Timing(released: released)
        defer {
            let job = timing.job
            recordPerformance(job)
            let latency: [UsageCounter] = job.outcome == .completed ? [.dictationLatency(.init(seconds: job.completionSeconds))] : []
            library.countUsage([.dictation(job.outcome)] + latency)
        }
        guard let started = currentAttempt, started.id == id else { return }
        timing.holdSeconds = max(0, (started.endedAt ?? started.startedAt).timeIntervalSince(started.startedAt))
        // A stalled recognizer keeps the rest of the hold queued for a restart; what it answered so far is saved for review, as after a gap.
        let stalled = !(await transcriber.waitUntilProcessed(sessionID: started.sessionID, through: throughOffset))
        if stalled { attemptHadGap = true }
        timing.recognitionSeconds = timing.sinceRelease
        guard await isCurrentAfterDeletion(id, session: started.sessionID),
              var attempt = currentAttempt, attempt.id == id else { return }
        do {
            let store = library.store
            let lowerBound = attempt.startedAt
            let upperBound = attempt.endedAt ?? now()
            let read = library.storeExecutor.submit {
                try store?.recoveryText(from: lowerBound, through: upperBound) ?? ""
            }
            let raw = try await read.value
            guard await isCurrentAfterDeletion(id, session: started.sessionID) else { return }
            let prepared = DictationCleanup.prepare(raw, vocabulary: vocabulary)
            var text = prepared.text
            if settings.bool(JotDefaultsKey.cleanUpDictation), prepared.needsProseCleanup, !text.isEmpty {
                let began = Timing.now
                let cleaned = await cleanup.cleanDictation(text)
                text = cleaned.text
                timing.cleanupSeconds = max(0, Timing.now - began)
                timing.cleanupOutcome = cleaned.outcome.rawValue
            }
            guard await isCurrentAfterDeletion(id, session: started.sessionID) else { return }
            attempt.text = text
            attempt.hasGap = attemptHadGap
            attempt.updatedAt = now()
            if text.isEmpty || attemptHadGap {
                attempt.state = .deliveryFailed
                // Current before the save: a listening block recognized meanwhile must not save the attempt back as recognizing.
                if activePersistence?.attemptID == attempt.id { activePersistence?.close(); activePersistence = nil }
                currentAttempt = attempt
                try await save(attempt)
                guard await isCurrentAfterDeletion(id, session: started.sessionID) else { return }
                currentAttempt = attempt
                if stalled {
                    setRecoveryNotice("Recognition stalled; the words recognized before it stalled were saved. They were not inserted automatically.")
                    setNotice("Dictation was not finished: recognition stalled. Choose Unload Models, then Resume, to restart it.")
                } else if attemptHadGap {
                    setRecoveryNotice("Partial dictation was saved after an audio gap. It was not inserted automatically.")
                    setNotice("Dictation has an audio gap; review the saved text before retrying.")
                } else {
                    setRecoveryNotice("No speech was recognized for that hold. Recent listening history is still available.")
                    setNotice("No text to insert.")
                }
                timing.finish(attemptHadGap ? .failed : .noSpeech)
            } else {
                attempt.state = .ready
                if activePersistence?.attemptID == attempt.id { activePersistence?.close(); activePersistence = nil }
                currentAttempt = attempt
                try await save(attempt)
                guard await isCurrentAfterDeletion(id, session: started.sessionID) else { return }
                // History gets one durable dictation row, while the underlying listening
                // timeline remains the recognition source of truth.
                if !discardedAttemptIDs.contains(attempt.id) {
                    let duration = max(0, (attempt.endedAt ?? attempt.updatedAt).timeIntervalSince(attempt.startedAt))
                    let row = Transcript(id: attempt.id, sessionID: attempt.sessionID,
                        startedAt: attempt.startedAt, startSeconds: 0, endSeconds: duration,
                        text: text, mode: "dictation")
                    // The row belongs to the listening session too, so Live shows it once it is saved.
                    do {
                        if let store = library.store {
                            let write = library.storeExecutor.submit { try store.append(row) }
                            try await write.value
                            if await isCurrentAfterDeletion(id, session: started.sessionID) { library.appendLive([row]) }
                        }
                    } catch {
                        // A row that cannot be saved is left out of History and Live; the attempt is saved and still delivers.
                    }
                }
                guard await isCurrentAfterDeletion(id, session: started.sessionID) else { return }
                currentAttempt = attempt
                if let delivery = await deliverAttempt(attempt) {
                    timing.deliverySeconds = delivery.seconds
                    timing.finish(delivery.outcome, at: delivery.finishedUptime)
                }
            }
        } catch {
            guard await isCurrentAfterDeletion(id, session: started.sessionID) else { return }
            // Still recognizing means reading the held range failed, so the text is the words the blocks saved.
            if attempt.state == .recognizing {
                attempt.text = DictationCleanup.prepare(attempt.text, vocabulary: vocabulary).text
            }
            attempt.state = .deliveryFailed; attempt.updatedAt = now()
            if activePersistence?.attemptID == attempt.id { activePersistence?.close(); activePersistence = nil }
            currentAttempt = attempt
            try? await save(attempt)
            guard await isCurrentAfterDeletion(id, session: started.sessionID) else { return }
            currentAttempt = attempt
            setRecoveryNotice("Dictation was saved but could not be finished. Choose Review saved dictation to copy the saved text.")
            setNotice("Dictation: \(error.localizedDescription)")
            timing.finish(.failed)
        }
        library.refreshRecent()
    }

    /// Returns how delivery ended and how long insertion took, or nil when the attempt was discarded.
    @discardableResult
    private func deliverAttempt(_ original: DictationAttempt) async -> (outcome: PerformanceJob.Outcome, seconds: Double, finishedUptime: Double)? {
        var attempt = original
        guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return nil }
        let began = Timing.now
        do {
            let delivery = try await deliver(input, attempt.text)
            let finished = Timing.now
            library.countUsage([.delivery(verified: delivery.verified, path: delivery.path)])
            let timing = (outcome: delivery.verified ? PerformanceJob.Outcome.completed : .deliveryUnverified,
                          seconds: max(0, finished - began), finishedUptime: finished)
            guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return nil }
            attempt.state = delivery.verified ? .delivered : .deliveryUnverified
            attempt.updatedAt = now()
            currentAttempt = attempt
            do { try await save(attempt) }
            catch {
                guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return nil }
                setRecoveryNotice("Text was sent, but its delivery record could not be saved. Check the field before copying saved text to avoid duplicates.")
                setNotice("Could not save delivery status: \(error.localizedDescription)")
                return timing
            }
            guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return nil }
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
        } catch {
            let finished = Timing.now
            library.countUsage([.insertion(.failed)])
            guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return nil }
            attempt.state = .deliveryFailed; attempt.updatedAt = now()
            try? await save(attempt)
            guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return nil }
            currentAttempt = attempt
            setRecoveryNotice(attempt.hasGap
                ? "Partial dictation was saved. Choose Review saved dictation to copy the recognized portion."
                : "Dictation was saved. Choose Review saved dictation to copy it.")
            setNotice("Text was not inserted: \(error.localizedDescription)")
            return (.failed, max(0, finished - began), finished)
        }
    }

    /// Each recognized block inside the hold incrementally refreshes the saved attempt text, so a crash mid-hold loses only the unrecognized tail without rescanning the entire hold.
    func updateAttemptText(for job: AudioJob) {
        guard let attempt = currentAttempt, attempt.sessionID == job.sessionID,
              !discardedAttemptIDs.contains(attempt.id),
              attempt.state == .capturing || attempt.state == .recognizing,
              let store = library.store else { return }
        let persistence: AttemptPersistenceState
        if let existing = activePersistence, existing.attemptID == attempt.id {
            persistence = existing
        } else {
            let created = AttemptPersistenceState(attempt: attempt)
            activePersistence = created
            persistence = created
        }
        let upperBound = attempt.endedAt ?? now()
        let updatedAt = now()
        let hadGap = attemptHadGap
        guard persistence.enqueueUpdate(
            state: attempt.state, endedAt: attempt.endedAt,
            upperBound: upperBound, updatedAt: updatedAt, hadGap: hadGap
        ) else { return }

        let operation = library.storeExecutor.submit { () throws -> DictationAttempt? in
            try persistence.drain(using: store)
        }
        let owner = self.owner
        Task { [weak self] in
            defer { withExtendedLifetime(owner) {} }
            guard let self else { return }
            do {
                guard let updated = try await operation.value,
                      await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID),
                      let current = currentAttempt,
                      current.state == .capturing || current.state == .recognizing else { return }
                var applied = updated
                applied.state = current.state
                if let currentEnd = current.endedAt { applied.endedAt = currentEnd }
                currentAttempt = applied
                if isActive { setRecoveryNotice("Dictation is being saved as you speak.") }
            } catch {
                if await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID),
                   let current = currentAttempt,
                   current.state == .capturing || current.state == .recognizing {
                    setRecoveryNotice("Speech is still being recognized, but the recovery record could not be updated.")
                }
            }
        }
    }

    /// A hold cut short by quit saved only the words as recognized. Launch converts symbols, vocabulary, and hesitations once so recovery inserts dictation text; the optional model cleanup that release runs is skipped.
    func finalizeInterruptedAttempts() async throws {
        let store = library.store, vocabulary = currentVocabulary()
        try await library.storeExecutor.submit {
            try store?.finalizeInterruptedDictationAttempts(converting: { words in
                DictationCleanup.prepare(words, vocabulary: vocabulary).text
            })
        }.value
    }

    /// A snapshot for explicit review/copy. It never acquires a field, starts capture, generates text,
    /// consumes the attempt, or substitutes ambient speech. Reopening review reads the store again.
    public func savedDictationForReview() async throws -> DictationAttempt? {
        guard !isActive, !isPending else {
            throw JotError.message("Finish the current dictation before reviewing saved text.")
        }
        guard let store = library.store else { throw JotError.message("Saved history is unavailable.") }
        return try await library.storeExecutor.perform {
            try store.latestRecoverableDictationAttempt()
        }
    }
}

/// Lock-protected incremental recovery state for one active dictation hold.
/// Coalesces bursts of recognized blocks onto one `storeExecutor` drain while preserving exact FIFO ordering
/// against `end()`, `cancelTap()`, and `storeExecutor.flush()`.
private final class AttemptPersistenceState: @unchecked Sendable {
    private let lock = NSLock()
    let attemptID: String
    let sessionID: String
    let startedAt: Date
    private var state: DictationAttempt.State
    private var endedAt: Date?
    private var hadGap: Bool
    private var pendingUpperBound: Date?
    private var pendingUpdatedAt: Date?
    private var hasPendingUpdate = false
    private var scheduled = false
    private var closed = false
    private var invalidationEpoch: UInt64 = 0
    private var lastSavedText: String?
    private var lastSavedHasGap: Bool?
    private var lastSavedState: DictationAttempt.State?
    private var lastSavedEndedAt: Date?
    private var window: RecoveryTextWindow

    init(attempt: DictationAttempt) {
        self.attemptID = attempt.id
        self.sessionID = attempt.sessionID
        self.startedAt = attempt.startedAt
        self.state = attempt.state
        self.endedAt = attempt.endedAt
        self.hadGap = attempt.hasGap
        self.window = RecoveryTextWindow(lowerBound: attempt.startedAt)
    }

    var latestSavedText: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastSavedText
    }

    func enqueueUpdate(state: DictationAttempt.State, endedAt: Date?, upperBound: Date, updatedAt: Date, hadGap: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        self.state = state
        if let endedAt { self.endedAt = endedAt }
        self.hadGap = self.hadGap || hadGap
        if let existing = pendingUpperBound {
            pendingUpperBound = max(existing, upperBound)
        } else {
            pendingUpperBound = upperBound
        }
        pendingUpdatedAt = updatedAt
        hasPendingUpdate = true
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    func transitionToRecognizing(endedAt: Date) {
        lock.lock()
        self.state = .recognizing
        self.endedAt = endedAt
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        invalidationEpoch &+= 1
        window.invalidate()
        lastSavedText = nil
        lock.unlock()
    }

    func close() {
        lock.lock()
        closed = true
        hasPendingUpdate = false
        lock.unlock()
    }

    func drain(using store: TranscriptStore) throws -> DictationAttempt? {
        var latestSaved: DictationAttempt?
        do {
            while true {
                lock.lock()
                if closed || !hasPendingUpdate {
                    scheduled = false
                    lock.unlock()
                    return latestSaved
                }
                let epoch = invalidationEpoch
                let targetUpper = endedAt ?? pendingUpperBound ?? startedAt
                let targetUpdated = pendingUpdatedAt ?? targetUpper
                let stepGap = hadGap
                var workingWindow = window
                let previousText = lastSavedText
                let previousGap = lastSavedHasGap
                let previousState = lastSavedState
                let previousEndedAt = lastSavedEndedAt
                hasPendingUpdate = false
                lock.unlock()

                let text = try store.updateRecoveryText(&workingWindow, through: targetUpper)

                var attemptToSave: DictationAttempt?
                var retryAfterInvalidation = false
                lock.lock()
                if closed {
                    scheduled = false
                    lock.unlock()
                    return nil
                }
                if invalidationEpoch != epoch {
                    hasPendingUpdate = true
                    retryAfterInvalidation = true
                } else {
                    window = workingWindow
                    let effectiveState = state
                    let effectiveEndedAt = endedAt
                    let effectiveGap = hadGap || stepGap
                    let changed = text != previousText || effectiveGap != previousGap ||
                        effectiveState != previousState || effectiveEndedAt != previousEndedAt
                    if !text.isEmpty && changed {
                        attemptToSave = DictationAttempt(
                            id: attemptID, sessionID: sessionID,
                            startedAt: startedAt, endedAt: effectiveEndedAt,
                            text: text, state: effectiveState,
                            hasGap: effectiveGap, updatedAt: targetUpdated
                        )
                    }
                }
                lock.unlock()

                if retryAfterInvalidation { continue }

                if let updated = attemptToSave {
                    lock.lock()
                    let isClosed = closed
                    lock.unlock()
                    if isClosed {
                        lock.lock(); scheduled = false; lock.unlock()
                        return nil
                    }
                    try store.saveDictationAttempt(updated)
                    lock.lock()
                    lastSavedText = updated.text
                    lastSavedHasGap = updated.hasGap
                    lastSavedState = updated.state
                    lastSavedEndedAt = updated.endedAt
                    lock.unlock()
                    latestSaved = updated
                }
            }
        } catch {
            lock.lock()
            scheduled = false
            lock.unlock()
            throw error
        }
    }
}
