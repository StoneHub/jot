import XCTest
@testable import JotCore

/// Isolated unit and ordered-replay tests for `RecordingLifecycle`.
/// Run with: `swift test --filter RecordingLifecycleTests`
final class RecordingLifecycleTests: XCTestCase {
    func testStartupFailureFailsClosedAndBlocksEveryCaptureRoute() {
        var state = RecordingLifecycle()
        let reason = StoreKeyStore.missingKeyMessage
        state.failStartup(reason: reason)

        XCTAssertEqual(state.startupFailure, reason)
        XCTAssertTrue(state.isBlocked)
        XCTAssertFalse(state.isMicrophoneActive)
        XCTAssertFalse(state.ambientRequested)
        XCTAssertFalse(state.canChangeInput)
        XCTAssertFalse(state.canHoldDictation(modelsLoaded: true))
        XCTAssertFalse(state.canStartHoldOnly(modelsLoaded: true, dictationActive: false))
        XCTAssertEqual(state.prepareBlocker(diagnosticActive: false), reason)

        // Every capture entry point refuses while blocked and never mutates ambient intent.
        XCTAssertEqual(state.beginPrepare(listen: true, diagnosticActive: false), .blocked(reason))
        XCTAssertEqual(state.beginPrepare(listen: false, diagnosticActive: false), .blocked(reason))
        XCTAssertFalse(state.ambientRequested)
        XCTAssertFalse(state.beginHoldOnly(modelsLoaded: true, dictationActive: false))
        XCTAssertFalse(state.beginInputSwitch())
        XCTAssertFalse(state.beginUnload())
        XCTAssertEqual(state.beginPause(automatic: false, meetingTitle: nil, captureRunning: false), .ignored)
        XCTAssertEqual(state.beginPause(automatic: true, reason: .sleep, meetingTitle: nil, captureRunning: true), .ignored)

        // Sleep/wake cannot unstick or resume a startup-blocked service.
        let sleep = state.willSleep(captureRunning: false)
        XCTAssertFalse(sleep.shouldPause)
        XCTAssertFalse(sleep.recordInterrupted)
        XCTAssertNil(sleep.reason)
        state.didWake()
        XCTAssertFalse(state.takeSleepResume())
        XCTAssertEqual(state.phase, .blocked(reason: reason))

        // Quit does not require draining when startup failed.
        XCTAssertFalse(state.needsDrain(captureRunning: false, dictationActive: false, dictationBusy: false,
                                        transcriberIdle: true, storePendingCount: 0))
        XCTAssertEqual(state.beginQuit(), .beginDrain(preserveUpdateHandoff: false))
        XCTAssertTrue(state.isQuitting)
    }

    func testAutomaticPausePreservesInterruptionReasonAcrossCompletion() {
        for reason in RecordingLifecycle.PauseReason.allCases {
            var state = RecordingLifecycle()
            XCTAssertEqual(state.beginPrepare(listen: true, diagnosticActive: false), .proceed)
            state.markStarting(listen: true)
            XCTAssertTrue(state.activateListening())

            let decision = state.beginPause(automatic: true, reason: reason, meetingTitle: "Standup", captureRunning: true)
            guard case .startDraining(let outcome, let activeReason) = decision else {
                XCTFail("Expected startDraining for \(reason), got \(decision)")
                continue
            }
            XCTAssertEqual(activeReason, reason)
            XCTAssertTrue(outcome.ambientRequested)
            XCTAssertEqual(outcome.meetingTitle, "Standup")
            XCTAssertFalse(outcome.endedMeeting)
            XCTAssertEqual(state.lastInterruption, reason)
            XCTAssertTrue(state.isPausing)
            XCTAssertFalse(state.isMicrophoneActive)

            let completion = state.finishPause(stalled: false)
            XCTAssertEqual(completion, .preservedInterruption(reason), "Automatic pause \(reason) must preserve its reason after completion")
            XCTAssertEqual(state.phase, .idle(interruption: reason))
            XCTAssertEqual(state.lastInterruption, reason)
            XCTAssertTrue(state.ambientRequested)

            // Resuming clears the preserved interruption once capture restarts.
            XCTAssertEqual(state.beginPrepare(listen: true, diagnosticActive: false), .proceed)
            state.markStarting(listen: true)
            XCTAssertTrue(state.activateListening())
            XCTAssertNil(state.lastInterruption)
        }
    }

    func testManualPauseClearsIntentEndsMeetingAndUpgradesInFlightAutomaticPause() {
        // Normal manual pause from listening.
        var normal = RecordingLifecycle()
        normal.enterListeningForVerification()
        let start = normal.beginPause(automatic: false, meetingTitle: "Sync", captureRunning: true)
        guard case .startDraining(let outcome, let reason) = start else {
            XCTFail("Expected startDraining, got \(start)")
            return
        }
        XCTAssertNil(reason)
        XCTAssertFalse(outcome.ambientRequested)
        XCTAssertNil(outcome.meetingTitle)
        XCTAssertTrue(outcome.endedMeeting)
        XCTAssertEqual(normal.finishPause(stalled: false), .endedMeeting)
        XCTAssertEqual(normal.phase, .idle(interruption: nil))
        XCTAssertFalse(normal.ambientRequested)

        // Manual pause arriving while an automatic pause is still draining upgrades it and drops the automatic reason.
        var racing = RecordingLifecycle()
        racing.enterListeningForVerification()
        _ = racing.beginPause(automatic: true, reason: .inputStalled, meetingTitle: "Standup", captureRunning: true)
        XCTAssertEqual(racing.lastInterruption, .inputStalled)
        XCTAssertEqual(racing.beginPause(automatic: false, meetingTitle: "Standup", captureRunning: false), .upgradedToManual(endedMeeting: true))
        XCTAssertFalse(racing.ambientRequested)
        XCTAssertNil(racing.lastInterruption)
        XCTAssertEqual(racing.finishPause(stalled: false), .endedMeeting)
        XCTAssertEqual(racing.phase, .idle(interruption: nil))

        // Manual pause when already idle after an automatic pause clears the kept intent, meeting, and interruption reason.
        var afterAuto = RecordingLifecycle()
        afterAuto.enterListeningForVerification()
        _ = afterAuto.beginPause(automatic: true, reason: .audioConfigurationChanged, meetingTitle: "Design", captureRunning: true)
        XCTAssertEqual(afterAuto.finishPause(stalled: false), .preservedInterruption(.audioConfigurationChanged))
        XCTAssertEqual(afterAuto.beginPause(automatic: false, meetingTitle: "Design", captureRunning: false), .clearedIdle(endedMeeting: true))
        XCTAssertFalse(afterAuto.ambientRequested)
        XCTAssertNil(afterAuto.lastInterruption)

        // Stalled recognition reports `.stalled` even during an automatic pause.
        var stalled = RecordingLifecycle()
        stalled.enterListeningForVerification()
        _ = stalled.beginPause(automatic: true, reason: .inputStalled, meetingTitle: nil, captureRunning: true)
        XCTAssertEqual(stalled.finishPause(stalled: true), .stalled)
        XCTAssertEqual(stalled.phase, .idle(interruption: nil))
    }

    func testHoldOnlyReplayCoversReleasePromotionAndAutomaticPauseIntent() {
        // 1. Paused -> hold Fn -> activate -> release -> stops microphone, stays paused without listening intent.
        var plain = RecordingLifecycle()
        XCTAssertTrue(plain.beginHoldOnly(modelsLoaded: true, dictationActive: false))
        XCTAssertTrue(plain.isHoldOnlyStarting)
        XCTAssertTrue(plain.isMicrophoneStarting)
        XCTAssertFalse(plain.beginHoldOnly(modelsLoaded: true, dictationActive: false), "Duplicate hold during start must be ignored")
        XCTAssertTrue(plain.activateHoldOnly())
        XCTAssertTrue(plain.isHoldOnlyActive)
        XCTAssertTrue(plain.isMicrophoneActive)
        XCTAssertTrue(plain.canHoldDictation(modelsLoaded: true))
        XCTAssertEqual(plain.releaseHoldOnly(), .stopMicrophone)
        XCTAssertEqual(plain.phase, .idle(interruption: nil))
        XCTAssertFalse(plain.ambientRequested)

        // 2. Paused -> hold Fn -> activate -> Resume clicked during hold -> release promotes seamlessly to listening.
        var promoted = RecordingLifecycle()
        XCTAssertTrue(promoted.beginHoldOnly(modelsLoaded: true, dictationActive: false))
        XCTAssertTrue(promoted.activateHoldOnly())
        XCTAssertEqual(promoted.beginPrepare(listen: true, diagnosticActive: false), .promotedActiveHold)
        XCTAssertTrue(promoted.ambientRequested)
        XCTAssertEqual(promoted.releaseHoldOnly(), .keepListening)
        XCTAssertEqual(promoted.phase, .listening)
        XCTAssertTrue(promoted.isMicrophoneActive)
        XCTAssertFalse(promoted.isHoldOnly)

        // 3. Paused -> hold Fn -> Resume clicked while mic still starting -> early release still starts listening.
        var promotedDuringStart = RecordingLifecycle()
        XCTAssertTrue(promotedDuringStart.beginHoldOnly(modelsLoaded: true, dictationActive: false))
        XCTAssertEqual(promotedDuringStart.beginPrepare(listen: true, diagnosticActive: false), .promotedActiveHold)
        XCTAssertEqual(promotedDuringStart.releaseHoldOnly(), .startListeningAfterCancelledHoldStart)
        XCTAssertEqual(promotedDuringStart.phase, .idle(interruption: nil))
        XCTAssertTrue(promotedDuringStart.ambientRequested)

        // 4. Automatic pause keeps ambientRequested == true; a hold-only dictation in the meantime must still stop at release.
        var afterAuto = RecordingLifecycle()
        afterAuto.enterListeningForVerification()
        _ = afterAuto.beginPause(automatic: true, reason: .inputStalled, meetingTitle: nil, captureRunning: true)
        _ = afterAuto.finishPause(stalled: false)
        XCTAssertTrue(afterAuto.ambientRequested)
        XCTAssertTrue(afterAuto.beginHoldOnly(modelsLoaded: true, dictationActive: false))
        XCTAssertTrue(afterAuto.activateHoldOnly())
        XCTAssertEqual(afterAuto.releaseHoldOnly(), .stopMicrophone)
        XCTAssertTrue(afterAuto.ambientRequested, "Hold after automatic pause must retain listening intent for Resume")
        XCTAssertEqual(afterAuto.phase, .idle(interruption: nil))
    }

    func testSleepWakeReplayAcrossPauseOrderHoldOnlyUpdateAndQuit() {
        // Wake before pause finishes waits until finishPause completes, then resumes exactly once.
        for wakeBeforeFinish in [true, false] {
            var state = RecordingLifecycle()
            state.enterListeningForVerification()
            let decision = state.willSleep(captureRunning: true)
            XCTAssertTrue(decision.shouldPause)
            XCTAssertEqual(decision.reason, .sleep)
            // Duplicate sleep notification must not lose the resume intent.
            _ = state.willSleep(captureRunning: false)
            _ = state.beginPause(automatic: true, reason: decision.reason, meetingTitle: nil, captureRunning: true)

            if wakeBeforeFinish {
                state.didWake()
                XCTAssertFalse(state.takeSleepResume(), "Must not resume before pause finishes")
                XCTAssertEqual(state.finishPause(stalled: false), .preservedInterruption(.sleep))
            } else {
                XCTAssertEqual(state.finishPause(stalled: false), .preservedInterruption(.sleep))
                XCTAssertFalse(state.takeSleepResume(), "Must not resume before wake")
                state.didWake()
            }
            XCTAssertTrue(state.takeSleepResume())
            XCTAssertFalse(state.takeSleepResume(), "Sleep resume must fire at most once")
        }

        // Hold-only while paused does NOT resume listening after wake unless Resume was requested during the hold.
        var holdNoResume = RecordingLifecycle()
        XCTAssertTrue(holdNoResume.beginHoldOnly(modelsLoaded: true, dictationActive: false))
        XCTAssertTrue(holdNoResume.activateHoldOnly())
        let sleepHold = holdNoResume.willSleep(captureRunning: true)
        XCTAssertTrue(sleepHold.shouldPause)
        _ = holdNoResume.beginPause(automatic: true, reason: sleepHold.reason, meetingTitle: nil, captureRunning: true)
        _ = holdNoResume.finishPause(stalled: false)
        holdNoResume.didWake()
        XCTAssertFalse(holdNoResume.takeSleepResume())

        var holdWithResume = RecordingLifecycle()
        XCTAssertTrue(holdWithResume.beginHoldOnly(modelsLoaded: true, dictationActive: false))
        XCTAssertTrue(holdWithResume.activateHoldOnly())
        _ = holdWithResume.beginPrepare(listen: true, diagnosticActive: false)
        let sleepPromoted = holdWithResume.willSleep(captureRunning: true)
        XCTAssertTrue(sleepPromoted.shouldPause)
        _ = holdWithResume.beginPause(automatic: true, reason: sleepPromoted.reason, meetingTitle: nil, captureRunning: true)
        _ = holdWithResume.finishPause(stalled: false)
        holdWithResume.didWake()
        XCTAssertTrue(holdWithResume.takeSleepResume())

        // Update preparation cancels pending sleep resume.
        var updateDuringSleep = RecordingLifecycle()
        updateDuringSleep.enterListeningForVerification()
        _ = updateDuringSleep.willSleep(captureRunning: true)
        _ = updateDuringSleep.beginPause(automatic: true, reason: .sleep, meetingTitle: nil, captureRunning: true)
        _ = updateDuringSleep.finishPause(stalled: false)
        XCTAssertTrue(updateDuringSleep.beginUpdate())
        updateDuringSleep.didWake()
        XCTAssertFalse(updateDuringSleep.takeSleepResume())

        // Quit cancels pending sleep resume and ignores subsequent wake.
        var quitDuringSleep = RecordingLifecycle()
        quitDuringSleep.enterListeningForVerification()
        _ = quitDuringSleep.willSleep(captureRunning: true)
        _ = quitDuringSleep.beginPause(automatic: true, reason: .sleep, meetingTitle: nil, captureRunning: true)
        XCTAssertEqual(quitDuringSleep.beginQuit(), .beginDrain(preserveUpdateHandoff: false))
        quitDuringSleep.didWake()
        XCTAssertFalse(quitDuringSleep.takeSleepResume())
    }

    func testQuitDrainRespectsUpdateAndBlocksAllLateTransitions() {
        // Active listening needs a drain; subsequent quit calls are idempotent and capture/prepare are blocked.
        var active = RecordingLifecycle()
        active.enterListeningForVerification()
        XCTAssertTrue(active.needsDrain(captureRunning: true, dictationActive: false, dictationBusy: false,
                                        transcriberIdle: true, storePendingCount: 0))
        XCTAssertEqual(active.beginQuit(), .beginDrain(preserveUpdateHandoff: false))
        XCTAssertEqual(active.beginQuit(), .alreadyQuitting)
        XCTAssertTrue(active.isQuitting)
        XCTAssertEqual(active.beginPrepare(listen: true, diagnosticActive: false), .blocked("Jot is shutting down."))
        XCTAssertFalse(active.beginHoldOnly(modelsLoaded: true, dictationActive: false))
        XCTAssertFalse(active.beginInputSwitch())
        XCTAssertEqual(active.beginPause(automatic: false, meetingTitle: nil, captureRunning: false), .ignored)
        active.markTerminated()
        XCTAssertTrue(active.isTerminated)
        XCTAssertEqual(active.beginQuit(), .alreadyTerminated)

        // Settled update handoff does not need an extra termination drain and preserves update handoff.
        var updating = RecordingLifecycle()
        updating.enterListeningForVerification()
        XCTAssertTrue(updating.beginUpdate())
        _ = updating.beginPause(automatic: true, meetingTitle: "Update", captureRunning: true)
        _ = updating.finishPause(stalled: false)
        XCTAssertFalse(updating.needsDrain(captureRunning: false, dictationActive: false, dictationBusy: false,
                                           transcriberIdle: true, storePendingCount: 0))
        XCTAssertEqual(updating.beginQuit(), .beginDrain(preserveUpdateHandoff: true))

        // Pending store writes or pending dictation still require a drain even when idle.
        let idle = RecordingLifecycle()
        XCTAssertFalse(idle.needsDrain(captureRunning: false, dictationActive: false, dictationBusy: false,
                                       transcriberIdle: true, storePendingCount: 0))
        XCTAssertTrue(idle.needsDrain(captureRunning: false, dictationActive: false, dictationBusy: false,
                                      transcriberIdle: true, storePendingCount: 1))
        XCTAssertTrue(idle.needsDrain(captureRunning: false, dictationActive: false, dictationBusy: true,
                                      transcriberIdle: true, storePendingCount: 0))
    }

    func testInputSwitchModelsOnlyLoadAndUnloadBoundaries() {
        var state = RecordingLifecycle()
        XCTAssertEqual(state.beginPrepare(listen: false, diagnosticActive: false), .proceed)
        state.markStarting(listen: false)
        XCTAssertTrue(state.modelsOnlyLoadInFlight(captureRunning: false))
        XCTAssertTrue(state.beginInputSwitch())
        XCTAssertFalse(state.canChangeInput)
        XCTAssertFalse(state.beginInputSwitch())
        state.finishInputSwitch()
        XCTAssertTrue(state.canChangeInput)
        state.finishStarting()
        XCTAssertEqual(state.phase, .idle(interruption: nil))

        // Unload blocks resume and hold-only until finished.
        XCTAssertTrue(state.beginUnload())
        XCTAssertTrue(state.isUnloading)
        XCTAssertEqual(state.beginPrepare(listen: true, diagnosticActive: false), .blocked("Jot is releasing the models."))
        XCTAssertFalse(state.beginHoldOnly(modelsLoaded: true, dictationActive: false))
        state.finishUnload()
        XCTAssertEqual(state.phase, .idle(interruption: nil))
    }
}
