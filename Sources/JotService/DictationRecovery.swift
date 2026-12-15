import Foundation
import JotCore
import JotEngine

/// Owns durable dictation attempt recovery and persistence: the current attempt snapshot,
/// incremental coalescing writes during an active hold, discard/deletion guards, gap state,
/// durable dictation history rows, interrupted-hold finalization, and read-only review snapshots.
/// Separate from field effects and text delivery, which remain `DictationCoordinator`'s job.
@MainActor
final class DictationRecovery {
    enum DeliveryPersistenceOutcome {
        case saved(DictationAttempt)
        case saveFailed(Error)
        case discarded
    }

    /// External controllers read capture, recognition and delivery from this; the hint lets them read at once.
    private(set) var currentAttempt: DictationAttempt? {
        didSet {
            if oldValue?.state != currentAttempt?.state { ControlEvents.signal() }
        }
    }
    private(set) var attemptHadGap = false
    private var discardedAttemptIDs = Set<String>()
    /// Incremental, coalescing recovery persistence state for the active hold.
    private var activePersistence: AttemptPersistenceState?

    /// The service that owns this and its siblings. Tasks hold it until they finish so unowned closures remain valid.
    private unowned let owner: AnyObject
    private let library: SessionLibrary
    private let now: @MainActor () -> Date
    private let setRecoveryNotice: (String) -> Void

    init(owner: AnyObject, library: SessionLibrary, now: @escaping @MainActor () -> Date,
         setRecoveryNotice: @escaping (String) -> Void) {
        self.owner = owner
        self.library = library
        self.now = now
        self.setRecoveryNotice = setRecoveryNotice
    }

    isolated deinit {
        activePersistence?.close()
    }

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

    func isCurrent(_ id: String, session: String) -> Bool {
        !Task.isCancelled && !discardedAttemptIDs.contains(id) &&
        !library.sessionIsDeleted(session) && currentAttempt?.id == id
    }

    func isCurrentAfterDeletion(_ id: String, session: String) async -> Bool {
        guard !(await library.waitForDeletion(session)) else { return false }
        return isCurrent(id, session: session)
    }

    /// Starts durable tracking for a new held dictation and submits its initial `.capturing` record synchronously
    /// on the store queue before returning to the key callback.
    @discardableResult
    func beginAttempt(id: String, sessionID: String, startedAt: Date) -> DictationAttempt {
        attemptHadGap = false
        let attempt = DictationAttempt(id: id, sessionID: sessionID,
            startedAt: startedAt, state: .capturing, updatedAt: startedAt)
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
        return attempt
    }

    /// Transitions the active attempt to `.recognizing` and submits the updated record synchronously
    /// on the store queue before returning.
    func beginRecognizing(endedAt: Date) -> DictationAttempt? {
        guard var attempt = currentAttempt else { return nil }
        let clampedEnd = max(attempt.startedAt, endedAt)
        attempt.endedAt = clampedEnd
        attempt.state = .recognizing
        attempt.updatedAt = clampedEnd
        if attempt.text.isEmpty, let savedText = activePersistence?.latestSavedText, !savedText.isEmpty {
            attempt.text = savedText
        }
        currentAttempt = attempt
        activePersistence?.transitionToRecognizing(endedAt: clampedEnd)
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
        return attempt
    }

    /// Each recognized block inside the hold incrementally refreshes the saved attempt text, so a crash mid-hold
    /// loses only the unrecognized tail without rescanning the entire hold.
    func updateAttemptText(for job: AudioJob, isActive: Bool) {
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

    func markGap(_ recoveryNotice: String) {
        attemptHadGap = true
        setRecoveryNotice(recoveryNotice)
    }

    func markStalledGap() {
        attemptHadGap = true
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

    func readRecoveryText(for attempt: DictationAttempt) async throws -> String {
        let store = library.store
        let lowerBound = attempt.startedAt
        let upperBound = attempt.endedAt ?? now()
        let read = library.storeExecutor.submit {
            try store?.recoveryText(from: lowerBound, through: upperBound) ?? ""
        }
        return try await read.value
    }

    /// Persists a finalized attempt transition (`.ready` or `.deliveryFailed`), closing incremental persistence first
    /// so a concurrent listening block cannot overwrite the attempt back to `.recognizing`.
    /// Returns false when the attempt was discarded or its session was deleted while saving.
    func persistTransition(_ attempt: DictationAttempt) async throws -> Bool {
        closeActivePersistence(matching: attempt.id)
        currentAttempt = attempt
        try await save(attempt)
        guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return false }
        currentAttempt = attempt
        return true
    }

    /// History gets one durable dictation row, while the underlying listening timeline remains the recognition source of truth.
    /// A row that cannot be saved is left out of History and Live; the attempt is saved and still delivers.
    func appendDictationHistoryRow(for attempt: DictationAttempt) async {
        guard !discardedAttemptIDs.contains(attempt.id) else { return }
        let duration = max(0, (attempt.endedAt ?? attempt.updatedAt).timeIntervalSince(attempt.startedAt))
        let row = Transcript(id: attempt.id, sessionID: attempt.sessionID,
            startedAt: attempt.startedAt, startSeconds: 0, endSeconds: duration,
            text: attempt.text, mode: "dictation")
        // The row belongs to the listening session too, so Live shows it once it is saved.
        do {
            if let store = library.store {
                let write = library.storeExecutor.submit { try store.append(row) }
                try await write.value
                if await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) { library.appendLive([row]) }
            }
        } catch {
            // A row that cannot be saved is left out of History and Live; the attempt is saved and still delivers.
        }
    }

    /// Fallback persistence when finishing an attempt throws before delivery begins.
    /// Returns false when the attempt was discarded or its session was deleted.
    func persistFailureFallback(for original: DictationAttempt, vocabulary: PersonalVocabulary) async -> Bool {
        guard await isCurrentAfterDeletion(original.id, session: original.sessionID) else { return false }
        var attempt = original
        // Still recognizing means reading the held range failed, so the text is the words the blocks saved.
        if attempt.state == .recognizing {
            attempt.text = DictationCleanup.prepare(attempt.text, vocabulary: vocabulary).text
        }
        attempt.state = .deliveryFailed
        attempt.updatedAt = now()
        closeActivePersistence(matching: attempt.id)
        currentAttempt = attempt
        try? await save(attempt)
        guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return false }
        currentAttempt = attempt
        return true
    }

    /// Persists the attempt state after field delivery completes without throwing (`.delivered` or `.deliveryUnverified`).
    func persistDeliverySuccess(_ original: DictationAttempt, verified: Bool) async -> DeliveryPersistenceOutcome {
        guard await isCurrentAfterDeletion(original.id, session: original.sessionID) else { return .discarded }
        var attempt = original
        attempt.state = verified ? .delivered : .deliveryUnverified
        attempt.updatedAt = now()
        currentAttempt = attempt
        do { try await save(attempt) }
        catch {
            guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return .discarded }
            return .saveFailed(error)
        }
        guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return .discarded }
        return .saved(attempt)
    }

    /// Persists `.deliveryFailed` after field delivery throws. Returns the saved attempt if still current, or nil if discarded.
    func persistDeliveryFailure(_ original: DictationAttempt) async -> DictationAttempt? {
        guard await isCurrentAfterDeletion(original.id, session: original.sessionID) else { return nil }
        var attempt = original
        attempt.state = .deliveryFailed
        attempt.updatedAt = now()
        try? await save(attempt)
        guard await isCurrentAfterDeletion(attempt.id, session: attempt.sessionID) else { return nil }
        currentAttempt = attempt
        return attempt
    }

    /// Explicitly discards the active tap attempt and removes its row from storage in FIFO store order.
    func discardCurrentTap() {
        if let id = currentAttempt?.id {
            discardedAttemptIDs.insert(id)
            closeActivePersistence()
            if let store = library.store {
                let operation = library.storeExecutor.submit { try store.deleteDictationAttempt(id: id) }
                Task { try? await operation.value }
            }
        }
        currentAttempt = nil
        attemptHadGap = false
    }

    /// Drops the live attempt alongside a full history reset.
    func discardForHistoryReset() {
        if let id = currentAttempt?.id { discardedAttemptIDs.insert(id) }
        closeActivePersistence()
        currentAttempt = nil
        attemptHadGap = false
    }

    /// Rows deleted from Dictations must not come back through a pending attempt built on them.
    func discard(ids: [String]) {
        discardedAttemptIDs.formUnion(ids)
        if let id = currentAttempt?.id, ids.contains(id) {
            closeActivePersistence()
        }
    }

    /// Explicitly invalidates the active hold's incremental recovery cache (e.g. after cleanup, relabel, or deletion).
    func invalidateCache() {
        activePersistence?.invalidate()
    }

    func clearIfSessionDeleted(attemptID: String) {
        if currentAttempt?.id == attemptID, let session = currentAttempt?.sessionID, library.sessionIsDeleted(session) {
            currentAttempt = nil
        }
    }

    func closeActivePersistence(matching attemptID: String? = nil) {
        if let attemptID {
            guard activePersistence?.attemptID == attemptID else { return }
        }
        activePersistence?.close()
        activePersistence = nil
    }

    func flush() async {
        await library.storeExecutor.flush()
    }

    /// A hold cut short by quit saved only the words as recognized. Launch converts symbols, vocabulary, and hesitations
    /// once so recovery inserts dictation text; the optional model cleanup that release runs is skipped.
    func finalizeInterruptedAttempts(vocabulary: PersonalVocabulary) async throws {
        let store = library.store
        try await library.storeExecutor.submit {
            try store?.finalizeInterruptedDictationAttempts(converting: { words in
                DictationCleanup.prepare(words, vocabulary: vocabulary).text
            })
        }.value
    }

    /// A read-only snapshot for explicit review/copy. Never acquires a field, starts capture, generates text,
    /// consumes the attempt, or substitutes ambient speech.
    func savedAttemptForReview() async throws -> DictationAttempt? {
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
