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
    /// True while a single-tap mic key dictation is streaming phrases live into the focused field.
    public private(set) var isLiveMode = false
    /// Key to replay once a Return-ended live dictation flushes its trailing audio.
    public struct SubmitKey: Equatable, Sendable {
        public let keyCode: UInt16
        public let modifiers: ShortcutModifiers
        public init(keyCode: UInt16, modifiers: ShortcutModifiers) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
    }
    /// External controllers read capture, recognition and delivery from this.
    var currentAttempt: DictationAttempt? { recovery.currentAttempt }
    let recovery: DictationRecovery
    private var ticket = UUID()
    private var started = Date()
    private var attemptStartOffset = 0.0
    private var attemptEndOffset: Double?
    private var recoveryTask: Task<Void, Never>?
    private var liveEligibleAt = 0.0
    private var liveBuffer = LiveDictationBuffer()
    private var volatileCommitter = LiveVolatileCommitter()
    private var liveHoldBackPrefixes = Set<[String]>()
    private var receivedLiveStreamEmission = false
    private var liveQueue: [String] = []
    private var liveDeliveryTask: Task<Void, Never>?
    private var liveAllVerified = true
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
    private let submitKey: @MainActor (DictationInput, UInt16, ShortcutModifiers) async -> Void
    private let liveEnded: () -> Void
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
         submitKey: @escaping @MainActor (DictationInput, UInt16, ShortcutModifiers) async -> Void = { input, keyCode, modifiers in
             await input.postSubmitKey(keyCode: keyCode, modifiers: modifiers)
         },
         liveEnded: @escaping () -> Void = {},
         now: @escaping @MainActor () -> Date, currentVocabulary: @escaping () -> PersonalVocabulary,
         shortcut: @escaping () -> DictationShortcut, canHold: @escaping () -> Bool, closeChunk: @escaping () -> Void,
         markPerformance: @escaping (PerformanceEventKind) -> Void, recordPerformance: @escaping (PerformanceJob) -> Void,
         setNotice: @escaping (String) -> Void, setRecoveryNotice: @escaping (String) -> Void,
         stateWillChange: @escaping () -> Void, stateChanged: @escaping () -> Void) {
        self.owner = owner; self.timeline = timeline; self.library = library; self.cleanup = cleanup; self.transcriber = transcriber
        self.input = input; self.settings = settings; self.deliver = deliver; self.submitKey = submitKey; self.liveEnded = liveEnded; self.now = now
        self.currentVocabulary = currentVocabulary; self.shortcut = shortcut; self.canHold = canHold; self.closeChunk = closeChunk
        self.markPerformance = markPerformance; self.recordPerformance = recordPerformance
        self.setNotice = setNotice; self.setRecoveryNotice = setRecoveryNotice
        self.stateWillChange = stateWillChange; self.stateChanged = stateChanged
        self.recovery = DictationRecovery(owner: owner, library: library, now: now, setRecoveryNotice: setRecoveryNotice)
    }

    isolated deinit {
        liveDeliveryTask?.cancel()
        recoveryTask?.cancel()
        recovery.closeActivePersistence()
    }

    /// True while release work or recovery is still finishing; the harness waits on it.
    var isBusy: Bool { isPending || recoveryTask != nil || liveDeliveryTask != nil }
    var recoveryRunning: Bool { recoveryTask != nil }

    func begin() {
        guard canHold(), !isPending, !isActive else { return }
        // Close the pre-gesture chunk so the held range starts on an exact timeline
        // boundary even when the target field could not be acquired.
        closeChunk()
        if settings.bool(JotDefaultsKey.muteSpeakersDuringDictation) { speakerMute.begin() }
        vocabulary = currentVocabulary()
        liveHoldBackPrefixes = vocabulary.dictationMultiWordPrefixes()
        cleanup.cancelDictationCleanup()
        attemptStartOffset = timeline.ambientOffset
        liveBuffer = LiveDictationBuffer()
        volatileCommitter.reset()
        receivedLiveStreamEmission = false
        liveQueue.removeAll()
        liveDeliveryTask?.cancel(); liveDeliveryTask = nil
        liveAllVerified = true
        started = timeline.sessionStarted.addingTimeInterval(timeline.ambientOffset)
        ticket = UUID()
        isLiveMode = input.isLiveTap
        liveEligibleAt = isLiveMode ? ProcessInfo.processInfo.systemUptime + ShortcutTracker.doubleTapMaximumInterval : 0
        isActive = true
        _ = recovery.beginAttempt(id: ticket.uuidString, sessionID: timeline.sessionID, startedAt: started)
        if settings.bool(JotDefaultsKey.highlightTargetField) { highlight.show(follow: { [weak self] in self?.input.targetFrame() }) }
        markPerformance(.dictationStarted)
        if isLiveMode {
            setNotice("Dictating… press Return, click Send, or tap \(shortcut().displayName) to stop.")
        } else {
            setNotice("Listening for dictation… release \(shortcut().displayName) to insert.")
        }
    }

    /// Transitions an active mic-key capture into live-streaming tap mode.
    func latch(eligibleAfter delay: TimeInterval = ShortcutTracker.doubleTapMaximumInterval) {
        guard isActive, !isLiveMode else { return }
        isLiveMode = true
        liveEligibleAt = ProcessInfo.processInfo.systemUptime + max(0, delay)
        setNotice("Dictating… press Return, click Send, or tap \(shortcut().displayName) to stop.")
    }

    /// Receives real-time volatile and finalized emissions pushed straight from a streaming recognition engine
    /// during latched live-tap dictation, committing stable leading words before waiting for a phrase pause.
    func receiveLiveEmission(_ emission: LiveSpeechEmission) {
        guard isLiveMode, isActive || isPending else { return }
        switch emission {
        case .reset:
            volatileCommitter.reset()
            return
        case .volatile(let text, let sessionStart, let sessionEnd):
            guard sessionEnd > attemptStartOffset + 0.001,
                  attemptEndOffset.map({ sessionStart < $0 + 0.001 }) ?? true else { return }
            receivedLiveStreamEmission = true
            let delta = volatileCommitter.observeVolatile(text: text, rangeEnd: sessionEnd, holdBackPrefixes: liveHoldBackPrefixes)
            enqueueLiveStreamDelta(delta)
        case .final(let text, let sessionStart, let sessionEnd):
            guard sessionEnd > attemptStartOffset + 0.001,
                  attemptEndOffset.map({ sessionStart < $0 + 0.001 }) ?? true else { return }
            receivedLiveStreamEmission = true
            let delta = volatileCommitter.observeFinal(text: text)
            enqueueLiveStreamDelta(delta)
        }
    }

    private func enqueueLiveStreamDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        let cleaned = vocabulary.applyingToDictation(DictationCleanup.applying(to: delta))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        liveQueue.append(cleaned)
        if isActive { kickLiveDelivery() }
    }

    /// Streams newly recognized rows into the focused field while latched live-tap dictation is active.
    /// Skipped when the streaming engine is already pushing volatile/final emissions directly.
    func receiveRecognizedRows(_ rows: [Transcript], for job: AudioJob) {
        guard isLiveMode, !receivedLiveStreamEmission, isActive || isPending,
              let attempt = recovery.currentAttempt, attempt.sessionID == job.sessionID else { return }
        if let end = attemptEndOffset, job.offset >= end - 0.001 { return }
        let jobEnd = job.offset + AudioClock.seconds(samples: job.samples.count)
        guard jobEnd > attemptStartOffset + 0.001 else { return }
        let relevant = rows.filter { row in
            row.endSeconds > attemptStartOffset + 0.001
                && (attemptEndOffset.map { row.startSeconds < $0 + 0.001 } ?? true)
        }
        let raw = relevant.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let prepared = DictationCleanup.prepare(raw, vocabulary: vocabulary).text
        guard !prepared.isEmpty else { return }
        liveQueue.append(prepared)
        if isActive { kickLiveDelivery() }
    }

    private func kickLiveDelivery() {
        guard liveDeliveryTask == nil, isActive, isLiveMode, !liveQueue.isEmpty else { return }
        let runTicket = ticket
        let eligibleAt = liveEligibleAt
        let owner = self.owner
        liveDeliveryTask = Task { [weak self] in
            defer { withExtendedLifetime(owner) {} }
            let remaining = eligibleAt - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            while !Task.isCancelled, let self, self.ticket == runTicket,
                  self.isActive, self.isLiveMode, !self.liveQueue.isEmpty {
                let nextChunk = self.liveQueue.removeFirst()
                var candidate = self.liveBuffer
                let delta = candidate.append(nextChunk)
                guard !delta.isEmpty else { continue }
                do {
                    let delivery = try await self.deliver(self.input, delta)
                    guard self.ticket == runTicket else { break }
                    self.liveBuffer = candidate
                    if !delivery.verified { self.liveAllVerified = false }
                    self.library.countUsage([.delivery(verified: delivery.verified, path: delivery.path)])
                    if Task.isCancelled { break }
                } catch {
                    if self.ticket == runTicket {
                        self.liveQueue.insert(nextChunk, at: 0)
                        if self.isActive && self.isLiveMode {
                            self.endLiveQuietly()
                        }
                    }
                    break
                }
            }
            if let self, self.ticket == runTicket {
                self.liveDeliveryTask = nil
                if !Task.isCancelled, self.isActive, self.isLiveMode, !self.liveQueue.isEmpty {
                    self.kickLiveDelivery()
                }
            }
        }
    }

    /// `releasedAt` is the key event's own time (system uptime). Latency is measured from it, so a stalled main thread that
    /// delays this call lengthens the figure instead of hiding in it. A time that is not from this clock falls back to now.
    func end(releasedAt eventTime: Double = ProcessInfo.processInfo.systemUptime) {
        if isLiveMode {
            endLive(releasedAt: eventTime, submit: nil)
            return
        }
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

    /// Finishes latched live-tap dictation, flushing any trailing spoken audio into the field and optionally replaying Return/Cmd+Return.
    func endLive(releasedAt eventTime: Double = ProcessInfo.processInfo.systemUptime, submit: SubmitKey?) {
        speakerMute.end()
        guard isActive, recovery.currentAttempt != nil else {
            isLiveMode = false
            highlight.hide()
            if let submit {
                let owner = self.owner
                Task { [weak self] in
                    defer { withExtendedLifetime(owner) {} }
                    guard let self else { return }
                    await self.submitKey(self.input, submit.keyCode, submit.modifiers)
                    self.input.discardTarget()
                }
            } else {
                input.discardTarget()
            }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let released = eventTime <= now && now - eventTime < 5 ? eventTime : now
        let runTicket = ticket
        closeChunk()
        isActive = false
        isPending = true
        highlight.process()
        markPerformance(.dictationReleased)
        let endedAt = timeline.sessionStarted.addingTimeInterval(timeline.ambientOffset)
        guard let attempt = recovery.beginRecognizing(endedAt: endedAt) else {
            isLiveMode = false
            isPending = false
            highlight.hide()
            input.discardTarget()
            return
        }
        attemptEndOffset = timeline.ambientOffset
        setNotice("Finishing dictation…")
        transcriber.kick()
        recoveryTask?.cancel()
        let owner = self.owner
        recoveryTask = Task { [weak self] in
            defer { withExtendedLifetime(owner) {} }
            await self?.finishLiveAttempt(id: attempt.id, ticket: runTicket,
                                          throughOffset: self?.attemptEndOffset ?? 0,
                                          releasedAt: released, submit: submit)
        }
    }

    /// Quietly ends live-tap dictation when the user clicks Send, changes focus, presses Escape, or begins typing.
    /// No further text is typed into the field; any already-typed words and trailing captured speech finish saving
    /// silently so nothing is lost from dictation history or Review saved dictation.
    func endLiveQuietly() {
        speakerMute.end(); highlight.hide()
        let inFlightDelivery = liveDeliveryTask
        inFlightDelivery?.cancel()
        input.discardTarget()
        liveEnded()
        guard isActive, recovery.currentAttempt != nil else {
            if !isPending {
                liveDeliveryTask = nil
                liveQueue.removeAll()
                isLiveMode = false
            }
            return
        }
        let runTicket = ticket
        closeChunk()
        isActive = false
        isPending = true
        let endedAt = timeline.sessionStarted.addingTimeInterval(timeline.ambientOffset)
        guard let attempt = recovery.beginRecognizing(endedAt: endedAt) else {
            liveDeliveryTask = nil
            liveQueue.removeAll()
            isLiveMode = false
            isPending = false
            return
        }
        attemptEndOffset = timeline.ambientOffset
        setNotice("")
        transcriber.kick()
        recoveryTask?.cancel()
        let owner = self.owner
        recoveryTask = Task { [weak self] in
            defer { withExtendedLifetime(owner) {} }
            await self?.finishQuietLiveAttempt(id: attempt.id, ticket: runTicket,
                                               throughOffset: self?.attemptEndOffset ?? 0,
                                               inFlightDelivery: inFlightDelivery)
        }
    }

    /// A tap explicitly discards only the current held intent. Continuous listening
    /// rows and earlier saved dictations remain untouched. A tap while paused never began a hold, so the finished
    /// attempt still in `currentAttempt`, perhaps one kept for review, is not this tap's to delete.
    func cancelTap() {
        speakerMute.end(); highlight.hide()
        let wasLiveActive = isActive && isLiveMode
        liveDeliveryTask?.cancel(); liveDeliveryTask = nil
        liveQueue.removeAll()
        input.discardTarget()
        guard isActive || isPending else { isLiveMode = false; return }
        markPerformance(.dictationCancelled)
        recovery.discardCurrentTap()
        recoveryTask?.cancel(); recoveryTask = nil
        volatileCommitter.reset(); receivedLiveStreamEmission = false
        isActive = false; isPending = false; isLiveMode = false; ticket = UUID()
        attemptEndOffset = nil
        if wasLiveActive { closeChunk() }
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
        liveDeliveryTask?.cancel(); liveDeliveryTask = nil
        liveQueue.removeAll()
        volatileCommitter.reset(); receivedLiveStreamEmission = false
        recoveryTask?.cancel(); recoveryTask = nil
        isActive = false; isPending = false; isLiveMode = false; attemptEndOffset = nil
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
        if let liveDeliveryTask { await liveDeliveryTask.value }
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

    private func finishQuietLiveAttempt(id: String, ticket runTicket: UUID, throughOffset: Double,
                                        inFlightDelivery: Task<Void, Never>?) async {
        defer {
            if ticket == runTicket {
                liveDeliveryTask = nil
                isLiveMode = false
                isPending = false
                attemptEndOffset = nil
                liveQueue.removeAll()
                volatileCommitter.reset()
                receivedLiveStreamEmission = false
                recovery.clearIfSessionDeleted(attemptID: id)
                recoveryTask = nil
            }
        }
        if let inFlightDelivery { await inFlightDelivery.value }
        guard let started = recovery.currentAttempt, started.id == id else { return }
        let stalled = !(await transcriber.waitUntilProcessed(sessionID: started.sessionID, through: throughOffset))
        if stalled { recovery.markStalledGap() }
        guard await recovery.isCurrentAfterDeletion(id, session: started.sessionID),
              var attempt = recovery.currentAttempt, attempt.id == id else { return }

        var combined = liveBuffer
        var undelivered = ""
        while !liveQueue.isEmpty {
            let nextChunk = liveQueue.removeFirst()
            let delta = combined.append(nextChunk)
            if !delta.isEmpty { undelivered += delta }
        }
        let fullText = combined.fullText
        if fullText.isEmpty {
            recovery.discardCurrentTap()
            return
        }

        attempt.text = fullText
        attempt.hasGap = recovery.attemptHadGap
        attempt.updatedAt = now()
        attempt.state = .ready
        if (try? await recovery.persistTransition(attempt)) == true {
            await recovery.appendDictationHistoryRow(for: attempt)
            if undelivered.isEmpty {
                _ = await recovery.persistDeliverySuccess(attempt, verified: liveAllVerified)
                setRecoveryNotice(liveAllVerified ? "Dictation inserted." : "Dictation was saved; check the field before retrying.")
            } else {
                _ = await recovery.persistDeliveryFailure(attempt)
                setRecoveryNotice("Trailing dictation was saved. Choose Review saved dictation to copy it.")
            }
        }
        library.refreshRecent()
    }

    private func finishLiveAttempt(id: String, ticket runTicket: UUID, throughOffset: Double,
                                   releasedAt released: Double, submit: SubmitKey?) async {
        defer {
            if ticket == runTicket {
                input.discardTarget()
                isLiveMode = false
                isPending = false
                attemptEndOffset = nil
                liveQueue.removeAll()
                volatileCommitter.reset()
                receivedLiveStreamEmission = false
                recovery.clearIfSessionDeleted(attemptID: id)
                recoveryTask = nil
            }
        }
        defer { if !isActive && ticket == runTicket { highlight.hide() } }
        var timing = Timing(released: released)
        defer {
            let job = timing.job
            recordPerformance(job)
            let latency: [UsageCounter] = job.outcome == .completed ? [.dictationLatency(.init(seconds: job.completionSeconds))] : []
            library.countUsage([.dictation(job.outcome)] + latency)
        }
        if let liveDeliveryTask { await liveDeliveryTask.value }
        guard let started = recovery.currentAttempt, started.id == id else { return }
        timing.holdSeconds = max(0, (started.endedAt ?? started.startedAt).timeIntervalSince(started.startedAt))
        let stalled = !(await transcriber.waitUntilProcessed(sessionID: started.sessionID, through: throughOffset))
        if stalled { recovery.markStalledGap() }
        timing.recognitionSeconds = timing.sinceRelease
        guard await recovery.isCurrentAfterDeletion(id, session: started.sessionID),
              var attempt = recovery.currentAttempt, attempt.id == id else { return }

        var tailDelta = ""
        while !liveQueue.isEmpty {
            let nextChunk = liveQueue.removeFirst()
            let delta = liveBuffer.append(nextChunk)
            if !delta.isEmpty { tailDelta += delta }
        }

        var deliveredVerified = !liveBuffer.fullText.isEmpty && liveAllVerified
        if !tailDelta.isEmpty {
            let began = Timing.now
            do {
                let delivery = try await deliver(input, tailDelta)
                timing.deliverySeconds = max(0, Timing.now - began)
                library.countUsage([.delivery(verified: delivery.verified, path: delivery.path)])
                if !delivery.verified { liveAllVerified = false }
                deliveredVerified = liveAllVerified
                if delivery.verified { highlight.finish() }
            } catch {
                timing.deliverySeconds = max(0, Timing.now - began)
                library.countUsage([.insertion(.failed)])
                liveAllVerified = false
                deliveredVerified = false
            }
        } else if !liveBuffer.fullText.isEmpty {
            highlight.finish()
        }

        if let submit, ticket == runTicket {
            await submitKey(input, submit.keyCode, submit.modifiers)
        }

        let fullText = liveBuffer.fullText
        if fullText.isEmpty {
            recovery.discardCurrentTap()
            setNotice("")
            timing.finish(.noSpeech)
            return
        }

        attempt.text = fullText
        attempt.hasGap = recovery.attemptHadGap
        attempt.updatedAt = now()
        attempt.state = .ready
        do {
            guard try await recovery.persistTransition(attempt) else { return }
            await recovery.appendDictationHistoryRow(for: attempt)
            _ = await recovery.persistDeliverySuccess(attempt, verified: deliveredVerified)
            setRecoveryNotice(deliveredVerified ? "Dictation inserted." : "Dictation was saved; check the field before retrying.")
            setNotice("")
            timing.finish(deliveredVerified ? .completed : .deliveryUnverified)
        } catch {
            setNotice("Could not save dictation record: \(error.localizedDescription)")
            timing.finish(.failed)
        }
        library.refreshRecent()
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
