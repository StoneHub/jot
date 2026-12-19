import Foundation
import JotCore
@testable import JotService

/// Pure state checks: these never install an event tap or touch a user's field.
enum ShortcutInputChecks {
    static func run() {
        let fn = ShortcutEventTap()
        fn.configure { $0.fnSuggestionsEnabled = true }
        precondition(fn.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [.fn], at: 10).actions == [.start])
        // Main can be delayed by AX or storage; the tap must classify the physical
        // release from its timestamp before any start callback has run.
        precondition(fn.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [], at: 10.05).actions == [.discardTap])
        precondition(fn.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [.fn], at: 10.2).actions == [.start])
        precondition(fn.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [], at: 10.25).actions == [.doubleTap])
        precondition(fn.decideForTesting(.keyDown, keyCode: 179, modifiers: [], at: 10.26) ==
            .init(consume: false, actions: []), "Fn companion key must pass through")

        let chord = ShortcutEventTap()
        let shortcut = DictationShortcut(keyCode: 49, modifiers: [.control, .option], keyLabel: "Space")
        chord.configure { $0.shortcut = shortcut }
        precondition(chord.decideForTesting(.keyDown, keyCode: 49, modifiers: [], at: 0.5) ==
            .init(consume: false, actions: []), "Idle typing never wakes main")
        precondition(chord.decideForTesting(.keyDown, keyCode: 49, modifiers: shortcut.modifiers, at: 1) ==
            .init(consume: true, actions: [.start]))
        precondition(chord.decideForTesting(.keyDown, keyCode: 49, modifiers: shortcut.modifiers,
            repeating: true, at: 1.1) == .init(consume: true, actions: []),
            "A held chord's auto-repeat must be consumed without counting as typing, which cancels the field lookup")
        precondition(chord.decideForTesting(.keyUp, keyCode: 49, modifiers: shortcut.modifiers, at: 1.5) ==
            .init(consume: true, actions: [.stop(1.5)]))
        precondition(chord.decideForTesting(.keyDown, keyCode: 49, modifiers: shortcut.modifiers, at: 2.0) ==
            .init(consume: true, actions: [.start]))
        precondition(chord.decideForTesting(.keyDown, keyCode: 0, modifiers: [], at: 2.2) ==
            .init(consume: false, actions: [.typed, .cancel]), "Unrelated typing during a hold cancels both target lookup and hold")

        let mic = ShortcutEventTap()
        let micCode = DictationShortcut.micKeyCode
        mic.configure { $0.shortcut = .micKey; $0.fnSuggestionsEnabled = true }
        precondition(mic.decideForTesting(.keyDown, keyCode: micCode, modifiers: [.fn], at: 3) ==
            .init(consume: true, actions: [.start]), "The mic key starts without counting as typing, and macOS never sees it")
        precondition(mic.decideForTesting(.keyUp, keyCode: micCode, modifiers: [.fn], at: 3.04) ==
            .init(consume: true, actions: [.latch]), "A tapped mic key latches into live dictation")
        precondition(mic.decideForTesting(.keyDown, keyCode: micCode, modifiers: [.fn], at: 8) ==
            .init(consume: true, actions: [.stop(8)]), "The next mic press stops without dropping the captured field")
        _ = mic.decideForTesting(.keyUp, keyCode: micCode, modifiers: [.fn], at: 8.04)
        // Latched tap + Return consumes Return without emitting .typed so the field stays captured for tail flush + submit.
        _ = mic.decideForTesting(.keyDown, keyCode: micCode, modifiers: [.fn], at: 8.1)
        _ = mic.decideForTesting(.keyUp, keyCode: micCode, modifiers: [.fn], at: 8.15)
        precondition(mic.decideForTesting(.keyDown, keyCode: 36, modifiers: [], at: 8.3) ==
            .init(consume: true, actions: [.submit(keyCode: 36, modifiers: [], at: 8.3)]),
            "Return while latched must submit without emitting .typed")
        precondition(mic.decideForTesting(.keyUp, keyCode: 36, modifiers: [], at: 8.34) ==
            .init(consume: true, actions: []), "Return keyUp must also be consumed")
        // Latched tap + Escape consumes Escape and ends live mode without submitting.
        _ = mic.decideForTesting(.keyDown, keyCode: micCode, modifiers: [.fn], at: 8.36)
        _ = mic.decideForTesting(.keyUp, keyCode: micCode, modifiers: [.fn], at: 8.4)
        precondition(mic.decideForTesting(.keyDown, keyCode: 53, modifiers: [], at: 8.44) ==
            .init(consume: true, actions: [.endLive]), "Escape while latched must end live dictation cleanly")
        precondition(mic.decideForTesting(.keyUp, keyCode: 53, modifiers: [], at: 8.46) ==
            .init(consume: true, actions: []), "Escape keyUp must also be consumed")
        precondition(mic.decideForTesting(.keyDown, keyCode: micCode, modifiers: [.fn], at: 8.5).actions == [.start])
        _ = mic.decideForTesting(.keyUp, keyCode: micCode, modifiers: [.fn], at: 8.55)
        precondition(mic.decideForTesting(.keyDown, keyCode: micCode, modifiers: [.fn], at: 8.7) ==
            .init(consume: true, actions: [.doubleTap]), "Double-tapping the mic key is Fn's double tap")
        _ = mic.decideForTesting(.keyUp, keyCode: micCode, modifiers: [.fn], at: 8.75)
        _ = mic.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [.fn], at: 9)
        _ = mic.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [], at: 9.05)
        _ = mic.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [.fn], at: 9.2)
        precondition(mic.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [], at: 9.25).actions == [.suggestionRefused],
            "Double-tap Fn stays the suggestion gesture while the mic key dictates")
        mic.configure { $0.recordingShortcut = true }
        precondition(mic.decideForTesting(.keyDown, keyCode: micCode, modifiers: [.fn], at: 9.5) ==
            .init(consume: true, actions: [.micKeyPicked]), "An open picker gets the mic key instead of macOS Dictation")
        precondition(mic.decideForTesting(.keyUp, keyCode: micCode, modifiers: [.fn], at: 9.55) == .init(consume: true, actions: []))
        precondition(mic.decideForTesting(.keyDown, keyCode: 0, modifiers: [], at: 9.6) == .init(consume: false, actions: []))
        mic.configure { $0.recordingShortcut = false; $0.dictationEnabled = false }
        precondition(mic.decideForTesting(.keyDown, keyCode: micCode, modifiers: [.fn], at: 10).consume == false,
            "With dictation off, the mic key goes back to macOS")

        let typoFix = ShortcutEventTap()
        typoFix.configure { $0.typoFixShortcut = TypoFixShortcutPreferences.standard }
        precondition(typoFix.decideForTesting(.keyDown, keyCode: 49, modifiers: [.control, .option], at: 2) ==
            .init(consume: true, actions: [.typoFixRequest]), "Fix typos takes its key without counting it as typing")
        precondition(typoFix.decideForTesting(.keyDown, keyCode: 49, modifiers: [.control, .option], repeating: true, at: 2.1) ==
            .init(consume: true, actions: []), "Holding the Fix typos key does not repeat the request")
        precondition(typoFix.decideForTesting(.keyUp, keyCode: 49, modifiers: [.control, .option], at: 2.2) ==
            .init(consume: true, actions: []))
        precondition(typoFix.decideForTesting(.keyDown, keyCode: 49, modifiers: [], at: 2.3) ==
            .init(consume: false, actions: []), "Idle Space does not emit typing without an active fix or sequence")
        typoFix.configure { $0.observeTyping = true }
        precondition(typoFix.decideForTesting(.keyDown, keyCode: 49, modifiers: [], at: 2.4) ==
            .init(consume: false, actions: [.typed]), "A plain Space emits typing while Fix typos is active")

        let disabled = ShortcutEventTap()
        disabled.configure { $0.dictationEnabled = false }
        precondition(disabled.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [.fn], at: 1) ==
            .init(consume: false, actions: []))
        precondition(disabled.decideForTesting(.flagsChanged, keyCode: 63, modifiers: [], at: 1.1) ==
            .init(consume: false, actions: []))

        let ticket = ShortcutTargetTicket(generation: 7, pid: 123)
        precondition(ticket.accepts(generation: 7, frontmostPID: 123))
        precondition(!ticket.accepts(generation: 8, frontmostPID: 123), "Cancelled press must reject its late AX result")
        precondition(!ticket.accepts(generation: 7, frontmostPID: 456), "Focus moved to another app")
        precondition(ticket.accepts(generation: 7, frontmostPID: 123, targetPID: 999, isNonActivating: true),
            "Non-activating floating panel target must be accepted while frontmost app stays unchanged")
        precondition(!ticket.accepts(generation: 7, frontmostPID: 456, targetPID: 999, isNonActivating: true),
            "Non-activating panel target must reject when frontmost app changed mid-acquisition")
        print("PASS: shortcut tap ordering, Fn pass-through, chord consumption and repeat, mic key tap and macOS hand-back, Fix typos key, disabled state and stale target gates.")
    }
}
