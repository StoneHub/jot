import Combine
import Foundation
import JotCore
import JotEngine
@testable import JotService

extension RecoveryFlowChecks {
    /// Quiet and a stalled microphone are measured on the injected clock, so a tick at a later fake time reaches them without waiting.
    @MainActor static func checkQuietAndStall(directory: URL) async throws {
        let probe = Probe()
        let store = try TranscriptStore(directory: directory.appendingPathComponent("quiet"), key: .scratch)
        var dependencies = SpeechServiceDependencies(infer: { _, job, _ in
            job.samples.contains(where: { $0 != 0 }) ? probe.infer(job) : SpeechOutput(transcripts: [], text: "", processingSeconds: 0)
        }, deliver: { _, text in try probe.deliver(text) }, now: { probe.now })
        // Starting a meeting asks for the microphone before it finds listening already on.
        dependencies.microphoneAuthorization = { .authorized }
        let service = SpeechService(dependencies: dependencies)
        service.keepAudioForSpeakerPass = false; service.cleanUpTranscriptions = false
        service.newSessionAfterSilence = 10
        service.beginRecoveryVerification(store: store, startedAt: probe.now)
        defer { service.shutdown() }
        func speak() async {
            probe.now += 3
            service.ingestRecoveryVerification(samples: Array(repeating: 1, count: 48_000), at: probe.now)
            await service.waitForRecoveryVerification()
        }
        // Silent audio keeps arriving through the quiet, so the stall check leaves the tick to the quiet limit.
        func quiet(for seconds: Double) async {
            probe.now += seconds
            service.ingestRecoveryVerification(samples: Array(repeating: 0, count: 1_600), rms: 0, at: probe.now)
            await service.waitForRecoveryVerification()
            service.tickRecoveryVerification()
        }

        await speak()
        let first = service.timeline.activeSessionID
        await quiet(for: 300)
        precondition(service.timeline.activeSessionID == first, "A new session started before ten minutes of quiet")
        await quiet(for: 301)
        precondition(service.timeline.activeSessionID != first, "Ten minutes of quiet did not start a new session")
        print("PASS: ten minutes of quiet after speech starts a new session on the next tick; five minutes does not.")

        await service.startMeeting("Standup")
        precondition(service.meetingTitle == "Standup", "The meeting did not start: \(service.notice)")
        await speak()
        let meeting = service.timeline.activeSessionID
        await quiet(for: 601)
        precondition(service.timeline.activeSessionID == meeting, "A named meeting started a new session after ten minutes of quiet")
        print("PASS: a named meeting keeps its session through the same quiet.")

        probe.now += 5
        service.tickRecoveryVerification()
        precondition(service.pauseRequested && service.notice.hasPrefix("Microphone stopped delivering audio"), "Five seconds without microphone audio did not pause")
        while service.pauseRequested { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!service.ambientEnabled && service.modelsLoaded, "An automatic pause unloaded the models")
        precondition(service.notice.hasPrefix("Microphone stopped delivering audio") &&
                     service.noticeCode == .microphoneStopped &&
                     service.recording.lastInterruption == .inputStalled,
                     "Automatic stall pause lost its interruption reason after completion: notice=\(service.notice), code=\(String(describing: service.noticeCode))")
        print("PASS: five seconds without microphone audio pauses automatically, keeps models, and preserves its interruption reason after completion.")

        try await checkStartupAndQuitLifecycle(directory: directory)
    }

    /// Lock-protected synthetic microphone for isolated startup, pause, and quit-drain replay checks.
    private final class LifecycleReplayMicrophone: MicrophoneSource, @unchecked Sendable {
        private let lock = NSLock()
        private var isRunning = false
        private var starts = 0
        private var buffered: [Float] = []
        private var audioTime = Date(timeIntervalSince1970: 1_800_000_000)

        var running: Bool { lock.withLock { isRunning } }
        var startCalls: Int { lock.withLock { starts } }
        var bufferedSampleCount: Int { lock.withLock { buffered.count } }

        func queue(_ samples: [Float], at date: Date) {
            lock.withLock {
                buffered.append(contentsOf: samples)
                audioTime = date
            }
        }

        func setInput(uid: String?) throws {}
        func setInputForNextStart(uid: String?) {}
        func shouldIgnoreConfigurationChange() -> Bool { false }
        func start() throws {
            lock.withLock {
                starts += 1
                isRunning = true
            }
        }
        func stop() { lock.withLock { isRunning = false } }
        func drain() -> (samples: [Float], dropped: Int, lastAudio: Date, rms: Float) {
            lock.withLock {
                let samples = buffered
                buffered = []
                let rms: Float = samples.contains(where: { $0 != 0 }) ? 0.01 : 0
                return (samples, 0, audioTime, rms)
            }
        }
    }

    @MainActor private final class LifecycleCounters {
        var modelLoads = 0
        var cleanupCalls = 0
    }

    /// Isolated replay checks for:
    /// 1) Fail-loud, fail-closed startup on missing/wrong history key (blocking every capture route, never resetting history),
    /// 2) Preserved automatic pause interruption reasons (sleep, audio configuration change) + normal Pause audio discard,
    /// 3) Quick bounded drain on ordinary Quit (flushes tail, preserves dictation recovery with zero late typing,
    ///    never hangs on stalled recognition, respects update handoff and sleep/wake).
    /// Invoked via `JotRecoveryChecks` (called from `checkQuietAndStall`).
    @MainActor static func checkStartupAndQuitLifecycle(directory: URL) async throws {
        // 1. Missing and wrong history key at startup must fail loud and closed, block every capture route,
        //    leave Settings recovery reachable (`library.store == nil`), and never reset or delete saved history.
        let startupDir = directory.appendingPathComponent("startup-fail-closed")
        let keyA = StoreKey.random()
        let keyB = StoreKey.random()
        do {
            let seed = try TranscriptStore(directory: startupDir, key: keyA)
            let row = Transcript(sessionID: "seed-session", startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                 startSeconds: 0, endSeconds: 1.5, text: "preserved history row", mode: "ambient")
            try seed.append(row)
        }

        for (label, keyProvider) in [
            ("missing key", { @MainActor @Sendable (_: URL) throws -> StoreKey in throw StoreError.invalid(StoreKeyStore.missingKeyMessage) }),
            ("wrong key", { @MainActor @Sendable (_: URL) throws -> StoreKey in keyB })
        ] {
            let suiteName = "jot.test.startup.\(UUID().uuidString)"
            let scratchDefaults = UserDefaults(suiteName: suiteName)!
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
            let settings = JotSettings(defaults: scratchDefaults)
            let mic = LifecycleReplayMicrophone()
            let counters = LifecycleCounters()
            var deps = SpeechServiceDependencies(
                infer: { _, _, _ in SpeechOutput(transcripts: [], text: "", processingSeconds: 0) },
                deliver: { _, _ in throw DictationInput.InputError.targetChanged },
                now: Date.init
            )
            deps.makeMicrophone = { mic }
            deps.prepareModels = { _ in counters.modelLoads += 1 }
            deps.unloadModels = { _ in }
            deps.microphoneAuthorization = { .authorized }
            deps.requestMicrophoneAccess = { true }
            deps.historyKey = keyProvider
            deps.dataDirectory = { startupDir }
            deps.startLocalServer = false

            let blocked = SpeechService(dependencies: deps, settings: settings)
            await blocked.launch(askPermissions: false)
            precondition(blocked.startupFailure != nil && blocked.recording.isBlocked,
                         "Startup with \(label) did not enter blocked state")
            precondition(blocked.library.store == nil,
                         "Startup with \(label) left a store open instead of exposing Settings key recovery")
            precondition(blocked.isPaused && blocked.mode == "failed" && !blocked.notice.isEmpty,
                         "Startup with \(label) did not fail loud: mode=\(blocked.mode), notice=\(blocked.notice)")
            precondition(!blocked.canChangeInput && !blocked.canRequestSuggestion &&
                         blocked.suggestionBlocker != nil && blocked.typoFixBlocker != nil &&
                         blocked.input.startBlocker() != nil,
                         "Startup with \(label) did not block input/suggestion/typo/dictation readiness")

            // Exercise every capture route and assert each fails closed.
            blocked.prepare(confirmingDownload: true)
            blocked.prepareModelsOnly()
            precondition(blocked.prepareFromCommand() == 0, "prepareFromCommand allowed capture after \(label)")
            var startAmbientThrew = false
            do { try await blocked.startAmbient() } catch { startAmbientThrew = true }
            precondition(startAmbientThrew, "startAmbient did not throw after \(label)")
            await blocked.startMeeting("Blocked meeting")
            await blocked.enableDictation()
            blocked.holdBegan()
            blocked.setInput(uid: "built-in")
            for method in ["speech.start", "speech.resume", "models.prepare", "speech.meeting_start", "context.hook"] {
                let payload: [String: Any] = method == "speech.meeting_start"
                    ? ["method": method, "params": ["title": "Blocked"]]
                    : method == "context.hook"
                    ? ["method": method, "params": ["role": "user", "source": "codex", "conversation": "c", "text": "x"]]
                    : ["method": method, "params": [String: Any]()]
                let responseData = await blocked.handle(try JSONSerialization.data(withJSONObject: payload))
                let response = try JSONSerialization.jsonObject(with: responseData) as? [String: Any]
                precondition(response?["ok"] as? Bool == false, "IPC \(method) succeeded after \(label): \(response ?? [:])")
            }
            precondition(mic.startCalls == 0 && counters.modelLoads == 0 &&
                         !blocked.ambientEnabled && !blocked.ambientRequested &&
                         !blocked.dictationEnabled && !blocked.dictationRequested &&
                         blocked.meetingTitle == nil && !blocked.switchingInput,
                         "Capture route leaked past startup failure (\(label))")
            precondition(!blocked.needsTerminationDrain, "Startup-blocked service should not defer Quit")
            blocked.shutdown()
        }

        // Reopen with the real key and verify saved history was never reset or deleted.
        let reopened = try TranscriptStore(directory: startupDir, key: keyA)
        let preserved = try reopened.session(id: "seed-session")
        precondition(preserved.map(\.text) == ["preserved history row"],
                     "Startup failure modified or reset preserved history: \(preserved.map(\.text))")
        print("PASS: missing and wrong history keys fail loud and closed, block all capture routes, leave Settings recovery reachable, and preserve history.")

        // 2. Automatic pause interruption reasons (sleep & audio configuration change) survive pause completion;
        //    normal Pause intentionally discards session audio and clears interruption state.
        do {
            let pauseDir = directory.appendingPathComponent("auto-pause-reasons")
            let suiteName = "jot.test.pause.\(UUID().uuidString)"
            let scratchDefaults = UserDefaults(suiteName: suiteName)!
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
            let settings = JotSettings(defaults: scratchDefaults)
            let mic = LifecycleReplayMicrophone()
            let probe = Probe()
            var deps = SpeechServiceDependencies(
                infer: { _, job, _ in probe.infer(job) },
                deliver: { _, text in try probe.deliver(text) },
                now: { probe.now }
            )
            deps.makeMicrophone = { mic }
            deps.prepareModels = { _ in }
            deps.unloadModels = { _ in }
            deps.microphoneAuthorization = { .authorized }
            deps.requestMicrophoneAccess = { true }
            deps.dataDirectory = { pauseDir }
            deps.startLocalServer = false

            let service = SpeechService(dependencies: deps, settings: settings)
            service.library.store = try TranscriptStore(directory: pauseDir, key: .scratch)
            service.cleanUpTranscriptions = false
            service.cleanUpDictation = false
            service.keepAudioForSpeakerPass = false
            service.speakers.runPass = { _, _ in
                throw JotError.message("Normal Pause must discard session audio instead of running a speaker pass")
            }
            defer { service.shutdown() }

            service.prepare(confirmingDownload: true)
            await service.waitForPreparation()
            precondition(service.ambientEnabled && mic.running, "Service did not start listening")

            // Sleep preserves `.pausedForSleep` after completion and wakes cleanly.
            service.handleWillSleep()
            while service.pauseRequested { try await Task.sleep(for: .milliseconds(10)) }
            precondition(!service.ambientEnabled && service.modelsLoaded && service.ambientRequested,
                         "Sleep pause did not keep models and listening intent")
            precondition(service.noticeCode == .pausedForSleep && service.notice == "Paused for sleep." &&
                         service.recording.lastInterruption == .sleep,
                         "Sleep pause lost its reason after completion: \(service.notice)")
            service.handleDidWake()
            await service.waitForPreparation()
            precondition(service.ambientEnabled && service.notice.isEmpty && service.recording.lastInterruption == nil,
                         "Wake did not resume listening and clear sleep interruption")

            // Audio configuration change preserves `.microphoneChanged` after completion.
            service.handleAudioConfigurationChange()
            while service.pauseRequested { try await Task.sleep(for: .milliseconds(10)) }
            precondition(service.noticeCode == .microphoneChanged &&
                         service.notice == "Audio input changed. Resume when ready." &&
                         service.recording.lastInterruption == .audioConfigurationChanged &&
                         service.ambientRequested,
                         "Audio device change lost its reason after completion: \(service.notice)")

            // Resume with session audio enabled, write into the isolated session audio folder, then normal Pause must discard it.
            service.keepAudioForSpeakerPass = true
            service.prepare(confirmingDownload: true)
            await service.waitForPreparation()
            let pausedSession = service.timeline.sessionID
            service.ingestRecoveryVerification(samples: Array(repeating: 1, count: 16_000), at: probe.now)
            await service.waitForRecoveryVerification()
            service.pause()
            while service.pauseRequested { try await Task.sleep(for: .milliseconds(10)) }
            precondition(!service.ambientEnabled && !service.ambientRequested && !service.speakers.hasPendingPasses &&
                         service.recording.lastInterruption == nil && service.notice.isEmpty,
                         "Normal Pause did not clear state or unexpectedly enqueued a speaker pass")
            let audioFile = SessionAudioPaths.url(sessionID: pausedSession, in: service.timeline.sessionAudioDirectory)
            // Writer discard runs asynchronously on its queue; give it a moment to unlink.
            for _ in 0..<20 where FileManager.default.fileExists(atPath: audioFile.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(!FileManager.default.fileExists(atPath: audioFile.path),
                         "Normal Pause failed to discard session audio file")
            print("PASS: sleep and audio configuration pauses preserve their interruption reasons after completion; normal Pause discards session audio.")
        }

        // 3a. Ordinary Quit flushes buffered audio and active dictation into durable saves/recovery with ZERO late typing,
        //     bypassing slow dictation prose cleanup.
        do {
            let quitDir = directory.appendingPathComponent("quit-drain-dictation")
            let quitKey = StoreKey.random()
            let suiteName = "jot.test.quit.dictation.\(UUID().uuidString)"
            let scratchDefaults = UserDefaults(suiteName: suiteName)!
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
            let settings = JotSettings(defaults: scratchDefaults)
            let mic = LifecycleReplayMicrophone()
            let probe = Probe()
            probe.deliveryFails = false // Would succeed and record delivery if late typing were attempted.
            let counters = LifecycleCounters()
            var deps = SpeechServiceDependencies(
                infer: { _, job, _ in probe.infer(job) },
                deliver: { _, text in try probe.deliver(text) },
                now: { probe.now },
                cleanup: { _, texts, _ in
                    counters.cleanupCalls += 1
                    try? await Task.sleep(for: .seconds(10))
                    return CleanupResult(texts: texts, outcome: .unchanged)
                },
                intelligenceAvailability: { .available }
            )
            deps.makeMicrophone = { mic }
            deps.prepareModels = { _ in }
            deps.unloadModels = { _ in }
            deps.microphoneAuthorization = { .authorized }
            deps.requestMicrophoneAccess = { true }
            deps.dataDirectory = { quitDir }
            deps.startLocalServer = false

            let store = try TranscriptStore(directory: quitDir, key: quitKey)
            let service = SpeechService(dependencies: deps, settings: settings)
            service.highlightTargetField = false
            service.muteSpeakersDuringDictation = false
            service.keepAudioForSpeakerPass = false
            service.cleanUpTranscriptions = false
            service.cleanUpDictation = true
            service.beginRecoveryVerification(store: store, startedAt: probe.now)
            let activeSession = service.timeline.sessionID

            service.dictation.begin()
            probe.now += 3
            service.ingestRecoveryVerification(samples: Array(repeating: 1, count: 48_000), at: probe.now)
            await service.waitForRecoveryVerification()
            // Leave an unflushed tail in the microphone ring buffer right when Quit hits.
            probe.now += 0.5
            mic.queue(Array(repeating: 2, count: 8_000), at: probe.now)
            precondition(service.needsTerminationDrain, "Active listening/dictation should request termination drain")

            await service.drainForQuit(timeout: .seconds(2))
            precondition(service.recording.isTerminated && !service.ambientEnabled && !mic.running && !service.dictation.isActive,
                         "Quit drain did not stop capture and mark terminated")
            precondition(probe.attempts == 0 && probe.delivered.isEmpty,
                         "Quit drain attempted late typing into a target field: attempts=\(probe.attempts), delivered=\(probe.delivered)")
            precondition(counters.cleanupCalls == 0,
                         "Quit drain did not bypass slow dictation prose cleanup")

            let reopenedQuit = try TranscriptStore(directory: quitDir, key: quitKey)
            let sessionTexts = try reopenedQuit.session(id: activeSession).map(\.text)
            precondition(sessionTexts.contains("segment1") && sessionTexts.contains("segment2"),
                         "Quit drain lost the buffered tail: \(sessionTexts)")
            let recoverable = try reopenedQuit.latestRecoverableDictationAttempt()
            precondition(recoverable?.state == .deliveryFailed && recoverable?.text == "segment1 segment2",
                         "Quit drain did not preserve active dictation for recovery: \(String(describing: recoverable))")
            print("PASS: ordinary Quit flushes buffered tail and preserves active dictation for recovery with zero late typing.")
        }

        // 3b. Stalled recognizer during Quit returns within the bounded deadline (no indefinite hang).
        do {
            let hangDir = directory.appendingPathComponent("quit-drain-bounded")
            let suiteName = "jot.test.quit.bounded.\(UUID().uuidString)"
            let scratchDefaults = UserDefaults(suiteName: suiteName)!
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
            let settings = JotSettings(defaults: scratchDefaults)
            let probe = Probe()
            var deps = SpeechServiceDependencies(
                infer: { _, _, _ in
                    try await Task.sleep(for: .seconds(60))
                    return SpeechOutput(transcripts: [], text: "", processingSeconds: 0)
                },
                deliver: { _, text in try probe.deliver(text) },
                now: { probe.now }
            )
            deps.dataDirectory = { hangDir }
            deps.startLocalServer = false

            let store = try TranscriptStore(directory: hangDir, key: .scratch)
            let service = SpeechService(dependencies: deps, settings: settings)
            service.keepAudioForSpeakerPass = false
            service.cleanUpTranscriptions = false
            service.beginRecoveryVerification(store: store, startedAt: probe.now)
            probe.now += 3
            service.ingestRecoveryVerification(samples: Array(repeating: 1, count: 48_000), at: probe.now)
            precondition(service.transcriber.processing != nil, "Stalled recognition job did not start")

            let began = ContinuousClock.now
            await service.drainForQuit(timeout: .milliseconds(150))
            let elapsed = began.duration(to: .now)
            precondition(elapsed < .seconds(1.5) && service.recording.isTerminated,
                         "Quit drain hung on stalled recognition: elapsed=\(elapsed)")
            print("PASS: ordinary Quit returns within its bounded timeout even when recognition is stalled.")
        }

        // 3c & 3d. Quit respects a committed update handoff and prevents wake from restarting capture after Quit.
        do {
            let handoffDir = directory.appendingPathComponent("quit-update-sleep")
            let suiteName = "jot.test.quit.handoff.\(UUID().uuidString)"
            let scratchDefaults = UserDefaults(suiteName: suiteName)!
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
            let settings = JotSettings(defaults: scratchDefaults)
            let mic = LifecycleReplayMicrophone()
            let probe = Probe()
            var deps = SpeechServiceDependencies(
                infer: { _, job, _ in probe.infer(job) },
                deliver: { _, text in try probe.deliver(text) },
                now: { probe.now }
            )
            deps.makeMicrophone = { mic }
            deps.prepareModels = { _ in }
            deps.unloadModels = { _ in }
            deps.microphoneAuthorization = { .authorized }
            deps.requestMicrophoneAccess = { true }
            deps.dataDirectory = { handoffDir }
            deps.startLocalServer = false

            let service = SpeechService(dependencies: deps, settings: settings)
            service.library.store = try TranscriptStore(directory: handoffDir, key: .scratch)
            service.keepAudioForSpeakerPass = false
            service.cleanUpTranscriptions = false
            service.prepare(confirmingDownload: true)
            await service.waitForPreparation()
            await service.startMeeting("Release handoff")
            try await service.prepareForUpdate()
            precondition(!service.needsTerminationDrain, "Settled update handoff should terminate immediately")
            await service.drainForQuit(timeout: .seconds(1))
            precondition(!scratchDefaults.bool(forKey: JotDefaultsKey.servicePaused) &&
                         scratchDefaults.string(forKey: JotDefaultsKey.updateMeetingTitle) == "Release handoff",
                         "Quit clobbered the committed update handoff")

            // Wake arriving after sleep + Quit must never restart capture.
            let sleepQuit = SpeechService(dependencies: deps, settings: settings)
            sleepQuit.library.store = try TranscriptStore(directory: handoffDir.appendingPathComponent("sleep"), key: .scratch)
            sleepQuit.keepAudioForSpeakerPass = false
            sleepQuit.cleanUpTranscriptions = false
            sleepQuit.prepare(confirmingDownload: true)
            await sleepQuit.waitForPreparation()
            sleepQuit.handleWillSleep()
            await sleepQuit.drainForQuit(timeout: .seconds(1))
            sleepQuit.handleDidWake()
            precondition(!sleepQuit.ambientEnabled && !mic.running && sleepQuit.recording.isTerminated,
                         "Wake after Quit restarted capture")
            print("PASS: Quit respects update handoff defaults and blocks post-sleep wake restarts.")
        }
    }

    /// Resource samples must refresh their readouts without invalidating every screen that observes the service.
    @MainActor static func checkIdleRedraws(directory: URL) async throws {
        let probe = Probe()
        let store = try TranscriptStore(directory: directory.appendingPathComponent("idle"), key: .scratch)
        var recognitions = 0
        // The timer tick drains the microphone itself, as in the app, so a chunk cut by a drain is still in the queue when the same tick does its once-a-second status work.
        let microphone = ConstantMicrophone(seconds: 0.2, value: 0)
        var dependencies = SpeechServiceDependencies(infer: { _, _, _ in
            recognitions += 1
            return SpeechOutput(transcripts: [], text: "", processingSeconds: 0.05)
        }, deliver: { _, text in try probe.deliver(text) }, now: { probe.now })
        dependencies.makeMicrophone = { microphone }
        let service = SpeechService(dependencies: dependencies)
        service.keepAudioForSpeakerPass = false
        service.cleanUpTranscriptions = false
        // Digital silence waits for the chunk limit, so the shortest one keeps chunks closing during the run.
        service.settings.set(JotSettings.chunkMaximumSeconds, 1.0)
        service.beginRecoveryVerification(store: store, startedAt: probe.now)
        defer { service.shutdown(); try? service.settings.reset(JotSettings.chunkMaximumSeconds) }
        var changes = 0
        // TranscriptView observes the service, the library and the timeline; a publish from any of them redraws the whole window.
        let counter = service.objectWillChange.merge(with: service.library.objectWillChange, service.timeline.objectWillChange).sink { changes += 1 }
        defer { counter.cancel() }
        // Five seconds of digital silence, drained and ticked every 0.2 seconds like the timer. Every second the chunk limit closes a chunk, and recognition finds no speech in it. Each status second lands on a chunk close, the coincidence that used to redraw the window.
        for _ in 1...25 {
            probe.now += 0.2
            microphone.lastAudio = probe.now
            service.tickRecoveryVerification()
            await service.waitForRecoveryVerification()
        }
        precondition(recognitions == 5, "Five seconds of silence ran \(recognitions) recognitions, not five")
        precondition(changes == 0, "Resource-only ticks told the whole window to redraw \(changes) times")
        print("PASS: resource-only ticks and five recognitions that find no speech do not invalidate the whole window, even when the status second lands on a chunk close.")

        service.pause()
        while service.pauseRequested { try await Task.sleep(for: .milliseconds(10)) }
        // The transition takes one fresh CPU interval before returning to minute ticks.
        try await Task.sleep(for: .milliseconds(1200))
        changes = 0
        var readouts = 0
        let meters = service.resourceReadout.$snapshot.dropFirst().sink { _ in readouts += 1 }
        defer { meters.cancel() }
        for _ in 1...6 {
            probe.now += 60
            service.tickRecoveryVerification()
        }
        precondition(readouts == 6, "Paused CPU and memory meters stopped refreshing")
        precondition(changes == 0, "Paused resource ticks told the whole window to redraw \(changes) times")
        precondition(service.resources.valid, "The diagnostic snapshot no longer sees the current resource readout")
        print("PASS: six minute-spaced paused ticks refresh the resource meters without invalidating the whole window.")
    }

    /// Fast audio/stall ticks remain independent of slow capability housekeeping.
    /// The same immediate refresh used on foreground activation updates cached UI
    /// state; starting a hold still checks microphone authorization at point of use.
    @MainActor static func checkHousekeepingCadence(directory: URL) async throws {
        let probe = Probe()
        let store = try TranscriptStore(directory: directory.appendingPathComponent("housekeeping"), key: .scratch)
        let microphone = ConstantMicrophone(seconds: 0.2, value: 0)
        var dependencies = SpeechServiceDependencies(infer: { _, job, _ in
            probe.chunks.append(AudioClock.seconds(samples: job.samples.count))
            return SpeechOutput(transcripts: [], text: "", processingSeconds: 0.001)
        },
            deliver: { _, text in try probe.deliver(text) }, now: { probe.now })
        dependencies.makeMicrophone = { microphone }
        dependencies.microphoneAuthorization = {
            probe.microphoneChecks += 1
            return probe.microphoneAuthorization
        }
        dependencies.intelligenceAvailability = {
            probe.intelligenceChecks += 1
            return probe.intelligenceAvailability
        }
        let service = SpeechService(dependencies: dependencies)
        defer { service.shutdown() }
        precondition(service.tickInterval == 60, "Paused housekeeping still wakes more often than once a minute")
        service.keepAudioForSpeakerPass = false
        service.cleanUpTranscriptions = false
        service.beginRecoveryVerification(store: store, startedAt: probe.now)
        precondition(service.tickInterval == LowPowerListening.tickInterval(0.2), "Listening no longer drains audio five times a second (twice in Low Power Mode)")
        // The first tick establishes the background check, then fast ticks must
        // not repeat authorization/Apple Intelligence queries before 60 seconds.
        microphone.lastAudio = probe.now
        service.tickRecoveryVerification()
        await service.waitForRecoveryVerification()
        let microphoneChecks = probe.microphoneChecks, intelligenceChecks = probe.intelligenceChecks
        for _ in 1...59 {
            probe.now += 1
            microphone.lastAudio = probe.now
            service.tickRecoveryVerification()
            await service.waitForRecoveryVerification()
        }
        precondition(service.ambientEnabled && !service.pauseRequested, "Capability checks did not remain on the active listening path")
        precondition(probe.microphoneChecks == microphoneChecks && probe.intelligenceChecks == intelligenceChecks,
                     "One-second active stats still poll capabilities")
        probe.now += 1
        microphone.lastAudio = probe.now
        service.tickRecoveryVerification()
        await service.waitForRecoveryVerification()
        precondition(probe.microphoneChecks == microphoneChecks + 1 && probe.intelligenceChecks == intelligenceChecks + 1,
                     "Background capabilities were not refreshed after one minute")
        probe.microphoneAuthorization = .denied
        probe.intelligenceAvailability = .available
        service.refreshCapabilities()
        precondition(service.micPermission == .denied && service.cleanupAvailability == .available,
                     "Foreground capability refresh did not update permissions/Apple Intelligence immediately")
        probe.microphoneAuthorization = .authorized
        let granted = await service.requestMic()
        precondition(granted, "A request waited for background permission polling")
        precondition(service.micPermission == .authorized, "Explicit microphone request retained stale permission state")
        service.pause()
        while service.pauseRequested { try await Task.sleep(for: .milliseconds(10)) }
        precondition(service.tickInterval == 60 && service.isPaused && service.modelsLoaded,
                     "Pause did not restore minute housekeeping while retaining prepared models")
        await service.waitForRecoveryVerification()
        let recognitions = probe.chunks.count
        probe.now += 60
        service.tickRecoveryVerification()
        precondition(service.transcriber.isIdle && probe.chunks.count == recognitions && !service.capture.running,
                     "Delayed paused housekeeping started capture or recognition work")
        print("PASS: paused housekeeping is 60 seconds, listening drain remains 0.2 seconds, capabilities check once per minute, and foreground/request revalidation is immediate.")
    }
}
