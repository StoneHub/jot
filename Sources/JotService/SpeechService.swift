import AppKit
import AVFoundation
import Combine
import Foundation
import JotCore
import JotEngine

@MainActor
public final class SpeechService: ObservableObject {
    public let dependencies: SpeechServiceDependencies
    public let capture: CaptureController
    let storeExecutor = StoreExecutor()
    public lazy var library: SessionLibrary = SessionLibrary(owner: self, settings: settings, executor: storeExecutor,
        setNotice: { [unowned self] in notice = $0 }, relabelsWillChange: { [unowned self] in objectWillChange.send() },
        isSessionSettled: { [weak self] in self?.sessionIsSettled($0) ?? true },
        isApplyingPass: { [weak self] in self?.speakers.isApplyingPass($0) ?? false })
    public lazy var speakers: SpeakerRecognizer = {
        let recognizer = SpeakerRecognizer(pass: pipeline.speakerPass, owner: self, library: library, settings: settings,
            recordEvent: { [unowned self] in recordEvent($0, $1, duration: $2, session: $3) }, setNotice: { [unowned self] in notice = $0 })
        recognizer.tuningAudioDirectory = dependencies.dataDirectory().appendingPathComponent("tuning-audio", isDirectory: true)
        return recognizer
    }()
    public lazy var dictation: DictationCoordinator = DictationCoordinator(owner: self, timeline: timeline, library: library,
        cleanup: cleanup, transcriber: transcriber, input: input, settings: settings,
        deliver: { [weak self] input, text in
            guard let self, !self.recording.isQuitting, !self.recording.isBlocked else {
                throw DictationInput.InputError.targetChanged
            }
            return try await self.dependencies.deliver(input, text)
        }, submitKey: { [weak self] input, keyCode, modifiers in
            guard let self, !self.recording.isQuitting, !self.recording.isBlocked else { return }
            await self.dependencies.submitKey(input, keyCode, modifiers)
        }, liveEnded: { [weak self] in
            self?.pausedHold.release()
        }, now: dependencies.now,
        currentVocabulary: { [unowned self] in vocabulary }, shortcut: { [unowned self] in shortcut },
        canHold: { [unowned self] in canHoldDictation }, closeChunk: { [unowned self] in closeChunk() },
        markPerformance: { [unowned self] in markPerformance($0) }, recordPerformance: { [unowned self] in recordPerformance($0) },
        setNotice: { [unowned self] in notice = $0 }, setRecoveryNotice: { [unowned self] in recoveryNotice = $0 },
        stateWillChange: { [unowned self] in objectWillChange.send() }, stateChanged: { [unowned self] in refreshShortcutEligibility() })
    /// What agents told Jot lately, for suggestions. In memory only; see AgentContext.
    let agentContext = AgentContext()
    /// Anonymous daily usage counts for Jot's analytics, while Share usage counts is on. See docs/ANALYTICS.md.
    lazy var usageReporter = UsageReporter(library: library, settings: settings)
    lazy var suggestions: SuggestionCoordinator = SuggestionCoordinator(input: input, store: { [weak self] in self?.library.store },
        history: { [weak self] in self?.suggestionHistory },
        countUsage: { [weak self] in self?.library.countUsage($0) },
        agentContext: agentContext,
        allowed: { [weak self] in self?.canRequestSuggestion == true },
        readsScreen: { [weak self] in self?.suggestionScreenContext == true },
        window: { [weak self] in TimeInterval((self?.suggestionWindowMinutes ?? 10) * 60) },
        matchesHeardSpeech: { [weak self] in self?.suggestionHeardMatches == true },
        userVoice: { [weak self] in self?.speakers.userVoice },
        model: ChosenModel(.suggestions, settings: settings),
        notice: { [weak self] in self?.notice = $0 })
    /// Fix typos uses its own provider route (defaulting to Apple Intelligence; migrated from legacy cleanup if previously enabled).
    lazy var typoFix = TypoFixCoordinator(input: input, model: ChosenModel(.typoFix, settings: settings),
        countUsage: { [weak self] in self?.library.countUsage($0) },
        shortcutName: { [weak self] in self?.effectiveTypoFixShortcut?.displayName },
        suggestionGesture: { [weak self] in self?.micKeyDictates == true ? "double-tap 🎤" : "double-tap Fn" },
        notice: { [weak self] in self?.notice = $0 })
    public lazy var timeline: ListeningTimeline = {
        let timeline = ListeningTimeline(settings: settings, library: library, speakers: speakers,
            transcriber: transcriber, now: dependencies.now, lowPowerMode: { [unowned self] in lowPowerMode() },
            isListening: { [unowned self] in ambientEnabled }, isDictating: { [unowned self] in dictation.isActive },
            isLiveDictating: { [unowned self] in dictation.isActive && dictation.isLiveMode },
            isFastLiveStreaming: { [unowned self] in pipeline.isStreamingEngineLoaded },
            receivedAudio: { [unowned self] in lastAudioAt = $0 }, droppedAudio: { [unowned self] in droppedSeconds += $0 },
            recordEvent: { [unowned self] in recordEvent($0, $1, duration: $2, session: nil) },
            setNotice: { [unowned self] in notice = $0 }, markDictationGap: { [weak self] in self?.dictation.markGap($0) })
        timeline.sessionAudioDirectory = dependencies.dataDirectory().appendingPathComponent("audio", isDirectory: true)
        return timeline
    }()
    public lazy var cleanup: LiveCleanup = LiveCleanup(owner: self, library: library, settings: settings,
        clean: { [weak self] cleaner, texts, timeout in
            guard let self, !self.recording.isQuitting else {
                return CleanupResult(texts: texts, outcome: .cancelled)
            }
            return await self.dependencies.cleanup(cleaner, texts, timeout)
        }, availability: { [unowned self] in modelAvailability(.cleanup) },
        lowPowerMode: { [unowned self] in lowPowerMode() },
        activityChanged: { [unowned self] in refreshShortcutEligibility() },
        workerFinished: { [unowned self] in if canInstallUpdate { objectWillChange.send() } })
    public lazy var transcriber: Transcriber = Transcriber(owner: self, library: library, cleanup: cleanup, pipeline: pipeline, settings: settings,
        infer: dependencies.infer, now: dependencies.now, lifecycle: { [unowned self] in lifecycle },
        recordFailure: { [unowned self] in recordEvent(.processingError, $0, session: $1) },
        setNotice: { [unowned self] in notice = $0 }, recordPerformance: { [unowned self] in recordPerformance($0) },
        recognitionEnded: { [unowned self] in
            if !ambientEnabled && canInstallUpdate { objectWillChange.send() }
            samplePerformance()
        },
        recordedRows: { [weak self] job, rows in
            guard let self, job.sessionID == self.timeline.sessionID else { return }
            self.timeline.lastAmbientRowAt = self.dependencies.now()
            self.dictation.receiveRecognizedRows(rows, for: job)
        }, recognitionCompleted: { [weak self] in self?.dictation.updateAttemptText(for: $0) },
        recognitionFailed: { [weak self] in self?.dictation.noteRecognitionFailure(for: $0) })

    public init(dependencies: SpeechServiceDependencies = .live, settings: JotSettings = .standard) {
        self.dependencies = dependencies
        self.settings = settings
        dictationRequested = settings.defaults.bool(forKey: JotDefaultsKey.dictationRequested)
        cleanupAvailability = ChosenModel(.cleanup, settings: settings).availability(orApple: dependencies.intelligenceAvailability())
        capture = CaptureController(microphone: dependencies.makeMicrophone(), retry: dependencies.microphoneRetry,
            availableDevices: dependencies.availableInputs, defaultDeviceUID: dependencies.defaultInputUID)
        capture.onNotice = { [weak self] in self?.notice = $0 }
    }
    /// A fresh listening start opens Live; input changes preserve the current tab.
    @Published public private(set) var livePresentationRevision = 0
    /// Requests that the main window switch to Live (for example when clicking the menu bar live strip).
    public func showLive() { livePresentationRevision &+= 1 }
    /// Explicit recording/capture lifecycle state machine, orthogonal to `lifecycle` (model readiness).
    @Published public private(set) var recording = RecordingLifecycle()
    public var startupFailure: String? { recording.startupFailure }
    public var isQuitting: Bool { recording.isQuitting }
    public var switchingInput: Bool { recording.switchingInput }
    public var preparingUpdate: Bool { recording.preparingUpdate }
    private var inputChange: Task<Void, Never>?
    /// Whether listening was on when an update began: the relaunch, or a failed update, resumes it.
    private lazy var updateHandoff = UpdateHandoff(defaults: settings.defaults)

    /// Mutates `recording` atomically and emits UI/shortcut/control signals only when the state actually changed.
    @discardableResult
    private func mutateRecording<T>(_ body: (inout RecordingLifecycle) -> T) -> T {
        var next = recording
        let result = body(&next)
        if next != recording {
            let oldMic = recording.isMicrophoneActive
            let oldPhase = recording.phase
            let oldSwitch = recording.switchingInput
            let oldUpdate = recording.preparingUpdate
            recording = next
            if next.switchingInput != oldSwitch || next.preparingUpdate != oldUpdate || next.phase != oldPhase {
                refreshShortcutEligibility()
            }
            if next.isMicrophoneActive != oldMic || next.phase != oldPhase {
                ControlEvents.signal()
            }
        }
        return result
    }

    /// The one store. Nothing in SpeechService copies a value out of it; the setting properties in
    /// SpeechService+Settings.swift read it, and each setter writes it and then calls `settingChanged`, which applies the side
    /// effect the setting has and redraws the screens. `jot settings` writes the same store over the socket and calls
    /// `settingChanged` too, so a change applies at once either way. `jot lab` passes a store of its own, so a lab run never
    /// reads or writes the app's settings.
    public let settings: JotSettings

    @Published public var lifecycle = ServiceLifecycle() { didSet { ControlEvents.signal() } }
    @Published public var dictationRequested = false
    @Published public private(set) var shortcut = ShortcutPreferences().load()
    /// Counts mic key presses while a shortcut picker is open; the picker watches it because it cannot see that key.
    @Published public private(set) var micKeyPicks = 0
    @Published public private(set) var suggestionShortcut = SuggestionShortcutPreferences().load()
    @Published public private(set) var typoFixShortcut = TypoFixShortcutPreferences().load()
    public var canRequestSuggestion: Bool { suggestionBlocker == nil }
    /// Why a suggestion cannot be requested right now, in the words the card shows.
    public var suggestionBlocker: String? {
        if let failure = recording.startupFailure { return failure }
        if recording.isQuitting { return "Jot is shutting down." }
        if preparingUpdate { return "Jot is finishing the update." }
        if switchingInput { return "Jot is switching microphones." }
        if !suggestionsEnabled { return "Suggestions are off in General." }
        if let reason = modelAvailability(.suggestions).suggestionBlocker { return reason }
        if dictation.isActive || dictation.isPending { return "No suggestion while a dictation is in progress." }
        if diagnosticActive { return "No suggestion while diagnostics run." }
        if preparing { return "No suggestion while Jot is loading models." }
        if cleanup.isRunning { return "Jot is cleaning up speech; double-tap again in a moment." }
        return nil
    }
    public func setSuggestionShortcut(_ value: DictationShortcut) throws {
        guard canChangeShortcut else { throw JotError.message("Finish dictation before changing a shortcut.") }
        if typoFixEnabled, TypoFixShortcutPreferences.effective(typoFixShortcut, others: [value]) == nil {
            throw JotError.message("Choose a key different from the Fix typos shortcut.")
        }
        try SuggestionShortcutPreferences().save(value, dictation: shortcut)
        suggestionShortcut = value; input.suggestionShortcut = value
        if suggestionsEnabled && !DictationInput.accessibilityGranted { input.requestAccessibility() }
        updateSuggestionMonitoring()
    }
    public func setTypoFixShortcut(_ value: DictationShortcut) throws {
        guard canChangeShortcut else { throw JotError.message("Finish dictation before changing a shortcut.") }
        try TypoFixShortcutPreferences().save(value, others: [shortcut, suggestionShortcut])
        typoFixShortcut = value
        updateSuggestionMonitoring()
    }
    func updateSuggestionMonitoring() {
        suggestions.dismiss(action: .settingsChanged)
        typoFix.stop()
        if recording.isBlocked || recording.isQuitting {
            dictationEnabled = false
            input.dictationEnabled = false
            input.typoFixShortcut = nil
            input.fnSuggestionsEnabled = false
            input.disable()
            return
        }
        input.dictationEnabled = dictationEnabled
        input.typoFixShortcut = effectiveTypoFixShortcut
        if dictationEnabled || ((suggestionsEnabled || typoFixEnabled) && DictationInput.accessibilityGranted) {
            _ = input.enable()
        } else { input.disable() }
        input.fnSuggestionsEnabled = suggestionsEnabled
    }
    /// The 🎤 key is the dictation shortcut and Jot is taking it; with dictation off it opens macOS Dictation instead.
    public var micKeyDictates: Bool { shortcut.isMicKey && dictationEnabled }
    public var canChangeShortcut: Bool { !dictation.isActive && !dictation.isPending }
    public var canChangeInput: Bool { recording.canChangeInput }
    /// Internal replacement barrier. The Update button is always usable; its operation waits for this after saving capture.
    public var canInstallUpdate: Bool {
        !capture.running && !dictation.isActive && !dictation.isPending && !dictation.recoveryRunning && !diagnosticActive &&
        transcriber.isIdle && !preparing && !pauseRequested && !cleanup.isRunning && !library.isRelabeling &&
        !speakers.hasPendingPasses && !switchingInput && !recording.isUnloading && unloading == nil && storeExecutor.pendingCount == 0
    }
    @Published public var showingSavedDictation = false
    @Published public var recoveryNotice = ""
    /// A short card by the pointer when a hold's speech was saved instead of typed; the notice alone sits inside Jot's window, where nobody is looking mid-dictation.
    private let heldBackCard = SuggestionCard()
    private var heldBackHide: Task<Void, Never>?
    @Published public private(set) var cleanupAvailability = TranscriptCleanup.availability
    @Published public private(set) var isLowPowerMode = LowPowerListening.isOn

    private var shortcutStateReady = false
    func refreshShortcutEligibility() {
        if shortcutStateReady { input.refreshShortcutState(); ControlEvents.signal() }
    }

    public func setShortcutRecording(_ active: Bool) {
        suggestions.dismiss(action: .settingsChanged); typoFix.stop(); input.isRecordingShortcut = active
    }

    public func setShortcut(_ value: DictationShortcut) throws {
        guard canChangeShortcut else { throw JotError.message("Finish dictation before changing its shortcut.") }
        if let suggestionShortcut, value.keyCode == suggestionShortcut.keyCode && value.modifiers == suggestionShortcut.modifiers {
            throw JotError.message("Choose a key different from the suggestion shortcut.")
        }
        if typoFixEnabled, TypoFixShortcutPreferences.effective(typoFixShortcut, others: [value]) == nil {
            throw JotError.message("Choose a key different from the Fix typos shortcut.")
        }
        try ShortcutPreferences().save(value)
        shortcut = value
        input.shortcut = value
        input.typoFixShortcut = effectiveTypoFixShortcut
    }

    public var ambientRequested: Bool { recording.ambientRequested }
    public var ambientEnabled: Bool { recording.isMicrophoneActive }
    /// Where listening stands, read from the lifecycle, the microphone and a held dictation. `jot status` reports its mode and model state.
    public var listeningState: ListeningState {
        if recording.isBlocked { return .failed }
        return ListeningState(phase: lifecycle.phase, generation: lifecycle.generation, microphoneOn: ambientEnabled, dictationActive: dictation.isActive)
    }
    var mode: String { listeningState.mode }
    public var modelState: ListeningState.Models { listeningState.models }
    /// What Jot tells the person. Assigning it directly reads as `ControlNotice.other`; `post(_:_:)` names the code.
    @Published public var notice = "" {
        didSet { noticeCode = notice.isEmpty ? nil : (stagedNoticeCode ?? ControlNotice.other); stagedNoticeCode = nil }
    }
    /// The notice's code for `speech.controls` version 2. The text never leaves Jot over the control surface.
    private(set) var noticeCode: ControlNotice? { didSet { if noticeCode != oldValue { ControlEvents.signal() } } }
    private var stagedNoticeCode: ControlNotice?
    /// Shows `text` as the notice and `code` as what it is about.
    func post(_ code: ControlNotice, _ text: String) { stagedNoticeCode = code; notice = text }
    @Published public var micPermission = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published public var accessibilityGranted = DictationInput.accessibilityGranted
    /// macOS's own Fn/Globe action, which also fires on every Fn hold unless it is Do Nothing.
    @Published public private(set) var fnKeyUsage = SpeechService.readFnKeyUsage()
    @Published public private(set) var cachedModelBytes = ModelCache.bytesOnDisk()
    /// Set when a resume would download models that are not cached yet. The view asks before any download starts.
    @Published public var downloadPrompt: Int64?
    /// Title of the meeting being recorded; nil when ambient is off or was started without a name.
    /// Set by the meeting calls in SpeechService+Meetings.swift, by Pause and by the update restore.
    @Published public var meetingTitle: String? {
        didSet {
            if meetingTitle == nil { meetingParts = []; meetingStartedAt = nil }
            else if oldValue == nil { meetingStartedAt = dependencies.now() }
            ControlEvents.signal()
        }
    }
    /// When the running meeting began. Renames and the automatic pauses that keep a meeting keep its start; after an
    /// update relaunch it restarts from the restore, since the handoff carries only the title.
    public private(set) var meetingStartedAt: Date?
    /// Sessions the running meeting recorded into, oldest first: an automatic pause continues it in a new session.
    /// End meeting exports each of them. Memory only; after an update relaunch only the parts from then on are known.
    var meetingParts: [String] = []
    @Published public private(set) var vocabulary = PersonalVocabulary()
    @Published public private(set) var vocabularyLoadError: String?
    private let vocabularyPreferences = VocabularyPreferences()

    public func saveVocabularyEntry(_ entry: VocabularyEntry) throws {
        guard vocabularyLoadError == nil else { throw VocabularyError.invalid("Saved vocabulary could not be loaded. Resolve the storage error before editing.") }
        var updated = vocabulary
        try updated.save(entry)
        try vocabularyPreferences.save(updated)
        vocabulary = updated
    }

    public func removeVocabularyEntry(_ id: UUID) throws {
        guard vocabularyLoadError == nil else { throw VocabularyError.invalid("Saved vocabulary could not be loaded. Resolve the storage error before editing.") }
        var updated = vocabulary
        updated.remove(id)
        try vocabularyPreferences.save(updated)
        vocabulary = updated
    }

    public let resourceReadout = ResourceReadout()
    public var resources: ResourceSnapshot { resourceReadout.snapshot }
    #if DEBUG
    public var diagnostics = PerformanceDiagnostics(build: .debug)
    #else
    public var diagnostics = PerformanceDiagnostics(build: .release)
    #endif
    let diagnosticsBegan = ProcessInfo.processInfo.systemUptime
    /// Ephemeral control-surface sequence; never a transcript/session identifier.
    var controlSequence: UInt64 = 0

    @Published public var dictationEnabled = false
    @Published public var droppedSeconds = 0.0
    /// Not published: it changes on every audio drain, and each published assignment tells the window to redraw.
    var lastAudioAt: Date?
    /// Resume is loading models or restarting the microphone.
    public var preparing: Bool { preparation != nil }
    public lazy var pipeline = SpeechPipeline(settings: settings)
    let sampler = ResourceSampler()
    private let keepAwake = KeepAwakeAssertion()
    private var server: LocalServiceServer?
    /// Held from before the store opens until quit. See DirectoryLock.
    private var directoryLock: DirectoryLock?
    var suggestionHistory: SuggestionHistory?
    private var timer: Timer?
    /// A `jot` file diagnostic is running; app replacement waits for it to settle.
    @Published var diagnosticActive = false { didSet { refreshShortcutEligibility() } }
    /// Screens read `preparing` from this, so a change redraws them the way the stored flag's mode update did.
    private var preparation: Task<Void, Never>? {
        willSet { objectWillChange.send() }
        didSet { refreshShortcutEligibility() }
    }
    private var pausing: Task<Void, Never>?
    private var unloading: Task<Void, Never>?
    /// A hold while paused: the microphone starts for this hold alone. See `holdBegan`.
    lazy var pausedHold = PausedHold(startMicrophone: { [unowned self] in try await startHoldCapture() },
        stopMicrophone: { [unowned self] in stopHoldCapture() }, microphoneOn: { [unowned self] in ambientEnabled },
        beginDictation: { [unowned self] in dictation.begin() }, report: { [unowned self] error in
            mutateRecording { $0.failHoldOnlyStart() }
            notice = error.localizedDescription
        })
    /// The microphone is on for a held dictation only; release stops it and Jot is paused again.
    public var holdOnlyCapture: Bool { recording.isHoldOnly }
    var diagnostic: Task<SpeechOutput, Error>?
    private var tickCount = 0
    /// True while a Pause is stopping capture and saving buffered speech.
    public var pauseRequested: Bool { recording.isPausing }
    private var quitDrainTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var lastStatsTime = Date.distantPast
    private var lastCapabilityCheckTime = Date.distantPast
    lazy var input: DictationInput = {
        let result = DictationInput(onStart: { [weak self] in self?.holdBegan() }, onStop: { [weak self] released in self?.holdEnded(releasedAt: released) })
        result.shortcut = shortcut
        result.dictationEnabled = false
        result.suggestionShortcut = suggestionShortcut
        result.typoFixShortcut = effectiveTypoFixShortcut
        result.onTypoFixRequest = { [weak self] in self?.typoFixPressed() }
        result.onTypoFixInterrupted = { [weak self] in self?.typoFix.interrupted() }
        result.suggestionAllowed = { [weak self] in
            guard let self else { return false }
            return self.canRequestSuggestion && self.suggestions.keyboardAllowsSuggestions
        }
        result.onSuggestionRequest = { [weak self] in self?.suggestionRequested() }
        result.onFieldActivity = { [weak self] in self?.typoFix.endSequence() }
        result.onSuggestionRefused = { [weak self] in
            guard let self else { return }
            self.typoFix.endPreview()
            self.suggestions.refuse(self.suggestionBlocker ?? "Suggestions are not available on this keyboard layout.",
                                    anchorToField: self.suggestionsEnabled && self.modelAvailability(.suggestions) == .available)
        }
        result.onSuggestionAccept = { [weak self] in self?.suggestionAccepted() }
        result.onMicKeyPicked = { [weak self] in self?.micKeyPicks += 1 }
        result.onSuggestionDismiss = { [weak self] action in self?.suggestionDismissed(action) }
        result.startBlocker = { [weak self] in
            guard let self else { return "Jot is shutting down." }
            if let failure = self.recording.startupFailure { return failure }
            if self.recording.isQuitting { return "Jot is shutting down." }
            if self.preparingUpdate { return "Jot is finishing the update." }
            if self.switchingInput { return "Jot is switching microphones." }
            if self.recording.isUnloading || self.unloading != nil { return "Jot is releasing the models." }
            return DictationReadiness.blocker(phase: self.lifecycle.phase, modelsReady: self.modelState == .ready,
                ambientEnabled: self.ambientEnabled, pauseRequested: self.pauseRequested, dictationPending: self.dictation.isPending,
                dictationActive: self.dictation.isActive, diagnosticActive: self.diagnosticActive,
                microphoneStarting: self.recording.isMicrophoneStarting || self.pausedHold.isStarting, modelsDownloaded: self.modelsDownloaded)
        }
        result.onError = { [weak self] error in
            self?.notice = error.localizedDescription
            if (error as? DictationInput.InputError)?.speechRetained == true { self?.showHeldBack(error.localizedDescription) }
            if self?.dictation.isActive == true {
                self?.recoveryNotice = "Speech is still being saved. Choose Review saved dictation to copy it."
            }
        }
        result.onDiscardTap = { [weak self] in self?.holdDiscarded() }
        result.onLatch = { [weak self] in self?.dictation.latch() }
        result.onSubmit = { [weak self] keyCode, modifiers, timestamp in
            self?.liveSubmitted(keyCode: keyCode, modifiers: modifiers, releasedAt: timestamp)
        }
        result.onEndLiveQuietly = { [weak self] in self?.liveEndedQuietly() }
        shortcutStateReady = true
        return result
    }()

    /// `askPermissions: false` while first-run setup is open: setup asks for each permission on the page that explains it.
    public func launch(askPermissions: Bool = true) async {
        markPerformance(.launch)
        resourceReadout.refresh()
        let directory = dependencies.dataDirectory()
        timeline.sessionAudioDirectory = directory.appendingPathComponent("audio", isDirectory: true)
        speakers.tuningAudioDirectory = directory.appendingPathComponent("tuning-audio", isDirectory: true)
        do { vocabulary = try vocabularyPreferences.load() }
        catch { vocabularyLoadError = "Could not load vocabulary. Saved entries were preserved. " + error.localizedDescription }
        do {
            // The lock comes before the store: only one Jot may open writable history and own capture.
            directoryLock = try DirectoryLock(directory: directory)
            // The key comes from the login keychain; an encrypted history without one stops here with its own notice.
            let key = try dependencies.historyKey(directory)
            let opened = try await storeExecutor.perform { try TranscriptStore(directory: directory, key: key) }
            library.store = opened
            suggestionHistory = SuggestionHistory()
            // Converts interrupted holds with the vocabulary loaded above.
            try await dictation.finalizeInterruptedAttempts()
            speakers.speakerStore = try await storeExecutor.perform { try SpeakerPassStore(sharing: opened) }
            speakers.peopleStore = try await storeExecutor.perform { try PeopleStore(sharing: opened) }; speakers.refreshPeople()
            speakers.tuningAudioKey = opened.tuningAudioKey
            let voiceStore = try await storeExecutor.perform { try UserVoiceStore(sharing: opened) }
            speakers.userVoiceStore = voiceStore
            do {
                if try await storeExecutor.perform({ try voiceStore.migrateLegacyFile(in: directory) }) == .invalid {
                    recordEvent(.processingError, "Could not migrate \(UserVoiceStore.fileName); the existing file was left in place.")
                }
            } catch {
                recordEvent(.processingError, "Could not migrate \(UserVoiceStore.fileName): \(error.localizedDescription)")
            }
            speakers.loadUserVoice()
            if dependencies.startLocalServer {
                let service = LocalServiceServer(observer: { [weak self] call in
                    Task { @MainActor in self?.library.recordClientCall(call) }
                }) { [weak self] data in
                    guard let self else { return Data("{\"ok\":false,\"error\":\"Service unavailable\"}".utf8) }
                    return await self.handle(data)
                }
                try service.start(); server = service
            }
            usageReporter.start()
            library.refreshRecent(); library.refreshSessions()
            if let attempt = try await storeExecutor.perform({ try opened.latestRecoverableDictationAttempt() }) {
                recoveryNotice = attempt.hasGap
                    ? "Partial dictation was saved. Choose Review saved dictation to copy the recognized portion."
                    : "Choose Review saved dictation to copy the saved text."
            }
            for stale in SessionAudioFile.discardStale(except: timeline.sessionID, in: timeline.sessionAudioDirectory) {
                recordEvent(.audioDiscarded, "Session audio left by an earlier run was deleted.", session: stale)
            }
            await speakers.migrateTuningAudio()
            // Whether or not keepTuningAudio is on now: turning it off deletes nothing, so kept files age out here.
            await speakers.pruneTuningAudio()
            guard !recording.isQuitting else { return }
            meetingTitle = updateHandoff.takeMeetingTitle()
            capture.watchDevices()
            if settings.defaults.bool(forKey: JotDefaultsKey.modelsPrepared) {
                // The models load at launch either way, so Resume is immediate; a launch left paused only leaves the microphone off.
                prepare(listen: !settings.defaults.bool(forKey: JotDefaultsKey.servicePaused))
            }
        } catch {
            // Fail loud and closed: never reset or delete history, release any partial startup handles,
            // block all capture routes, and leave Settings → Privacy recovery open.
            server?.stop(); server = nil
            usageReporter.stop()
            library.store = nil
            suggestionHistory = nil
            speakers.speakerStore = nil
            speakers.peopleStore = nil
            speakers.userVoiceStore = nil
            speakers.tuningAudioKey = nil
            input.disable()
            dictationEnabled = false
            capture.stop()
            capture.stopWatching()
            let reason = error.localizedDescription
            mutateRecording { $0.failStartup(reason: reason) }
            post(.other, "Startup failed: \(reason)")
            return
        }
        guard !recording.isBlocked, !recording.isQuitting else { return }
        if askPermissions { promptForPermissionsAtLaunch() }
        _ = suggestions
        updateSuggestionMonitoring()
        scheduleTimer()
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshCapabilities() }
        })
        // Low Power Mode changes the drain cadence and pauses live cleanup; the chunk length is read at each drain.
        observers.append(NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let lowPower = self.lowPowerMode()
                if self.isLowPowerMode != lowPower { self.isLowPowerMode = lowPower }
                self.scheduleTimer()
            }
        })
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleWillSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleDidWake() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleAudioConfigurationChange() }
        })
    }

    func handleWillSleep() {
        let decision = mutateRecording { $0.willSleep(captureRunning: capture.running) }
        guard decision.shouldPause else { return }
        if decision.recordInterrupted {
            recordEvent(.sleep, "Capture paused because the Mac is sleeping.")
        }
        pause(automatic: true, reason: decision.reason)
    }

    func handleDidWake() {
        mutateRecording { $0.didWake() }
        resumeAfterSleepIfReady()
    }

    func handleAudioConfigurationChange() {
        guard !recording.isBlocked, !recording.isQuitting, ambientEnabled || dictation.isActive else { return }
        if switchingInput || preparingUpdate || capture.shouldIgnoreConfigurationChange() { return }
        recordEvent(.deviceChange, "Audio input configuration changed.")
        pause(automatic: true, reason: .audioConfigurationChanged)
    }

    /// Paused means no intake: the microphone is off, whether the models are loaded (the normal case after Pause) or not
    /// (before the first Resume, or after Unload Models). A Pause still saving speech counts as paused and changing.
    public var isPaused: Bool { recording.isBlocked || pauseRequested || listeningState.isPaused || microphoneOff }
    public var isTransitioning: Bool { pauseRequested || listeningState.isChanging || preparing || recording.isUnloading }
    /// The speech models are resident, so Resume only starts the microphone.
    public var modelsLoaded: Bool { listeningState.modelsLoaded }
    /// The speech models are resident or at least partly on disk. A fresh install has neither: nothing can listen or
    /// dictate until a download, and Resume asks before starting one.
    public var modelsDownloaded: Bool { modelsLoaded || cachedModelBytes > 0 }
    var keepAwakeActive: Bool { keepAwake.isActive }

    private func resumeAfterSleepIfReady() {
        guard mutateRecording({ $0.takeSleepResume() }) else { return }
        capture.refreshInputDevices()
        prepare()
    }

    /// Starting capture replaces the quiet timer immediately; Fn never waits for
    /// paused housekeeping to start its microphone or finish saved speech.
    var tickInterval: TimeInterval { LowPowerListening.tickInterval(ambientEnabled ? 0.2 : 60, lowPower: lowPowerMode()) }
    /// Whether macOS Low Power Mode eases listening off: the drain cadence, the chunk length and live cleanup read it. The
    /// recovery harness pins it off, so its checks do not depend on the Mac's battery setting.
    var lowPowerMode: () -> Bool = { LowPowerListening.isOn }

    /// Audio drains five times a second while listening. Paused housekeeping runs
    /// once a minute, while inference and recovery finish through their callbacks.
    private func scheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard !recording.isBlocked, !recording.isQuitting else { return }
        let interval = tickInterval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer.tolerance = interval / 5
        // An open menu or a live window resize takes the run loop out of its default mode; common modes keep the audio draining then.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Resume. The first resume downloads models, so it asks before spending bandwidth. With the models already loaded, which
    /// is the normal case after Pause, only the microphone starts. `listen: false` loads the models and leaves the microphone
    /// off, for a launch that was left paused.
    public func prepare(confirmingDownload: Bool = false, listen: Bool = true) {
        if let blocker = recording.prepareBlocker(diagnosticActive: diagnosticActive) {
            notice = blocker
            return
        }
        if !switchingInput { capture.resetInputSearch() }
        cachedModelBytes = ModelCache.bytesOnDisk()
        if cachedModelBytes == 0 && !confirmingDownload && !modelsLoaded {
            downloadPrompt = expectedModelBytes
            return
        }
        downloadPrompt = nil
        let decision = mutateRecording { $0.beginPrepare(listen: listen, diagnosticActive: diagnosticActive) }
        switch decision {
        case .blocked(let reason):
            notice = reason
            return
        case .promotedActiveHold:
            settings.defaults.set(false, forKey: JotDefaultsKey.servicePaused)
            markPerformance(.resume)
            return
        case .proceed:
            if listen {
                settings.defaults.set(false, forKey: JotDefaultsKey.servicePaused)
                markPerformance(.resume)
            }
        }
        guard let token = lifecycle.beginStart() else {
            if microphoneOff && ambientRequested { restartMicrophone() }
            return
        }
        mutateRecording { $0.markStarting(listen: listen) }
        markPerformance(.modelLoadStarted)
        post(.modelsLoading, "Loading models…")
        preparation = Task {
            do {
                let liveDictation = dictation
                await pipeline.setLiveEmissionHandler { [weak liveDictation] emission in
                    liveDictation?.receiveLiveEmission(emission)
                }
                try await dependencies.prepareModels(pipeline)
                try Task.checkCancellation()
                guard lifecycle.finishStart(token, succeeded: true) else {
                    mutateRecording { $0.finishStarting() }
                    preparation = nil; scheduleTimer()
                    return
                }
                markPerformance(.modelsReady)
                settings.defaults.set(true, forKey: JotDefaultsKey.modelsPrepared)
                cachedModelBytes = ModelCache.bytesOnDisk()
                if dictationRequested && !recording.isQuitting { await enableDictation() }
                if ambientRequested && !recording.isQuitting { try await activateAmbient(); try await continueMeeting() }
                if lifecycle.acceptsWork(token) && !recording.isQuitting { notice = "" }
            } catch {
                if lifecycle.finishStart(token, succeeded: false) {
                    if !recording.isQuitting { notice = error.localizedDescription }
                    await dependencies.unloadModels(pipeline)
                } else if lifecycle.acceptsWork(token) && !recording.isQuitting { notice = error.localizedDescription }
            }
            mutateRecording { $0.finishStarting() }
            preparation = nil; scheduleTimer()
        }
    }

    /// Models are loaded and the microphone is off: after Pause, or when it never started. Resume has nothing to reload and
    /// only starts the capture. False while a start is under way.
    public var microphoneOff: Bool { !recording.isBlocked && !recording.isQuitting && listeningState == .ready && recording.isIdle && !preparing }

    /// Resume with the models loaded: the dictation shortcut if it is on, the microphone, and a continued meeting.
    private func restartMicrophone() {
        guard !recording.isBlocked, !recording.isQuitting else { return }
        mutateRecording { $0.markStarting(listen: true) }
        preparation = Task {
            do {
                if dictationRequested && !recording.isQuitting { await enableDictation() }
                if !recording.isQuitting { try await activateAmbient(); try await continueMeeting() }
            } catch {
                if !recording.isQuitting { notice = error.localizedDescription }
            }
            mutateRecording { $0.finishStarting() }
            preparation = nil; scheduleTimer()
        }
    }

    /// A CLI or MCP resume is already an explicit request, so it downloads and reports the size instead of prompting.
    @discardableResult
    func prepareFromCommand() -> Int64 {
        guard !recording.isBlocked, !recording.isQuitting else {
            if let failure = recording.startupFailure { notice = failure }
            return 0
        }
        let pending = ModelCache.bytesOnDisk() == 0 ? expectedModelBytes : 0
        prepare(confirmingDownload: true)
        return pending
    }

    /// Setup's Download button: fetches and loads the models with the microphone off. Jot stays paused, across a relaunch too,
    /// until the user chooses Resume, so a download never starts listening.
    public func prepareModelsOnly() {
        if let failure = recording.startupFailure { notice = failure; return }
        guard !recording.isQuitting, !ambientEnabled, !preparing, !preparingUpdate, !pauseRequested, !recording.isUnloading else { return }
        mutateRecording { $0.clearAmbientRequest() }
        settings.defaults.set(true, forKey: JotDefaultsKey.servicePaused)
        prepare(confirmingDownload: true, listen: false)
    }

    /// Explicit permission requests revalidate immediately; background housekeeping
    /// and foreground activation use refreshCapabilities instead.
    public func refreshPermissions() {
        let microphone = dependencies.microphoneAuthorization()
        if micPermission != microphone { micPermission = microphone }
        let accessibility = DictationInput.accessibilityGranted
        if accessibilityGranted != accessibility { accessibilityGranted = accessibility }
        let fnUsage = Self.readFnKeyUsage()
        if fnKeyUsage != fnUsage { fnKeyUsage = fnUsage }
    }

    /// The foreground path and slow background check share this change-only update.
    /// Request paths still consult live authorization/availability at point of use.
    func refreshCapabilities() {
        lastCapabilityCheckTime = dependencies.now()
        refreshPermissions()
        let lowPower = lowPowerMode()
        if isLowPowerMode != lowPower { isLowPowerMode = lowPower }
        let availability = modelAvailability(.cleanup)
        if cleanupAvailability != availability {
            cleanupAvailability = availability
            refreshShortcutEligibility()
        }
    }

    public func enableDictation() async {
        if let failure = recording.startupFailure {
            dictationEnabled = false
            notice = failure
            return
        }
        guard !recording.isQuitting else { return }
        dictationRequested = true; settings.defaults.set(true, forKey: JotDefaultsKey.dictationRequested)
        let token = lifecycle.generation
        guard lifecycle.acceptsWork(token) else { return }
        guard await requestMic(), lifecycle.acceptsWork(token), dictationRequested, !recording.isBlocked, !recording.isQuitting else { return }
        if !DictationInput.accessibilityGranted { input.requestAccessibility() }
        dictationEnabled = input.enable()
        input.dictationEnabled = dictationEnabled
        if !dictationEnabled { notice = "Enable Accessibility access in System Settings, then switch dictation on again." }
    }

    public func disableDictation() {
        dictationRequested = false; settings.defaults.set(false, forKey: JotDefaultsKey.dictationRequested)
        if dictation.isActive { dictation.end() }
        suggestions.dismiss(action: .settingsChanged)
        input.disable(); dictationEnabled = false
        updateSuggestionMonitoring()
    }

    // MARK: Work that spans the owned objects

    /// A click owns the stop/save/restart sequence; the user never needs to press Pause first.
    public func setInput(uid: String, automatic: Bool = false) {
        guard canChangeInput else { return }
        if !automatic { capture.resetInputSearch() }
        guard mutateRecording({ $0.beginInputSwitch() }) else { return }
        // Stop immediately and flush the tail before changing the device. Automatic pause retains listening and meeting intent.
        // Setup's Download loads the models with the microphone off: there is nothing to stop, and a pause would cancel the load.
        let modelsOnlyLoad = recording.modelsOnlyLoadInFlight(captureRunning: capture.running)
        if !modelsOnlyLoad { pause(automatic: true, runSpeakerPass: timeline.lastAmbientRowAt != nil) }
        inputChange = Task {
            if let pausing { await pausing.value }
            if let unloading { await unloading.value }
            guard !Task.isCancelled, !recording.isQuitting, !recording.isBlocked else {
                mutateRecording { $0.finishInputSwitch() }
                inputChange = nil
                return
            }
            do {
                try capture.setInput(uid: uid)
                notice = "Microphone changed to \(capture.inputName)."
            } catch { notice = error.localizedDescription }
            if ambientRequested && !preparingUpdate && !recording.isQuitting {
                prepare()
                await waitForPreparation()
            }
            mutateRecording { $0.finishInputSwitch() }
            inputChange = nil
            if automatic && !capture.running && ambientRequested && !recording.isQuitting,
               let next = capture.nextAutomaticInput(failed: true) { setInput(uid: next, automatic: true) }
        }
    }

    func waitForInputChange() async {
        while let inputChange { await inputChange.value }
    }

    /// Called only after the downloaded update has passed verification. New intake stays blocked until swap or failure.
    public func prepareForUpdate() async throws {
        guard !recording.isQuitting else { throw JotError.message("Jot is shutting down.") }
        guard mutateRecording({ $0.beginUpdate() }) else { throw JotError.message("An update is already finishing.") }
        updateHandoff.begin(listening: ambientRequested)
        pause(automatic: true, runSpeakerPass: timeline.lastAmbientRowAt != nil)
        let deadline = ContinuousClock.now + .seconds(60)
        while !canInstallUpdate {
            try Task.checkCancellation()
            guard !recording.isQuitting else { throw CancellationError() }
            guard ContinuousClock.now < deadline else {
                throw JotError.message("Captured speech is still being saved. The update could not finish yet; try Update again.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        updateHandoff.commit(meetingTitle: meetingTitle)
    }

    public func cancelUpdatePreparation() {
        guard preparingUpdate else { return }
        mutateRecording { $0.cancelUpdate() }
        updateHandoff.cancel(after: { [weak self] in self?.pausing },
                             stillWanted: { [weak self] in
                                 guard let self, !self.recording.isQuitting, !self.recording.isBlocked else { return false }
                                 return self.ambientRequested
                             },
                             resume: { [weak self] in self?.prepare() })
    }

    /// Models loaded, microphone on, no pause under way.
    var canHoldDictation: Bool { recording.canHoldDictation(modelsLoaded: listeningState.modelsLoaded) }

    /// Closes the audio chunk in progress so a held range starts or ends on an exact timeline boundary.
    func closeChunk() { drainAudio(); timeline.flushAmbient(final: true) }

    private func activateAmbient() async throws {
        if let failure = recording.startupFailure { throw JotError.message(failure) }
        guard !recording.isQuitting else { return }
        let token = lifecycle.generation
        guard lifecycle.acceptsWork(token), !diagnosticActive, !pauseRequested else { throw JotError.message("Resume the service before listening.") }
        guard await requestMic() else { throw JotError.message("Microphone permission is required.") }
        guard lifecycle.acceptsWork(token), ambientRequested, !pauseRequested, !recording.isQuitting, !recording.isBlocked else { return }
        guard !ambientEnabled else { return }
        let wasRunning = capture.running
        guard try await capture.startRetrying(shouldContinue: { lifecycle.acceptsWork(token) && ambientRequested && !pauseRequested && !recording.isQuitting && !recording.isBlocked }) else { return }
        // A start that needed retries took seconds; the four-second stall check counts from when the microphone came up.
        if !wasRunning { lastAudioAt = dependencies.now() }
        timeline.beginSession(at: dependencies.now())
        guard mutateRecording({ $0.activateListening() }) else {
            capture.stop()
            timeline.endSessionAudio(runPass: false)
            return
        }
        updateKeepAwakeAssertion(); scheduleTimer()
        if !switchingInput { livePresentationRevision &+= 1 }
        recordEvent(.started, "Ambient microphone capture started."); notice = ""
    }

    func startAmbient() async throws {
        if let failure = recording.startupFailure { throw JotError.message(failure) }
        guard !recording.isQuitting else { throw JotError.message("Jot is shutting down.") }
        guard !preparingUpdate else { throw JotError.message("Jot is finishing the update.") }
        let decision = mutateRecording { $0.beginPrepare(listen: true, diagnosticActive: diagnosticActive) }
        switch decision {
        case .blocked(let reason): throw JotError.message(reason)
        case .promotedActiveHold:
            settings.defaults.set(false, forKey: JotDefaultsKey.servicePaused)
            return
        case .proceed:
            settings.defaults.set(false, forKey: JotDefaultsKey.servicePaused)
        }
        if lifecycle.phase == .paused || lifecycle.phase == .failed { prepare() }
        if let preparation { await preparation.value }
        guard lifecycle.phase == .ready else { throw JotError.message("The service is not ready. Wait for Pause to finish, then Resume.") }
        if recording.isIdle { mutateRecording { $0.markStarting(listen: true) } }
        defer { mutateRecording { $0.finishStarting() } }
        try await activateAmbient()
    }

    /// Stop the microphone immediately and save already captured chunks. The models stay loaded, so Resume only starts the
    /// microphone again; `unloadModels()` releases them on request. Automatic pauses keep listening intent, a running
    /// meeting, and their interruption reason for Resume. Nothing to do when the microphone is already off and no start is under way.
    public func pause(automatic: Bool = false, runSpeakerPass: Bool = true, reason: RecordingLifecycle.PauseReason? = nil) {
        if !automatic {
            updateHandoff.cancelRecovery()
            capture.resetInputSearch()
            settings.defaults.set(true, forKey: JotDefaultsKey.servicePaused)
        }
        let wasCapturing = ambientEnabled
        let willDrainAudio = !recording.isBlocked && !recording.isQuitting && !recording.isPausing &&
            (recording.isListening || recording.isStarting || recording.isHoldOnly || capture.running)
        // Drain and flush before entering `.pausing` (which clears `ambientEnabled`), so `timeline.ingestAudio`
        // accepts the final samples and never discards the sub-chunk tail.
        if willDrainAudio {
            capture.stop()
            drainAudio()
            if wasCapturing { timeline.flushAmbient(final: true) }
        }
        let decision = mutateRecording {
            $0.beginPause(automatic: automatic, reason: reason, meetingTitle: meetingTitle, captureRunning: capture.running || willDrainAudio)
        }
        switch decision {
        case .ignored:
            return
        case .clearedIdle(let endedMeeting):
            if endedMeeting {
                meetingTitle = nil
                post(.meetingStopped, "Meeting stopped. Its transcript is in Sessions.")
            } else if !automatic && (noticeCode == .pausedForSleep || noticeCode == .microphoneChanged || noticeCode == .microphoneStopped) {
                notice = ""
            }
            return
        case .upgradedToManual(let endedMeeting):
            if endedMeeting { meetingTitle = nil }
            notice = transcriber.isIdle ? "" : "Saving captured speech before Pause…"
            return
        case .startDraining(let outcome, let activeReason):
            suggestions.dismiss(action: .serviceStopped)
            markPerformance(.pause)
            settings.defaults.set(true, forKey: JotDefaultsKey.servicePaused)
            updateKeepAwakeAssertion()
            if wasCapturing { recordEvent(.paused, "Service paused.") }
            // Normal Pause intentionally discards session audio (`runPass: false`); automatic pauses keep it for the speaker pass when requested.
            timeline.endSessionAudio(runPass: automatic && runSpeakerPass)
            meetingTitle = outcome.meetingTitle
            let holdingTask = pausedHold.interrupt()
            // The dictation tap stays on: with the models loaded, a hold while paused runs the microphone for the hold.
            updateSuggestionMonitoring()
            if dictation.isActive { dictation.end() }
            let loadingTask = preparation, fileTask = diagnostic
            loadingTask?.cancel(); fileTask?.cancel()
            if let activeReason {
                post(activeReason.noticeCode, activeReason.message)
            } else {
                notice = transcriber.isIdle ? "" : "Saving captured speech before Pause…"
            }
            pausing = Task {
                await holdingTask?.value
                await loadingTask?.value
                _ = try? await fileTask?.value
                // A stalled recognizer does not hold Pause: its blocks stay queued for a restart, and the notice says so.
                while !transcriber.isIdle, !transcriber.isStalled, !Task.isCancelled, !recording.isQuitting {
                    transcriber.kick()
                    try? await Task.sleep(for: .milliseconds(20))
                }
                if !Task.isCancelled && !recording.isQuitting {
                    await dictation.waitForRecovery()
                }
                // Optional text-only cleanup may finish after capture stops. Original recognition is already durable; no microphone is retained.
                let stalled = !transcriber.isIdle
                transcriber.queuedSeconds = transcriber.queuedAudioSeconds
                let completion = mutateRecording { $0.finishPause(stalled: stalled) }
                pausing = nil
                switch completion {
                case .ignored:
                    break
                case .stalled:
                    let waiting = Int((transcriber.queuedSeconds + transcriber.inFlightAudioSeconds).rounded())
                    post(.other, "Paused, but recognition stalled with \(waiting) seconds of speech still waiting. Choose Unload Models, then Resume, to recognize it.")
                case .endedMeeting:
                    post(.meetingStopped, "Meeting stopped. Its transcript is in Sessions.")
                case .preservedInterruption(let preserved):
                    post(preserved.noticeCode, preserved.message)
                case .cleared:
                    notice = ""
                }
                if !recording.isQuitting {
                    resourceReadout.stateChanged()
                    scheduleTimer()
                    resumeAfterSleepIfReady()
                }
            }
        }
    }

    /// Frees the speech models' memory: the Unload Models menu item and `jot models unload`. Listening stops first if it is
    /// on. Resume afterwards loads the models again before the microphone starts. Nothing else unloads them but Quit.
    public func unloadModels() {
        guard !recording.isBlocked, !recording.isQuitting,
              unloading == nil, !recording.isUnloading,
              lifecycle.phase != .paused, lifecycle.phase != .pausing else { return }
        if ambientEnabled || ambientRequested || preparing { pause() }
        unloading = Task {
            if let pausing { await pausing.value }
            while pauseRequested && !Task.isCancelled && !recording.isQuitting { try? await Task.sleep(for: .milliseconds(20)) }
            guard !Task.isCancelled, !recording.isQuitting else { unloading = nil; return }
            guard mutateRecording({ $0.beginUnload() }) else { unloading = nil; return }
            defer {
                mutateRecording { $0.finishUnload() }
                unloading = nil
            }
            // A hold while paused may still be recognizing with the microphone already off. Recognition needs the models,
            // and a block finished after beginPause() is discarded, so let it finish and the dictation settle first.
            // Capped, so a transcriber that never settles cannot hold Unload (and new holds) forever; past the cap the
            // models are released anyway, as before this wait existed.
            let settleDeadline = ContinuousClock.now + .seconds(10)
            while !transcriber.isIdle && !transcriber.isStalled && lifecycle.phase == .ready &&
                  !Task.isCancelled && !recording.isQuitting && ContinuousClock.now < settleDeadline {
                transcriber.kick()
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard !Task.isCancelled, !recording.isQuitting else { return }
            if transcriber.isIdle { await dictation.waitForRecovery() }
            guard !Task.isCancelled, !recording.isQuitting else { return }
            // A pause during model loading already failed the start and released the models; the generation still moves on.
            guard let token = lifecycle.beginPause() else { return }
            notice = "Releasing models…"; scheduleTimer()
            await dependencies.unloadModels(pipeline)
            if lifecycle.finishPause(token) {
                preparation = nil; notice = ""
                // No models, no dictation: the tap stays on only for suggestions.
                dictationEnabled = false; updateSuggestionMonitoring()
                markPerformance(.modelsUnloaded); resourceReadout.stateChanged(); scheduleTimer()
            }
        }
    }

    // MARK: A hold while paused

    /// The dictation shortcut went down. Listening: the hold begins at once. Paused with the models loaded: the microphone
    /// starts for this hold, in a session of its own, and the hold begins when it is up. A release before then stops it again.
    func holdBegan() {
        guard !recording.isBlocked, !recording.isQuitting, !switchingInput, !preparingUpdate else { return }
        if canHoldDictation { dictation.begin(); return }
        // Unload Models waits for the last hold to settle; a new one must not start the microphone under it.
        guard microphoneOff, unloading == nil, !recording.isUnloading else { return }
        guard mutateRecording({ $0.beginHoldOnly(modelsLoaded: modelsLoaded, dictationActive: dictation.isActive) }) else { return }
        pausedHold.begin()
    }

    /// The shortcut came up: the hold ends as always, and a hold-only microphone stops.
    func holdEnded(releasedAt released: Double) {
        dictation.end(releasedAt: released)
        pausedHold.release()
    }

    /// A short tap discards the held intent, and a hold-only microphone stops.
    /// Shows where a held-back dictation went for a few seconds near the pointer. Clicks pass through; the text stays in Review saved dictation.
    func showHeldBack(_ reason: String) {
        let pointer = NSEvent.mouseLocation
        heldBackCard.show(text: reason, title: "Dictation saved, not typed", footer: "",
                          at: CGRect(x: pointer.x, y: pointer.y, width: 1, height: 1))
        heldBackHide?.cancel()
        heldBackHide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.heldBackCard.hide()
        }
    }

    func holdDiscarded() {
        dictation.cancelTap()
        pausedHold.release()
    }

    func liveSubmitted(keyCode: UInt16, modifiers: ShortcutModifiers, releasedAt released: Double) {
        dictation.endLive(releasedAt: released, submit: .init(keyCode: keyCode, modifiers: modifiers))
        pausedHold.release()
    }

    func liveEndedQuietly() {
        dictation.endLiveQuietly()
        pausedHold.release()
    }

    private func startHoldCapture() async throws {
        if let failure = recording.startupFailure { throw JotError.message(failure) }
        guard !recording.isQuitting else { return }
        let token = lifecycle.generation
        guard lifecycle.acceptsWork(token), !diagnosticActive, recording.isHoldOnlyStarting, !ambientEnabled else {
            throw JotError.message("The microphone cannot start for dictation right now.")
        }
        guard await requestMic() else { throw JotError.message("Microphone permission is required.") }
        guard lifecycle.acceptsWork(token), recording.isHoldOnlyStarting, !ambientEnabled, !Task.isCancelled else { return }
        guard try await capture.startRetrying(shouldContinue: { lifecycle.acceptsWork(token) && recording.isHoldOnlyStarting && !Task.isCancelled }) else { return }
        // Resume during a retry started listening in its own session with audio; the hold runs inside that one.
        guard !ambientEnabled, recording.isHoldOnlyStarting else { return }
        lastAudioAt = dependencies.now()
        guard !Task.isCancelled else { capture.stop(); return }
        // No audio file: a dictation of one voice needs no speaker pass.
        timeline.beginSession(at: dependencies.now(), withAudio: false)
        guard mutateRecording({ $0.activateHoldOnly() }) else { capture.stop(); return }
        updateKeepAwakeAssertion(); scheduleTimer()
        if !switchingInput { livePresentationRevision &+= 1 }
        recordEvent(.started, "Microphone started for a held dictation while paused.")
    }

    /// Ends a hold-only capture: the microphone stops, the hold's session closes, and Jot is paused again. If listening was
    /// requested meanwhile, the microphone stays on and the session simply continues. Called by `pausedHold` after it has
    /// cleared its own state. After an automatic pause, the kept listening intent still waits for Resume.
    private func stopHoldCapture() {
        guard recording.isHoldOnly else { return }
        let willStopActive: Bool
        switch recording.phase {
        case .holdOnly(.active, promoteToListening: false): willStopActive = true
        default: willStopActive = false
        }
        if willStopActive {
            capture.stop()
            drainAudio()
            timeline.flushAmbient(final: true)
            timeline.endSessionAudio(runPass: false)
        }
        let decision = mutateRecording { $0.releaseHoldOnly() }
        switch decision {
        case .ignored, .keepListening:
            return
        case .startListeningAfterCancelledHoldStart:
            if capture.running { capture.stop() }
            restartMicrophone()
        case .stopMicrophone:
            if !willStopActive && capture.running { capture.stop() }
            updateKeepAwakeAssertion(); scheduleTimer()
            resourceReadout.stateChanged()
            if willStopActive {
                recordEvent(.paused, "Microphone stopped after the held dictation.")
                transcriber.kick()
            }
        }
    }

    private func tick() {
        guard !recording.isBlocked, !recording.isQuitting else { return }
        // Paused keeps the phase ready with the microphone stopped; nothing is drained then.
        if lifecycle.phase == .ready, ambientEnabled { drainAudio() }
        tickCount += 1
        let now = dependencies.now()
        if now.timeIntervalSince(lastCapabilityCheckTime) >= 60 { refreshCapabilities() }
        if now.timeIntervalSince(lastStatsTime) >= 1 {
            samplePerformance(); lastStatsTime = now
            resourceReadout.refresh()
            let queued = transcriber.queuedAudioSeconds
            if transcriber.queuedSeconds != queued { transcriber.queuedSeconds = queued }
            if !pauseRequested, ambientEnabled || dictation.isActive, let lastAudioAt, now.timeIntervalSince(lastAudioAt) > 4 {
                recordEvent(.inputStalled, "No microphone samples for more than four seconds.")
                pause(automatic: true, reason: .inputStalled)
            }
            if !pauseRequested, ambientEnabled, !dictation.isActive, !dictation.isPending,
               SessionSplit.shouldStart(silenceMinutes: newSessionAfterSilence,
                silenceSeconds: now.timeIntervalSince(timeline.lastAmbientRowAt ?? timeline.sessionStarted),
                isMeeting: meetingTitle != nil, workPending: !transcriber.isIdle) { timeline.rotateSession() }
        }
        transcriber.kick()
        if automaticMicrophone, ambientEnabled, !pauseRequested, !preparing, canChangeInput,
           !dictation.isActive, !dictation.isPending, let next = capture.nextAutomaticInput() {
            setInput(uid: next, automatic: true)
        }
    }

    func drainAudio() {
        let packet = capture.drain()
        timeline.ingestAudio(samples: packet.samples, dropped: packet.dropped, lastAudio: packet.lastAudio, rms: packet.rms)
    }

    /// Integration/performance seam: the same ingestion and scheduling path used by
    /// microphone drains, with inference and delivery supplied through dependencies.
    public func ingestRecoveryVerification(samples: [Float], rms: Float = 0.01, at date: Date = Date()) {
        timeline.ingestAudio(samples: samples, dropped: 0, lastAudio: date, rms: rms)
        transcriber.kick()
    }

    public func beginRecoveryVerification(store: TranscriptStore, startedAt: Date = Date()) {
        lowPowerMode = { false }
        isLowPowerMode = false
        if let token = lifecycle.beginStart() { _ = lifecycle.finishStart(token, succeeded: true) }
        library.store = store
        speakers.tuningAudioKey = store.tuningAudioKey
        mutateRecording { $0.enterListeningForVerification() }
        timeline.beginSession(at: startedAt, withAudio: false)
    }

    public func flushRecoveryVerification() {
        timeline.flushAmbient(final: true)
        transcriber.kick()
    }

    /// Runs one timer tick on the injected clock, so the harness reaches the quiet split and the stalled-microphone pause without starting the timer.
    func tickRecoveryVerification() { tick() }

    /// The harness waits for Resume, or a microphone restart, to settle.
    func waitForPreparation() async {
        if let preparation { await preparation.value }
    }

    public func waitForRecoveryVerification() async {
        while !transcriber.isIdle || dictation.isBusy || cleanup.isRunning {
            transcriber.kick()
            try? await Task.sleep(for: .milliseconds(10))
        }
        await storeExecutor.flush()
        await library.waitForReads()
    }

    /// Default bounded drain budget on ordinary Quit: enough for the final buffered chunk and store commit
    /// to land, short enough that quitting never hangs.
    public static let defaultQuitDrainTimeout: Duration = .seconds(2.5)
    private static let quitStoreFlushGrace: Duration = .milliseconds(250)

    @MainActor
    private final class FlushSignal { var completed = false }

    /// True when ordinary Quit has live capture, in-flight recognition/dictation, or pending store writes to drain.
    public var needsTerminationDrain: Bool {
        recording.needsDrain(
            captureRunning: capture.running,
            dictationActive: dictation.isActive,
            dictationBusy: dictation.isBusy,
            transcriberIdle: transcriber.isIdle,
            storePendingCount: storeExecutor.pendingCount
        )
    }

    /// Quick bounded drain on ordinary Quit: stops all intake synchronously, flushes buffered audio and any active
    /// dictation hold into durable saves/recovery without late typing, waits within `timeout` for recognition and
    /// store writes to commit, and finishes with `shutdown()`. Respects committed update handoffs and cancels sleep-resume.
    public func drainForQuit(timeout: Duration = SpeechService.defaultQuitDrainTimeout) async {
        if let existing = quitDrainTask {
            await existing.value
            return
        }
        if recording.isTerminated { return }
        let wasCapturing = ambientEnabled
        let wasDictating = dictation.isActive
        let hasStore = library.store != nil

        // Stop all intake and block late field typing synchronously before yielding.
        capture.stop()
        input.discardTarget()
        input.disable()
        dictationEnabled = false
        dictation.releaseFieldEffects()
        suggestions.dismiss(action: .serviceStopped)
        typoFix.stop()
        cleanup.shutdown()
        cleanup.cancelDictationCleanup()
        inputChange?.cancel(); inputChange = nil
        updateHandoff.cancelRecovery()
        preparation?.cancel()
        diagnostic?.cancel()
        unloading?.cancel()
        _ = pausedHold.interrupt()
        capture.resetInputSearch()

        // Flush buffered audio while `ambientEnabled` is still true so `timeline.ingestAudio` accepts the
        // tail and an active dictation's end offset covers it before entering `.quitting`.
        if wasCapturing || capture.bufferedSampleCount > 0 {
            drainAudio()
            if wasCapturing { timeline.flushAmbient(final: true) }
        }
        if wasDictating {
            dictation.end()
            dictation.releaseFieldEffects()
        }
        if wasCapturing {
            timeline.endSessionAudio(runPass: false)
            if hasStore { recordEvent(.stopped, "Application quit; capture ended.") }
        }

        let decision = mutateRecording { $0.beginQuit() }
        updateKeepAwakeAssertion()

        switch decision {
        case .alreadyTerminated:
            return
        case .alreadyQuitting:
            if let existing = quitDrainTask { await existing.value }
            return
        case .beginDrain:
            break
        }

        let task = Task { @MainActor in
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if lifecycle.phase == .ready { transcriber.kick() }
                let transcriberSettled = transcriber.isIdle || transcriber.isStalled || lifecycle.phase != .ready
                let dictationSettled = !dictation.isBusy
                let pauseSettled = pausing == nil
                if transcriberSettled && dictationSettled && pauseSettled { break }
                try? await Task.sleep(for: .milliseconds(15))
            }
            transcriber.cancel()
            pausing?.cancel()
            await flushStoreBounded(grace: Self.quitStoreFlushGrace)
            shutdown()
        }
        quitDrainTask = task
        await task.value
        quitDrainTask = nil
    }

    private func flushStoreBounded(grace: Duration) async {
        guard library.store != nil || storeExecutor.pendingCount > 0 else { return }
        let signal = FlushSignal()
        let operation = storeExecutor.submit { () }
        let waiter = Task { @MainActor in
            _ = try? await operation.value
            signal.completed = true
        }
        let deadline = ContinuousClock.now + grace
        while !signal.completed && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        waiter.cancel()
    }

    public func shutdown() {
        guard !recording.isTerminated else { return }
        let wasCapturing = ambientEnabled
        let hadStore = library.store != nil
        mutateRecording { $0.markTerminated() }
        resourceReadout.shutdown()
        cleanup.shutdown(); cleanup.cancelDictationCleanup(); usageReporter.stop()
        if wasCapturing && hadStore { recordEvent(.stopped, "Application quit; capture ended.") }
        inputChange?.cancel(); inputChange = nil; updateHandoff.cancelRecovery()
        preparation?.cancel(); preparation = nil; transcriber.cancel(); diagnostic?.cancel(); diagnostic = nil
        pausing?.cancel(); pausing = nil; unloading?.cancel(); unloading = nil; pausedHold.cancelStart()
        heldBackHide?.cancel(); heldBackHide = nil; heldBackCard.hide()
        suggestions.dismiss(action: .serviceStopped)
        typoFix.stop()
        timer?.invalidate(); timer = nil
        dictation.releaseFieldEffects(); input.disable(); dictationEnabled = false
        capture.stop(); updateKeepAwakeAssertion()
        server?.stop(); server = nil
        capture.stopWatching()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer); NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        directoryLock = nil
    }

    func updateKeepAwakeAssertion() {
        keepAwake.setActive(keepMacAwakeWhileListening && ambientEnabled && capture.running)
    }
}
