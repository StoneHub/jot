# Jot (next release)

The 🎤 key (F5 on recent Mac keyboards) can now be your dictation shortcut. Choose **Use 🎤 key** in the dictation shortcut picker. Tap it to start and tap again to insert, or hold it and let go. Jot takes that key from macOS Dictation only while Jot is running with dictation on, so when you quit Jot, turn dictation off or pick another shortcut, it opens macOS Dictation again. Double-tap the 🎤 key for a suggestion, as with Fn; double-tapping Fn still works too.

Fix typos catches more of them. Jot asks the macOS spell checker, the one that draws the red underlines, which words look misspelled and points the on-device model at them. Any sentence that still has a flagged word gets its own pass, because the model sometimes hands a longer text back untouched while fixing each sentence of it reliably. After you press Tab on the typo card, double-tapping again checks typos again while flagged words remain, and goes on to a suggestion once they're gone. The card now names your key, such as "double-tap 🎤".

Live is easier to follow and to copy from. While a session records, the line being added to is large and the earlier lines step back. Each line sits under its speaker's name in that speaker's color, and a rail beside the feed lists the session's speakers with their share of the talking and marks who spoke last. Pausing no longer empties Live: paused, it shows the whole last session, and after you resume, the earlier lines stay above a "Paused" divider. Drag across speakers to select the part you want and press ⌘C to copy those words; **Copy all** copies every line on screen with its time and speaker. A dictation you held while Jot was listening now shows once in Live, Sessions and Markdown exports instead of twice.

When a held dictation is saved instead of typed (no text field, a password field, focus moved, or the shortcut was released with another key), a card by the pointer says so for 8 seconds.

Cleanup no longer replaces a spoken question with the model's answer to it. Jot refuses a cleaned phrase that adds words nobody said (more than one new word per ten spoken) and keeps the recognized text. A short phrase that cleanup would only have reworded, such as "It's" to "It is", now stays as spoken.

Reply suggestions from the on-device model stay closer to what you said. Jot no longer offers a reply that repeats the other person's question or picks a preference you never stated, and offers nothing when what you said does not support a reply. **Include window image** and its Screen Recording permission are gone, so suggestions use text only. The record of recent suggestions is kept in memory, the newest 200, and is no longer written to the history database.

Jot no longer uses the clipboard to insert dictation. Where an app does not take the Accessibility write, Jot types the text; the paste fallback has been removed.

People scrolls when the list is longer than the window, and deleting a saved session asks first. **Check model updates** has been removed from Models & updates; checking for a new Jot is unchanged. The `jot-lab` helper is no longer inside Jot.app, so `jot lab` needs a developer build.

Listening does less work. The microphone callback no longer allocates memory each time it runs, speech detection reads only newly arrived audio instead of scanning the overlap again, and a long session or a long held dictation no longer slows down as it grows.

**Clear** on Dictations now asks before deleting saved dictations and recovery text, **Review saved dictation** from the menu bar brings Jot's window to the front when closed, typing while Jot is idle no longer wakes the app on every keystroke, and the unused Vorssaint helper and settings have been removed.

Temporary speaker-pass audio (`audio/`), optional tuning recordings (`tuning-audio/*.jotaudio`), and your learned voiceprint are now encrypted alongside your transcript history. Session audio kept during listening uses an ephemeral per-file key held only in memory, while your learned voiceprint moves into the encrypted database and kept tuning recordings use a key derived from your **History key**. Existing `you.json` and `tuning-audio/*.wav` files migrate automatically on first launch, and `jot tuning export` decrypts `.jotaudio` recordings through the running app.
