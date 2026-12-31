import ApplicationServices
import Foundation
import JotCore
import JotEngine
@testable import JotService

private final class CoordinationMemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    private let lock = NSLock()

    init() { super.init(suiteName: nil)! }

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func removeObject(forKey key: String) { _ = lock.withLock { values.removeValue(forKey: key) } }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.withLock { storage += 1 }
    }

    var value: Int {
        lock.withLock { storage }
    }
}

private struct SyntheticGenerationProvider: GenerationProvider {
    let availability: CleanupAvailability = .available
    let isOnDevice: Bool = true
    let responder: @Sendable (ModelRequest) async throws -> String

    func generate(_ request: ModelRequest) async throws -> String {
        try await responder(request)
    }

    func generateTexts(_ request: ModelRequest) async throws -> [String] {
        [try await responder(request)]
    }
}

@MainActor
private final class CoordinationRecorder {
    var deliveryCalls = 0
    var lost = false
    var expired = false
    var notices: [String] = []
    var suggestionHandoffs = 0
    var pendingWriteContinuation: CheckedContinuation<DictationInput.DeliveryResult, Error>?
}

@MainActor
private final class SyntheticFieldDriver {
    var ownsTarget = false
    var typoFixNeedsTypingEvents = false
    var dictationOwnsTarget = false
    var captureError: Error?
    var onDemandCaptureError: Error?
    var captureCount = 0
    var onDemandCaptureCount = 0
    var clearCount = 0
    var targetIdentity: FieldAssist.TargetIdentity? = .synthetic(pid: 42, id: "field-1")
    var frame: CGRect? = CGRect(x: 100, y: 200, width: 300, height: 80)
    var observedFrame: CGRect? = CGRect(x: 100, y: 200, width: 300, height: 80)
    var field: DictationInput.SuggestionField?
    var fieldIsCurrent = true
    var suggestionState: SuggestionKeyTracker.State = .idle
    var cardVisible = false
    var lastCard: FieldAssist.CardContent?
    var placedFrames: [CGRect] = []
    var insertCalls = 0
    var replaceCalls = 0
    var writeHook: (@MainActor (String, SuggestionSeed?, DictationInput.SuggestionField) async throws -> DictationInput.DeliveryResult)?

    func makeDriver() -> FieldAssist.Driver {
        FieldAssist.Driver(
            setOwnsTarget: { [weak self] in self?.ownsTarget = $0 },
            setTypoFixNeedsTypingEvents: { [weak self] in self?.typoFixNeedsTypingEvents = $0 },
            dictationOwnsTarget: { [weak self] in self?.dictationOwnsTarget ?? false },
            captureTarget: { [weak self] in
                guard let self else { return }
                self.captureCount += 1
                if let error = self.captureError { throw error }
            },
            captureTargetOnDemand: { [weak self] in
                guard let self else { return }
                self.onDemandCaptureCount += 1
                if let error = self.onDemandCaptureError { throw error }
            },
            clearTarget: { [weak self] in self?.clearCount += 1 },
            targetIdentity: { [weak self] in self?.targetIdentity },
            targetFrame: { [weak self] _ in self?.frame },
            readSuggestionField: { [weak self] in self?.field },
            observeSuggestionField: { [weak self] _ in self?.observedFrame },
            suggestionFieldIsCurrent: { [weak self] _ in self?.fieldIsCurrent ?? false },
            screenContextReader: { nil },
            insert: { [weak self] text, field in
                guard let self else { throw DictationInput.InputError.targetChanged }
                self.insertCalls += 1
                if let hook = self.writeHook { return try await hook(text, nil, field) }
                return Self.delivery(verified: true)
            },
            replace: { [weak self] seed, text, field in
                guard let self else { throw DictationInput.InputError.targetChanged }
                self.replaceCalls += 1
                if let hook = self.writeHook { return try await hook(text, seed, field) }
                return Self.delivery(verified: true)
            },
            suggestionState: { [weak self] in self?.suggestionState ?? .idle },
            showSuggestionKeys: { [weak self] in self?.suggestionState = $0 },
            dismissSuggestionKeys: { [weak self] in self?.suggestionState = .idle },
            refreshShortcutState: {},
            isCardVisible: { [weak self] in self?.cardVisible ?? false },
            showCard: { [weak self] content, frame in
                self?.cardVisible = true
                self?.lastCard = content
                self?.placedFrames.append(frame)
            },
            placeCard: { [weak self] frame in
                self?.placedFrames.append(frame)
            },
            hideCard: { [weak self] in
                self?.cardVisible = false
            }
        )
    }

    static func delivery(verified: Bool) -> DictationInput.DeliveryResult {
        DictationInput.DeliveryResult(
            verified: verified, path: "synthetic", outcome: verified ? "verified" : "ambiguous_ax_write_no_retry",
            targetApp: "synthetic.app", targetPID: 42, role: kAXTextAreaRole, subrole: nil
        )
    }

    static func makeField(value: String, location: Int? = nil, length: Int = 0, role: String = kAXTextAreaRole) -> DictationInput.SuggestionField {
        let loc = location ?? (value as NSString).length
        let draft = SuggestionDraftSnapshot(value: value, location: loc, length: length)!
        return DictationInput.SuggestionField(
            draft: draft, bundleID: "com.example.editor", appName: "Editor",
            role: role, placeholder: nil, generation: 1, keyRevision: 1
        )
    }
}

extension RecoveryFlowChecks {
    /// Verifies DictationRecovery extraction, FieldAssist lifecycle/guards,
    /// and SuggestionCoordinator + TypoFixCoordinator coordination invariants without GUI or AX.
    @MainActor static func checkCoordinationSimplification(directory: URL) async throws {
        try await checkDictationRecoverySeparation(directory: directory)
        try await checkFieldAssistGuardsAndCancellation()
        try await checkSuggestionAndTypoFixCoordination()
    }

    @MainActor private static func waitUntil(timeout: Duration = .seconds(5), condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Timed out waiting for coordination state")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Verifies `DictationCoordinator` + `DictationRecovery` separation: unverified insertion does not retry,
    /// saved review stays read-only, `waitForRecovery` flushes cleanly, and discard paths tear down recovery state.
    @MainActor static func checkDictationRecoverySeparation(directory: URL) async throws {
        let store = try TranscriptStore(directory: directory.appendingPathComponent("dictation-recovery-owner"), key: .scratch)
        let probe = Probe()
        let recorder = CoordinationRecorder()
        let service = SpeechService(dependencies: .init(
            infer: { _, job, _ in probe.infer(job) },
            deliver: { _, _ in
                recorder.deliveryCalls += 1
                return .init(verified: false, path: "accessibility", outcome: "ambiguous_ax_write_no_retry",
                             targetApp: "synthetic", targetPID: 42, role: "AXTextArea", subrole: nil)
            },
            now: { probe.now }
        ))
        service.highlightTargetField = false
        service.muteSpeakersDuringDictation = false
        service.keepAudioForSpeakerPass = false
        service.cleanUpTranscriptions = false
        service.cleanUpDictation = false
        service.beginRecoveryVerification(store: store, startedAt: probe.now)
        defer { service.shutdown() }

        // 1. Ambiguous/unverified insertion saves `.deliveryUnverified` once without retrying.
        service.dictation.begin()
        probe.now += 3
        service.ingestRecoveryVerification(samples: Array(repeating: Float(1), count: 48_000), at: probe.now)
        await service.waitForRecoveryVerification()
        service.dictation.end()
        await service.dictation.waitForRecovery()

        precondition(recorder.deliveryCalls == 1, "Ambiguous dictation delivery retried automatically (calls=\(recorder.deliveryCalls))")
        precondition(service.dictation.currentAttempt?.state == .deliveryUnverified,
                     "Unverified delivery did not persist .deliveryUnverified: \(String(describing: service.dictation.currentAttempt?.state))")
        let reviewed = try await service.dictation.savedDictationForReview()
        precondition(reviewed?.text == "segment1" && recorder.deliveryCalls == 1,
                     "Review did not return the unverified attempt read-only")

        // 2. History reset discard cancels an active hold and drops recovery state cleanly.
        service.dictation.begin()
        probe.now += 3
        service.ingestRecoveryVerification(samples: Array(repeating: Float(2), count: 48_000), at: probe.now)
        await service.waitForRecoveryVerification()
        service.dictation.invalidateRecoveryCache()
        service.dictation.discardForHistoryReset()
        await service.dictation.waitForRecovery()
        precondition(!service.dictation.isActive && !service.dictation.isPending && service.dictation.currentAttempt == nil,
                     "discardForHistoryReset left dictation active, pending, or holding an attempt")

        print("PASS: DictationRecovery owns durable attempt state separately from delivery; unverified delivery never retries and discard paths settle cleanly.")
    }

    /// Verifies `FieldAssist` shared guards: stale-token write rejection, no late ownsTarget clobber,
    /// no automatic retry on ambiguous insertion, and live field monitoring (follow, loss, expiration).
    @MainActor static func checkFieldAssistGuardsAndCancellation() async throws {
        let env = SyntheticFieldDriver()
        let recorder = CoordinationRecorder()
        let assist = FieldAssist(driver: env.makeDriver(), gateDeadline: .seconds(3))
        let field = SyntheticFieldDriver.makeField(value: "hello world")

        // 1. Unverified write returns `.unverified` once with zero retries.
        try assist.captureTarget()
        env.writeHook = { _, _, _ in SyntheticFieldDriver.delivery(verified: false) }
        let unverified = await assist.write("!", expected: field, token: assist.generation, releaseTargetOnCompletion: true)
        precondition(unverified == .unverified && env.insertCalls == 1 && !assist.ownsTarget,
                     "Unverified write did not return .unverified once without retry")

        // 2. Stale token rejects before invoking the driver (zero late writes).
        let staleToken = assist.generation
        assist.reset(releaseKeys: true)
        let staleOutcome = await assist.write("late", expected: field, token: staleToken, releaseTargetOnCompletion: true)
        precondition(staleOutcome == .stale(verified: false) && env.insertCalls == 1,
                     "Stale token reached the write driver")

        // 3. Cancellation while a write is in flight returns `.stale` without clobbering a newer generation's ownsTarget.
        try assist.captureTarget()
        let inFlightToken = assist.generation
        env.writeHook = { _, _, _ in
            try await withCheckedThrowingContinuation { continuation in
                recorder.pendingWriteContinuation = continuation
            }
        }
        let writeTask = Task { @MainActor in
            await assist.write("in-flight", expected: field, token: inFlightToken, releaseTargetOnCompletion: true)
        }
        try await waitUntil { recorder.pendingWriteContinuation != nil }
        assist.reset(releaseKeys: true)
        try assist.captureTarget()
        precondition(assist.ownsTarget && env.ownsTarget, "New generation did not acquire target ownership")
        let continuation = recorder.pendingWriteContinuation
        recorder.pendingWriteContinuation = nil
        continuation?.resume(returning: SyntheticFieldDriver.delivery(verified: true))
        let cancelledWrite = await writeTask.value
        precondition(cancelledWrite == .stale(verified: true), "Dismissed in-flight write did not report .stale(verified: true)")
        precondition(assist.ownsTarget && env.ownsTarget, "Stale write completion clobbered the newer generation's ownsTarget")

        // 4. Selection unavailable and target changed map without retry.
        env.writeHook = { _, _, _ in throw DictationInput.InputError.selectionUnavailable }
        let seed = TypoFixEdit(source: "hello world", corrected: "hi world")!.seed
        let selOutcome = await assist.write("hi", replacing: seed, expected: field, token: assist.generation, releaseTargetOnCompletion: true)
        precondition(selOutcome == .selectionUnavailable && env.replaceCalls == 1, "selectionUnavailable did not classify cleanly")

        // 5. Field monitoring follows frame updates, detects field loss, and enforces expiration.
        assist.reset(releaseKeys: true)
        try assist.captureTarget()
        let movedFrame = CGRect(x: 240, y: 310, width: 300, height: 80)
        env.observedFrame = movedFrame
        assist.monitorField(
            field, token: assist.generation, interval: .milliseconds(10), expiration: .seconds(2),
            onExpired: {}, onLost: { recorder.lost = true }
        )
        try await waitUntil { env.placedFrames.contains(movedFrame) }
        env.observedFrame = nil
        try await waitUntil { recorder.lost }

        assist.reset(releaseKeys: true)
        try assist.captureTarget()
        env.observedFrame = movedFrame
        assist.monitorField(
            field, token: assist.generation, interval: .milliseconds(10), expiration: .milliseconds(25),
            onExpired: { recorder.expired = true }, onLost: {}
        )
        try await waitUntil { recorder.expired }
        assist.reset(releaseKeys: true)

        print("PASS: FieldAssist enforces generation cancellation, zero late writes, single-attempt unverified writes, and field monitoring.")
    }

    /// Verifies `SuggestionCoordinator` and `TypoFixCoordinator` coordination over `FieldAssist`:
    /// secure/unreadable field refusal, dictation target protection, double-Fn typo preview -> Tab -> suggestion handoff,
    /// and single-attempt unverified suggestion acceptance.
    @MainActor static func checkSuggestionAndTypoFixCoordination() async throws {
        let settings = JotSettings(defaults: CoordinationMemoryDefaults())
        let recorder = CoordinationRecorder()
        let modelCalls = AtomicCounter()
        let typoModel = ChosenModel(.typoFix, settings: settings, apple: SyntheticGenerationProvider { _ in
            modelCalls.increment()
            return "I think the meeting"
        }, key: { _ in nil })
        let suggestionModel = ChosenModel(.suggestions, settings: settings, apple: SyntheticGenerationProvider { _ in
            return "Let's meet tomorrow morning."
        }, key: { _ in nil })

        // 1. Secure field rejection on SuggestionCoordinator: no model call, no write, target released.
        let secureEnv = SyntheticFieldDriver()
        secureEnv.captureError = DictationInput.InputError.secureField
        let secureSuggestions = SuggestionCoordinator(
            assist: FieldAssist(driver: secureEnv.makeDriver(), gateDeadline: .seconds(3)),
            store: { nil }, allowed: { true }, readsScreen: { false }, matchesHeardSpeech: { false },
            model: suggestionModel, keyboardEligible: true, observeKeyboardSource: false,
            notice: { recorder.notices.append($0) }
        )
        secureSuggestions.request()
        precondition(secureSuggestions.diagnostics["outcome"] as? String == "unsupported-field",
                     "Secure field was not refused as unsupported-field")
        precondition(!secureEnv.ownsTarget && secureEnv.insertCalls == 0 && secureEnv.replaceCalls == 0,
                     "Secure field refusal retained target or attempted a write")

        // 2. Dictation target protection: refusal/blocker never captures or clears a dictation hold's field.
        let dictEnv = SyntheticFieldDriver()
        dictEnv.dictationOwnsTarget = true
        let protectedSuggestions = SuggestionCoordinator(
            assist: FieldAssist(driver: dictEnv.makeDriver(), gateDeadline: .seconds(3)),
            store: { nil }, allowed: { false }, readsScreen: { false }, matchesHeardSpeech: { false },
            model: suggestionModel, keyboardEligible: true, observeKeyboardSource: false,
            notice: { recorder.notices.append($0) }
        )
        protectedSuggestions.refuse("No suggestion while a dictation is in progress.", anchorToField: true)
        precondition(dictEnv.captureCount == 0 && dictEnv.clearCount == 0,
                     "Suggestion refusal touched a dictation hold's captured field")

        let protectedTypo = TypoFixCoordinator(
            assist: FieldAssist(driver: dictEnv.makeDriver(), gateDeadline: .seconds(10)),
            model: typoModel, countUsage: { _ in },
            shortcutName: { "⌃⌥Space" }, suggestionGesture: { "double-tap Fn" },
            notice: { recorder.notices.append($0) }
        )
        protectedTypo.press(blocker: "Finish the dictation, then fix typos.")
        precondition(dictEnv.captureCount == 0 && dictEnv.clearCount == 0,
                     "TypoFix blocker touched a dictation hold's captured field")

        // 3. Unreadable field on TypoFixCoordinator: no model call, no write.
        let unreadableEnv = SyntheticFieldDriver()
        unreadableEnv.field = nil
        let unreadableTypo = TypoFixCoordinator(
            assist: FieldAssist(driver: unreadableEnv.makeDriver(), gateDeadline: .seconds(10)),
            model: typoModel, countUsage: { _ in },
            shortcutName: { "⌃⌥Space" }, suggestionGesture: { "double-tap Fn" },
            notice: { recorder.notices.append($0) }
        )
        unreadableTypo.press(blocker: nil)
        try await waitUntil { unreadableTypo.diagnostics["running"] as? Bool == false }
        precondition(unreadableTypo.diagnostics["outcome"] as? String == TypoFixOutcome.unreadableField.rawValue && modelCalls.value == 0 && unreadableEnv.replaceCalls == 0,
                     "Unreadable field reached typo model or wrote to the field")

        // 4. Request-only double-Fn typo preview -> Tab applies once -> second double-Fn hands off to suggestion.
        let flowEnv = SyntheticFieldDriver()
        flowEnv.field = SyntheticFieldDriver.makeField(value: "i thnik teh meeting")
        flowEnv.writeHook = { [weak flowEnv] replacement, seed, field in
            if let seed {
                let updated = (field.draft.value as NSString).replacingCharacters(in: NSRange(location: seed.location, length: seed.length), with: replacement)
                flowEnv?.field = SyntheticFieldDriver.makeField(value: updated)
            }
            return SyntheticFieldDriver.delivery(verified: true)
        }
        let typoFlow = TypoFixCoordinator(
            assist: FieldAssist(driver: flowEnv.makeDriver(), gateDeadline: .seconds(10)),
            model: typoModel, countUsage: { _ in },
            shortcutName: { "⌃⌥Space" }, suggestionGesture: { "double-tap Fn" },
            notice: { recorder.notices.append($0) }
        )
        typoFlow.check { recorder.suggestionHandoffs += 1 }
        try await waitUntil { typoFlow.showsPreview }
        precondition(flowEnv.replaceCalls == 0 && recorder.suggestionHandoffs == 0 && flowEnv.suggestionState == .ready,
                     "Double-Fn typo preview wrote before Tab or handed off prematurely")

        flowEnv.suggestionState = .accepting
        typoFlow.acceptPreview()
        try await waitUntil { typoFlow.diagnostics["running"] as? Bool == false }
        precondition(flowEnv.replaceCalls == 1 && flowEnv.field?.draft.value == "I think the meeting",
                     "Tab on typo preview did not apply the verified fix once")

        // Second double-Fn on the fixed field hands off directly to suggestions without re-running typo model.
        let callsBeforeSecondDoubleTap = modelCalls.value
        typoFlow.check { recorder.suggestionHandoffs += 1 }
        try await waitUntil { recorder.suggestionHandoffs == 1 }
        precondition(modelCalls.value == callsBeforeSecondDoubleTap,
                     "Second double-Fn on fixed field did not hand off directly to suggestions")
        typoFlow.endSequence()

        // 5. On-demand wake retry for SuggestionCoordinator and TypoFixCoordinator (#358),
        // progressive wake polling schedule, and delivery readback schedule bounds.
        var wakeDelaysSlept: [Duration] = []
        var wakeProbes = 0
        let wokenValue: String = try await ShortcutTargetAcquisition.pollAfterWake(
            sleep: { wakeDelaysSlept.append($0) },
            probe: {
                wakeProbes += 1
                if wakeProbes < 2 { throw DictationInput.InputError.noTextField(app: "com.example.electron", role: "AXGroup") }
                return "AXTextArea"
            }
        )
        precondition(wokenValue == "AXTextArea" && wakeProbes == 2 && wakeDelaysSlept == [.milliseconds(20), .milliseconds(30)],
                     "Progressive wake poll did not return early once editable field appeared: \(wakeDelaysSlept)")

        var securePolls = 0
        do {
            let _: String = try await ShortcutTargetAcquisition.pollAfterWake(
                sleep: { _ in },
                probe: {
                    securePolls += 1
                    throw DictationInput.InputError.secureField
                }
            )
            preconditionFailure("Secure field must abort wake polling immediately")
        } catch DictationInput.InputError.secureField {
            precondition(securePolls == 1, "Secure field did not abort on first poll")
        }

        // Verify wall-clock budget caps slow probes so total time stays within 250 ms.
        var clock = ContinuousClock.now
        var budgetDelays: [Duration] = []
        var budgetProbes = 0
        do {
            let _: String = try await ShortcutTargetAcquisition.pollAfterWake(
                budget: .milliseconds(250),
                now: { clock },
                sleep: { delay in
                    budgetDelays.append(delay)
                    clock = clock.advanced(by: delay)
                },
                probe: {
                    budgetProbes += 1
                    clock = clock.advanced(by: .milliseconds(120))
                    throw DictationInput.InputError.noTextField(app: "com.example.slow", role: "AXGroup")
                }
            )
            preconditionFailure("Persistent noTextField should fail after wall-clock budget")
        } catch DictationInput.InputError.noTextField {
            precondition(budgetProbes == 2 && budgetDelays == [.milliseconds(20), .milliseconds(30)],
                         "Slow probes did not stop at wall-clock budget: probes=\(budgetProbes), delays=\(budgetDelays)")
        }

        let totalReadback = DictationInput.readbackDelays.reduce(Duration.zero, +)
        precondition(totalReadback == .milliseconds(750), "unicode_hid readback budget drifted from 750 ms: \(totalReadback)")
        let stabilityElapsed = DictationInput.readbackDelays.prefix(DictationInput.readbackStabilityIndex + 1).reduce(Duration.zero, +)
        precondition(stabilityElapsed == .milliseconds(450), "unicode_hid stability threshold drifted from 450 ms: \(stabilityElapsed)")

        // SuggestionCoordinator recovers via captureTargetOnDemand when initial sync capture sees .noTextField.
        let wakeSugEnv = SyntheticFieldDriver()
        wakeSugEnv.captureError = DictationInput.InputError.noTextField(app: "com.example.electron", role: "AXGroup")
        wakeSugEnv.field = SyntheticFieldDriver.makeField(value: "draft reply", location: 0, length: 11)
        let wakeSuggestions = SuggestionCoordinator(
            assist: FieldAssist(driver: wakeSugEnv.makeDriver(), gateDeadline: .seconds(3)),
            store: { nil }, allowed: { true }, readsScreen: { false }, matchesHeardSpeech: { false },
            model: suggestionModel, keyboardEligible: true, observeKeyboardSource: false,
            notice: { recorder.notices.append($0) }
        )
        wakeSuggestions.request()
        try await waitUntil { wakeSuggestions.diagnostics["outcome"] as? String == "ready" }
        precondition(wakeSugEnv.captureCount == 1 && wakeSugEnv.onDemandCaptureCount == 1 && wakeSugEnv.ownsTarget,
                     "SuggestionCoordinator did not recover via on-demand AX wake")
        wakeSuggestions.dismiss(action: .serviceStopped)

        // TypoFixCoordinator recovers via captureTargetOnDemand when initial sync capture sees .noTextField.
        let wakeTypoEnv = SyntheticFieldDriver()
        wakeTypoEnv.captureError = DictationInput.InputError.noTextField(app: "com.example.electron", role: "AXGroup")
        wakeTypoEnv.field = SyntheticFieldDriver.makeField(value: "i thnik teh meeting")
        let wakeTypo = TypoFixCoordinator(
            assist: FieldAssist(driver: wakeTypoEnv.makeDriver(), gateDeadline: .seconds(10)),
            model: typoModel, countUsage: { _ in },
            shortcutName: { "⌃⌥Space" }, suggestionGesture: { "double-tap Fn" },
            notice: { recorder.notices.append($0) }
        )
        wakeTypo.check { recorder.suggestionHandoffs += 1 }
        try await waitUntil { wakeTypo.showsPreview }
        precondition(wakeTypoEnv.captureCount == 1 && wakeTypoEnv.onDemandCaptureCount == 1 && wakeTypoEnv.ownsTarget,
                     "TypoFixCoordinator did not recover via on-demand AX wake")
        wakeTypo.stop()

        // 6. Unverified suggestion Tab acceptance does not retry, and dismissed suggestion writes nothing.
        let sugEnv = SyntheticFieldDriver()
        let selectedText = "meet tmrw morning"
        sugEnv.field = SyntheticFieldDriver.makeField(value: selectedText, location: 0, length: (selectedText as NSString).length)
        sugEnv.writeHook = { _, _, _ in SyntheticFieldDriver.delivery(verified: false) }
        let suggestions = SuggestionCoordinator(
            assist: FieldAssist(driver: sugEnv.makeDriver(), gateDeadline: .seconds(3)),
            store: { nil }, allowed: { true }, readsScreen: { false }, matchesHeardSpeech: { false },
            model: suggestionModel, keyboardEligible: true, observeKeyboardSource: false,
            notice: { recorder.notices.append($0) }
        )
        suggestions.request()
        try await waitUntil { suggestions.diagnostics["outcome"] as? String == "ready" }
        precondition(sugEnv.replaceCalls == 0 && sugEnv.insertCalls == 0 && sugEnv.suggestionState == .ready,
                     "Suggestion wrote before Tab")

        sugEnv.suggestionState = .accepting
        suggestions.accept()
        try await waitUntil { suggestions.diagnostics["outcome"] as? String != "ready" }
        precondition(suggestions.diagnostics["outcome"] as? String == "insertion-unverified",
                     "Unverified suggestion accept did not record insertion-unverified")
        precondition(sugEnv.replaceCalls == 1 && sugEnv.insertCalls == 0 && (suggestions.diagnostics["insertions"] as? Int) == 0,
                     "Unverified suggestion acceptance retried or miscounted insertions")

        // Dismissed suggestion before Tab never writes.
        suggestions.request()
        try await waitUntil { suggestions.diagnostics["outcome"] as? String == "ready" }
        suggestions.dismiss(action: .escape)
        suggestions.accept()
        try await Task.sleep(for: .milliseconds(20))
        precondition(sugEnv.replaceCalls == 1 && sugEnv.insertCalls == 0,
                     "Dismissed suggestion performed a late write")

        protectedSuggestions.dismiss(action: .serviceStopped)
        protectedTypo.stop()
        unreadableTypo.stop()
        typoFlow.stop()
        suggestions.dismiss(action: .serviceStopped)

        print("PASS: SuggestionCoordinator and TypoFixCoordinator preserve secure-field refusal, dictation target protection, request-only double-Fn/Tab flow, and single-attempt unverified acceptance.")
    }
}
