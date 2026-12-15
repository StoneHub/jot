import Foundation

/// Explicit state machine for recording and capture lifecycle, orthogonal to `ServiceLifecycle` (which models
/// speech-model readiness). Consolidates capture activity, startup failure blocking, hold-only capture, pause
/// draining and automatic interruption reasons, input switching, update handoff, sleep/wake resume, and bounded
/// quit draining into one pure, testable value type.
public struct RecordingLifecycle: Equatable, Sendable {
    /// Why an automatic pause interrupted capture. Preserved after pause completion so the user and control
    /// surfaces continue to see why listening paused until Resume, manual Pause, or Quit.
    public enum PauseReason: String, Equatable, Sendable, CaseIterable {
        case sleep
        case audioConfigurationChanged
        case inputStalled

        public var noticeCode: ControlNotice {
            switch self {
            case .sleep: .pausedForSleep
            case .audioConfigurationChanged: .microphoneChanged
            case .inputStalled: .microphoneStopped
            }
        }

        public var message: String {
            switch self {
            case .sleep: "Paused for sleep."
            case .audioConfigurationChanged: "Audio input changed. Resume when ready."
            case .inputStalled: "Microphone stopped delivering audio. Resume to reconnect; a capture gap occurred."
            }
        }

        public var statusCaption: String {
            switch self {
            case .sleep: "Paused for sleep"
            case .audioConfigurationChanged: "Audio input changed"
            case .inputStalled: "Microphone stopped delivering audio"
            }
        }
    }

    public enum HoldPhase: Equatable, Sendable {
        case starting
        case active
    }

    public enum Phase: Equatable, Sendable {
        /// Startup failed (lock held, history key missing/denied, or unreadable store).
        /// Permanently blocks all capture routes for this launch while leaving Settings recovery accessible.
        case blocked(reason: String)
        /// No microphone intake and no capture transition in flight.
        /// Retains the last automatic pause reason until Resume, manual Pause, or Quit clears it.
        case idle(interruption: PauseReason? = nil)
        /// Loading models (possibly with microphone off when `listen == false`) or starting the microphone.
        case starting(listen: Bool)
        /// Continuous ambient capture is active.
        case listening
        /// Microphone is starting or active solely for a held dictation while paused.
        /// `promoteToListening` becomes true only if Resume/Start is explicitly requested during this hold.
        case holdOnly(HoldPhase, promoteToListening: Bool)
        /// Stopping capture and draining already-buffered speech and dictation recovery.
        case pausing(automatic: Bool, reason: PauseReason?, endedMeeting: Bool)
        /// Unloading speech models from memory.
        case unloading
        /// Ordinary Quit or app termination is draining boundedly with intake and late typing blocked.
        case quitting
        /// Final shutdown complete. No further transitions are accepted.
        case terminated
    }

    public enum PrepareDecision: Equatable, Sendable {
        case proceed
        case promotedActiveHold
        case blocked(String)
    }

    public enum PauseDecision: Equatable, Sendable {
        case ignored
        case clearedIdle(endedMeeting: Bool)
        case upgradedToManual(endedMeeting: Bool)
        case startDraining(outcome: PauseOutcome, reason: PauseReason?)
    }

    public enum PauseCompletion: Equatable, Sendable {
        case ignored
        case stalled
        case endedMeeting
        case preservedInterruption(PauseReason)
        case cleared
    }

    public enum HoldReleaseDecision: Equatable, Sendable {
        case ignored
        case stopMicrophone
        case keepListening
        case startListeningAfterCancelledHoldStart
    }

    public struct SleepDecision: Equatable, Sendable {
        public let shouldPause: Bool
        public let recordInterrupted: Bool
        public let reason: PauseReason?

        public init(shouldPause: Bool, recordInterrupted: Bool, reason: PauseReason?) {
            self.shouldPause = shouldPause
            self.recordInterrupted = recordInterrupted
            self.reason = reason
        }
    }

    public enum QuitDecision: Equatable, Sendable {
        case alreadyTerminated
        case alreadyQuitting
        case beginDrain(preserveUpdateHandoff: Bool)
    }

    public private(set) var phase: Phase = .idle(interruption: nil)
    /// Continuous listening intent: preserved across automatic pauses and cleared by manual Pause.
    public private(set) var ambientRequested: Bool = false
    /// Composite input-device switch spanning pause -> device change -> optional resume.
    public private(set) var switchingInput: Bool = false
    /// Verified app update is draining capture and preparing replacement handoff.
    public private(set) var preparingUpdate: Bool = false
    private var sleepPending = false
    private var sleeping = false

    public init() {}

    // MARK: Queries

    public var startupFailure: String? {
        if case .blocked(let reason) = phase { return reason }
        return nil
    }

    public var isBlocked: Bool { startupFailure != nil }
    public var isQuitting: Bool { phase == .quitting || phase == .terminated }
    public var isTerminated: Bool { phase == .terminated }

    public var isIdle: Bool {
        if case .idle = phase { return true }
        return false
    }

    /// Automatic pause reason still in effect while paused or pausing.
    public var lastInterruption: PauseReason? {
        switch phase {
        case .idle(let reason): reason
        case .pausing(true, let reason, _): reason
        default: nil
        }
    }

    public var isStarting: Bool {
        if case .starting = phase { return true }
        return false
    }

    public var isListening: Bool { phase == .listening }

    public var isHoldOnly: Bool {
        if case .holdOnly = phase { return true }
        return false
    }

    public var isHoldOnlyStarting: Bool {
        if case .holdOnly(.starting, _) = phase { return true }
        return false
    }

    public var isHoldOnlyActive: Bool {
        if case .holdOnly(.active, _) = phase { return true }
        return false
    }

    /// True when the microphone is actively feeding the timeline (ambient listening or active hold-only capture).
    public var isMicrophoneActive: Bool {
        switch phase {
        case .listening, .holdOnly(.active, _): true
        default: false
        }
    }

    /// True while the microphone is being started for listening or for a hold while paused.
    public var isMicrophoneStarting: Bool {
        switch phase {
        case .starting(let listen): listen
        case .holdOnly(.starting, _): true
        default: false
        }
    }

    public var isPausing: Bool {
        if case .pausing = phase { return true }
        return false
    }

    public var isUnloading: Bool { phase == .unloading }

    public var canChangeInput: Bool {
        !isBlocked && !isQuitting && !switchingInput && !preparingUpdate
    }

    /// Models loaded, microphone actively running, and no composite transition blocking a dictation hold.
    public func canHoldDictation(modelsLoaded: Bool) -> Bool {
        modelsLoaded && isMicrophoneActive && !switchingInput && !preparingUpdate
    }

    /// Models loaded, idle with microphone off, and free to start a hold-only microphone.
    public func canStartHoldOnly(modelsLoaded: Bool, dictationActive: Bool) -> Bool {
        modelsLoaded && isIdle && !dictationActive && !switchingInput && !preparingUpdate
    }

    /// Setup's Download loads models with the microphone off; picking a microphone then must not pause and cancel it.
    public func modelsOnlyLoadInFlight(captureRunning: Bool) -> Bool {
        phase == .starting(listen: false) && !ambientRequested && !captureRunning
    }

    /// Why Resume/prepare cannot start right now, or nil if it may proceed.
    public func prepareBlocker(diagnosticActive: Bool) -> String? {
        if case .blocked(let reason) = phase { return reason }
        if isQuitting { return "Jot is shutting down." }
        if preparingUpdate { return "Finishing the update…" }
        if isPausing { return "Pause is still saving captured speech. Resume when it finishes." }
        if isUnloading { return "Jot is releasing the models." }
        if diagnosticActive { return "Wait for the file diagnostic to finish before resuming listening." }
        return nil
    }

    /// Whether ordinary Quit has live capture, in-flight recognition/dictation, or pending store writes to drain.
    public func needsDrain(captureRunning: Bool, dictationActive: Bool, dictationBusy: Bool,
                           transcriberIdle: Bool, storePendingCount: Int) -> Bool {
        if isBlocked || isTerminated { return false }
        if preparingUpdate && !captureRunning && !isMicrophoneActive && !isPausing &&
            !dictationActive && !dictationBusy && transcriberIdle && storePendingCount == 0 {
            return false
        }
        return isMicrophoneActive || isPausing || isStarting || isHoldOnly || captureRunning ||
            dictationActive || dictationBusy || !transcriberIdle || storePendingCount > 0
    }

    // MARK: Transitions

    /// Fail loud and closed on startup error (history key missing/denied, unreadable store, or lock held).
    public mutating func failStartup(reason: String) {
        phase = .blocked(reason: reason)
        ambientRequested = false
        switchingInput = false
        preparingUpdate = false
        sleepPending = false
        sleeping = false
    }

    public mutating func clearAmbientRequest() {
        guard !isBlocked, !isQuitting else { return }
        ambientRequested = false
    }

    /// Records intent to prepare models and/or start listening, or promotes an active hold-only capture.
    public mutating func beginPrepare(listen: Bool, diagnosticActive: Bool) -> PrepareDecision {
        if let blocker = prepareBlocker(diagnosticActive: diagnosticActive) {
            return .blocked(blocker)
        }
        sleepPending = false
        if listen {
            ambientRequested = true
            if case .holdOnly(let holdPhase, _) = phase {
                phase = .holdOnly(holdPhase, promoteToListening: true)
                return .promotedActiveHold
            }
        }
        return .proceed
    }

    /// Marks model load or microphone restart in flight (called only after any download confirmation prompt passes).
    public mutating func markStarting(listen: Bool) {
        guard !isBlocked, !isQuitting, !isPausing, !isUnloading else { return }
        if case .idle = phase {
            phase = .starting(listen: listen)
        }
    }

    /// Transitions into active ambient listening once the microphone is running.
    @discardableResult
    public mutating func activateListening() -> Bool {
        switch phase {
        case .starting, .idle:
            guard ambientRequested else { return false }
            phase = .listening
            return true
        case .listening:
            return true
        default:
            return false
        }
    }

    /// Completes a model load or microphone start that did not transition into `.listening`.
    public mutating func finishStarting() {
        if case .starting = phase {
            phase = .idle(interruption: nil)
        }
    }

    // MARK: Hold-only capture while paused

    public mutating func beginHoldOnly(modelsLoaded: Bool, dictationActive: Bool) -> Bool {
        guard canStartHoldOnly(modelsLoaded: modelsLoaded, dictationActive: dictationActive) else { return false }
        phase = .holdOnly(.starting, promoteToListening: false)
        return true
    }

    @discardableResult
    public mutating func activateHoldOnly() -> Bool {
        guard case .holdOnly(.starting, let promote) = phase else { return false }
        phase = .holdOnly(.active, promoteToListening: promote)
        return true
    }

    public mutating func failHoldOnlyStart() {
        guard case .holdOnly(.starting, _) = phase else { return }
        phase = .idle(interruption: nil)
    }

    public mutating func releaseHoldOnly() -> HoldReleaseDecision {
        guard case .holdOnly(let holdPhase, let promote) = phase else { return .ignored }
        switch (holdPhase, promote) {
        case (.active, true):
            phase = .listening
            return .keepListening
        case (.active, false):
            phase = .idle(interruption: nil)
            return .stopMicrophone
        case (.starting, true):
            phase = .idle(interruption: nil)
            return .startListeningAfterCancelledHoldStart
        case (.starting, false):
            phase = .idle(interruption: nil)
            return .stopMicrophone
        }
    }

    // MARK: Pause

    public mutating func beginPause(automatic: Bool, reason: PauseReason? = nil,
                                    meetingTitle: String?, captureRunning: Bool) -> PauseDecision {
        guard !isBlocked, !isQuitting else { return .ignored }

        if !automatic {
            sleepPending = false
            if case .pausing(let wasAuto, _, let alreadyEnded) = phase {
                guard wasAuto else { return .ignored }
                ambientRequested = false
                let ended = alreadyEnded || meetingTitle != nil
                phase = .pausing(automatic: false, reason: nil, endedMeeting: ended)
                return .upgradedToManual(endedMeeting: meetingTitle != nil)
            }
            let wasActive = isListening || isStarting || isHoldOnly || captureRunning
            if !wasActive {
                ambientRequested = false
                let ended = meetingTitle != nil
                if case .idle = phase { phase = .idle(interruption: nil) }
                return .clearedIdle(endedMeeting: ended)
            }
            let outcome = PauseOutcome(automatic: false, ambientRequested: ambientRequested, meetingTitle: meetingTitle)
            ambientRequested = outcome.ambientRequested
            phase = .pausing(automatic: false, reason: nil, endedMeeting: outcome.endedMeeting)
            return .startDraining(outcome: outcome, reason: nil)
        }

        // Automatic pause
        if case .pausing(let wasAuto, let existingReason, let ended) = phase {
            if wasAuto, let reason, existingReason == nil {
                phase = .pausing(automatic: true, reason: reason, endedMeeting: ended)
            }
            return .ignored
        }
        let wasActive = isListening || isStarting || isHoldOnly || captureRunning
        guard wasActive else {
            if case .idle(let existing) = phase, let reason, existing == nil {
                phase = .idle(interruption: reason)
            }
            return .ignored
        }
        let outcome = PauseOutcome(automatic: true, ambientRequested: ambientRequested, meetingTitle: meetingTitle)
        ambientRequested = outcome.ambientRequested
        phase = .pausing(automatic: true, reason: reason, endedMeeting: false)
        return .startDraining(outcome: outcome, reason: reason)
    }

    public mutating func finishPause(stalled: Bool) -> PauseCompletion {
        guard case .pausing(let automatic, let reason, let endedMeeting) = phase else { return .ignored }
        phase = .idle(interruption: (automatic && !stalled) ? reason : nil)
        if stalled { return .stalled }
        if endedMeeting { return .endedMeeting }
        if automatic, let reason { return .preservedInterruption(reason) }
        return .cleared
    }

    // MARK: Model unload

    public mutating func beginUnload() -> Bool {
        guard !isBlocked, !isQuitting, isIdle else { return false }
        phase = .unloading
        return true
    }

    public mutating func finishUnload() {
        guard phase == .unloading else { return }
        phase = .idle(interruption: nil)
    }

    // MARK: Composite operations (input switch & app update)

    public mutating func beginInputSwitch() -> Bool {
        guard canChangeInput else { return false }
        switchingInput = true
        return true
    }

    public mutating func finishInputSwitch() {
        switchingInput = false
    }

    public mutating func beginUpdate() -> Bool {
        guard !isQuitting, !preparingUpdate else { return false }
        preparingUpdate = true
        sleepPending = false
        return true
    }

    public mutating func cancelUpdate() {
        preparingUpdate = false
    }

    // MARK: Sleep / wake

    public mutating func willSleep(captureRunning: Bool) -> SleepDecision {
        guard !isBlocked, !isQuitting else {
            return SleepDecision(shouldPause: false, recordInterrupted: false, reason: nil)
        }
        if !sleeping {
            sleeping = true
            let resumeListening: Bool
            switch phase {
            case .listening:
                resumeListening = true
            case .starting(let listen):
                resumeListening = listen && ambientRequested
            case .holdOnly(_, let promoteToListening):
                resumeListening = promoteToListening
            case .pausing(true, _, _):
                resumeListening = ambientRequested && switchingInput
            case .idle, .pausing, .unloading, .blocked, .quitting, .terminated:
                resumeListening = false
            }
            sleepPending = resumeListening
        }
        let interrupted = isMicrophoneActive || isStarting || isHoldOnlyStarting || captureRunning
        return SleepDecision(shouldPause: interrupted, recordInterrupted: interrupted, reason: interrupted ? .sleep : nil)
    }

    public mutating func didWake() {
        guard !isBlocked, !isQuitting else { return }
        sleeping = false
    }

    /// Consumes a pending post-sleep resume only when awake, idle, wanted, and not blocked by update/switch/quit.
    public mutating func takeSleepResume() -> Bool {
        guard !isBlocked, !isQuitting, !preparingUpdate, !switchingInput,
              sleepPending, !sleeping, isIdle, ambientRequested else { return false }
        sleepPending = false
        return true
    }

    // MARK: Quit / shutdown

    public mutating func beginQuit() -> QuitDecision {
        if phase == .terminated { return .alreadyTerminated }
        if phase == .quitting { return .alreadyQuitting }
        let preserveUpdate = preparingUpdate
        sleepPending = false
        sleeping = false
        switchingInput = false
        phase = .quitting
        return .beginDrain(preserveUpdateHandoff: preserveUpdate)
    }

    public mutating func markTerminated() {
        sleepPending = false
        sleeping = false
        switchingInput = false
        preparingUpdate = false
        phase = .terminated
    }

    /// Verification harness helper: places the state machine directly into active listening.
    public mutating func enterListeningForVerification() {
        ambientRequested = true
        phase = .listening
    }
}
