# Jot (next release)

The 🎤 key (F5 on recent Mac keyboards) can now be your dictation shortcut. Choose **Use 🎤 key** in the dictation shortcut picker. Tap it to start and tap again to insert, or hold it and let go. Jot takes that key from macOS Dictation only while Jot is running with dictation on, so when you quit Jot, turn dictation off or pick another shortcut, it opens macOS Dictation again. Double-tap the 🎤 key for a suggestion, as with Fn; double-tapping Fn still works too.

Fix typos catches more of them. Jot asks the macOS spell checker, the one that draws the red underlines, which words look misspelled and points the on-device model at them. Any sentence that still has a flagged word gets its own pass, because the model sometimes hands a longer text back untouched while fixing each sentence of it reliably. After you press Tab on the typo card, double-tapping again checks typos again while flagged words remain, and goes on to a suggestion once they're gone. The card now names your key, such as "double-tap 🎤".

**Clear** on Dictations now asks before deleting saved dictations and recovery text, **Review saved dictation** from the menu bar brings Jot's window to the front when closed, typing while Jot is idle no longer wakes the app on every keystroke, and the unused Vorssaint helper and settings have been removed.
