import XCTest
@testable import JotCore

final class DictationShortcutTests: XCTestCase {
    private let chord = DictationShortcut(keyCode: 49, modifiers: [.control, .option], keyLabel: "Space")

    func testCustomChordStartsOnceAndConsumesRepeatAndRelease() {
        var tracker = ShortcutTracker()
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, shortcut: chord, at: 1), .init(action: .start, consume: true))
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, repeating: true, shortcut: chord, at: 1.1), .init(consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 49, modifiers: chord.modifiers, shortcut: chord, at: 1.4), .init(action: .stop, consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 49, modifiers: [], shortcut: chord, at: 1.5), .init())
    }

    func testReleasingModifiersFirstStopsOnceAndStillConsumesKeyUp() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, shortcut: chord, at: 1)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 58, modifiers: [.control], shortcut: chord, at: 1.4).action, .stop)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 49, modifiers: [], repeating: true, shortcut: chord, at: 1.5), .init(consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 49, modifiers: [], shortcut: chord, at: 1.6), .init(consume: true))
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, shortcut: chord, at: 2).action, .start)
    }

    func testUnrelatedKeyCancelsWithoutSwallowingItOrRestarting() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, shortcut: chord)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 0, modifiers: chord.modifiers, shortcut: chord), .init(action: .cancel))
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, repeating: true, shortcut: chord), .init(consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 49, modifiers: [], shortcut: chord), .init(consume: true))
    }

    func testAddedModifierCancelsInsteadOfInserting() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, shortcut: chord)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 56, modifiers: [.control, .option, .shift], shortcut: chord).action, .cancel)
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 49, modifiers: [], shortcut: chord), .init(consume: true))
    }

    func testOtherShortcutsPlainTypingAndAnOrphanRepeatPassThrough() {
        var tracker = ShortcutTracker()
        for modifiers: ShortcutModifiers in [[], [.control], [.control, .option, .command]] {
            XCTAssertEqual(tracker.handle(.keyDown, keyCode: 49, modifiers: modifiers, shortcut: chord), .init())
        }
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, repeating: true, shortcut: chord), .init())
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 0, modifiers: chord.modifiers, shortcut: chord), .init())
    }

    func testFnStillPassesThroughAndNavigationFlagsCannotStartIt() {
        var tracker = ShortcutTracker()
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 123, modifiers: [.fn], shortcut: .fn), .init())
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn), .init(action: .start))
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn), .init())
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn), .init(action: .discardTap))
    }

    func testFnCombinationCancelsAndCannotRestartWhileHeld() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 123, modifiers: [.fn], shortcut: .fn).action, .cancel)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn).action, .none)
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn, .command], shortcut: .fn).action, .cancel)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 55, modifiers: [.fn], shortcut: .fn).action, .none)
    }

    func testShortTapDiscardsWithoutStopping() {
        var tracker = ShortcutTracker()
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 10).action, .start)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 10.2).action, .discardTap)
    }

    func testShortTapClassificationUsesSuppliedPhysicalEventTimestamps() {
        var tracker = ShortcutTracker()
        // Event handling may pause for Accessibility target discovery between these
        // calls. Classification depends only on the supplied event times.
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 20)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 20.1).action, .discardTap)
    }

    func testTwoShortTapsRecoverAndThirdTapStartsANewSequence() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.1).action, .discardTap)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1.4).action, .start)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.5).action, .doubleTap)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1.7).action, .start)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.8).action, .discardTap)
    }

    func testHoldLongerThanSixtySecondsIsAnOrdinaryStop() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 5)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 70).action, .stop)
    }

    func testSecondLongHoldDoesNotBecomeDoubleTap() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1)
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.1)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1.3).action, .start)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 2).action, .stop)
    }

    func testUnrelatedKeyAndResetInvalidateDoubleTapSequence() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1)
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.1)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 0, modifiers: [], shortcut: .fn, at: 1.2), .init())
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1.3)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.4).action, .discardTap)

        tracker.reset()
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1.5)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.6).action, .discardTap)
    }

    func testCancellationInvalidatesDoubleTapSequence() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1)
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.1)
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1.2)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 0, modifiers: [.fn], shortcut: .fn, at: 1.25).action, .cancel)
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.3)
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1.4)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.5).action, .discardTap)
    }

    func testFnKeyGhostAndRepeatDoNotCancelOrCreateExtraActions() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.flagsChanged, keyCode: 63, modifiers: [.fn], shortcut: .fn, at: 1)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 63, modifiers: [.fn], repeating: true, shortcut: .fn, at: 1.05), .init())
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 55, modifiers: [.fn], shortcut: .fn, at: 1.1), .init())
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 63, modifiers: [], shortcut: .fn, at: 1.3).action, .stop)
    }

    func testConfiguredShortcutAlsoSupportsDoubleTapAndModifierRelease() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, shortcut: chord, at: 1)
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 49, modifiers: chord.modifiers, shortcut: chord, at: 1.1).action, .discardTap)
        _ = tracker.handle(.keyDown, keyCode: 49, modifiers: chord.modifiers, shortcut: chord, at: 1.3)
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 58, modifiers: [.control], shortcut: chord, at: 1.4).action, .doubleTap)
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 49, modifiers: [], shortcut: chord, at: 1.5), .init(consume: true))
    }

    func testPreferencesPersistAndInvalidOrMissingValuesFallBackToFn() throws {
        let defaults = MemoryDefaults()
        let preferences = ShortcutPreferences(defaults: defaults)
        XCTAssertEqual(preferences.load(), .fn)
        try preferences.save(chord)
        XCTAssertEqual(ShortcutPreferences(defaults: defaults).load(), chord)
        XCTAssertEqual(chord.displayName, "⌃⌥Space")
        let invalid = DictationShortcut(keyCode: 0, modifiers: [.shift], keyLabel: "A")
        XCTAssertThrowsError(try preferences.save(invalid))
        XCTAssertEqual(preferences.load(), chord)
        defaults.set(try JSONEncoder().encode(invalid), forKey: "dictationShortcut")
        XCTAssertEqual(preferences.load(), .fn)
        defaults.set(Data("broken".utf8), forKey: "dictationShortcut")
        XCTAssertEqual(preferences.load(), .fn)
        try preferences.save(.fn)
        XCTAssertEqual(preferences.load(), .fn)
    }

    // MARK: Mic key

    private let mic = DictationShortcut.micKeyCode

    func testMicKeyTapStartsAndTheNextTapStops() {
        var tracker = ShortcutTracker()
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1), .init(action: .start, consume: true))
        // The key reports its release right after the press; capture latches into live mode.
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1.04), .init(action: .latch, consume: true))
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 6), .init(action: .stop, consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 6.04), .init(consume: true))
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 7).action, .start)
    }

    func testMicKeyDoubleTapDiscardsTheShortCaptureLikeFn() {
        var tracker = ShortcutTracker()
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1).action, .start)
        _ = tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1.05)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1.3), .init(action: .doubleTap, consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1.35), .init(consume: true))
        // A third tap starts fresh; a slower second tap is an ordinary stop.
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 2).action, .start)
        _ = tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 2.05)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 2.5).action, .stop)
    }

    func testMicKeyHoldStopsOnReleaseAndRepeatsAreSwallowed() {
        var tracker = ShortcutTracker()
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1).action, .start)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], repeating: true, shortcut: .micKey, at: 1.5), .init(consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 3), .init(action: .stop, consume: true))
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 4).action, .start)
    }

    func testMicKeyPressAfterALostReleaseStops() {
        var tracker = ShortcutTracker()
        _ = tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 5), .init(action: .stop, consume: true))
    }

    func testOtherKeyEndsLatchedLiveMicCaptureQuietlyWhileHeldStillCancels() {
        var tracker = ShortcutTracker()
        // Latched live tap: plain typing ends live capture quietly and passes the key through.
        _ = tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1)
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1.04), .init(action: .latch, consume: true))
        XCTAssertEqual(tracker.handle(.flagsChanged, keyCode: 56, modifiers: [.shift], shortcut: .micKey, at: 2), .init())
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 0, modifiers: [], shortcut: .micKey, at: 3), .init(action: .endLive))
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 0, modifiers: [], shortcut: .micKey, at: 3.1), .init())
        // Held push-to-talk: another key still cancels the hold.
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 4).action, .start)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 0, modifiers: [], shortcut: .micKey, at: 4.5), .init(action: .cancel))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 4.8), .init(consume: true))
    }

    func testLatchedMicKeySubmitAndEscapeConsumeBothDownAndUp() {
        var tracker = ShortcutTracker()
        // Plain Return submits and consumes both keyDown and keyUp.
        _ = tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1)
        _ = tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 1.05)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 36, modifiers: [], shortcut: .micKey, at: 2),
                       .init(action: .submit(keyCode: 36, modifiers: []), consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 36, modifiers: [], shortcut: .micKey, at: 2.05), .init(consume: true))
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 36, modifiers: [], shortcut: .micKey, at: 2.2), .init())

        // Command-Return also submits; Shift-Return ends live mode without consuming so newline passes through.
        _ = tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 3)
        _ = tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 3.05)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 36, modifiers: [.command], shortcut: .micKey, at: 4),
                       .init(action: .submit(keyCode: 36, modifiers: [.command]), consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 36, modifiers: [.command], shortcut: .micKey, at: 4.05), .init(consume: true))

        _ = tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 5)
        _ = tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 5.05)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 36, modifiers: [.shift], shortcut: .micKey, at: 6),
                       .init(action: .endLive, consume: false))

        // Escape ends live mode without submitting and consumes both keyDown and keyUp.
        _ = tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 7)
        _ = tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 7.05)
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: 53, modifiers: [], shortcut: .micKey, at: 8),
                       .init(action: .endLive, consume: true))
        XCTAssertEqual(tracker.handle(.keyUp, keyCode: 53, modifiers: [], shortcut: .micKey, at: 8.05), .init(consume: true))
    }

    func testMicKeyPassesThroughUnlessItIsTheShortcutAndResetEndsALatch() {
        var tracker = ShortcutTracker()
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .fn, at: 1), .init())
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: chord, at: 1.1), .init())
        _ = tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 2)
        _ = tracker.handle(.keyUp, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 2.04)
        tracker.reset()
        XCTAssertEqual(tracker.handle(.keyDown, keyCode: mic, modifiers: [.fn], shortcut: .micKey, at: 3).action, .start)
    }

    func testMicKeyIsADictationShortcutOnly() throws {
        let defaults = MemoryDefaults()
        XCTAssertTrue(DictationShortcut.micKey.isValid)
        XCTAssertEqual(DictationShortcut.micKey.displayName, "🎤 Mic key")
        XCTAssertFalse(DictationShortcut(keyCode: mic, modifiers: [], keyLabel: "X").isValid)
        try ShortcutPreferences(defaults: defaults).save(.micKey)
        XCTAssertEqual(ShortcutPreferences(defaults: defaults).load(), .micKey)
        XCTAssertThrowsError(try SuggestionShortcutPreferences(defaults: defaults).save(.micKey, dictation: .fn))
        XCTAssertThrowsError(try TypoFixShortcutPreferences(defaults: defaults).save(.micKey, others: []))
    }
}
