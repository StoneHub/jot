# Local control surfaces

Jot is a standalone app. External same-user tools can read and change Jot's listening state through the local control API below, while Jot keeps capture, history and insertion.

## Control API

`jot controls` / `speech.controls` returns a small presentation snapshot without reading history. Version 1, the default, contains `version`, `mode`, `meetingActive`, optional `dictation`, `dictationSequence`, `suggestion`, `suggestionSequence`, and `inputLevel` (finite 0–1). Dictation states use `DictationAttempt.State`; suggestions use the existing outcome codes. Sequences are process-local counters, not session or transcript identifiers. Treat a reconnection as a fresh baseline; never replay an old completion animation.

A caller that sends `{"version": 2}` gets `version: 2` and, each only when it has a value, `meetingStartedAt` (ISO 8601 UTC, whole seconds; when the running meeting began, kept through automatic pauses) and `notice` (a `ControlNotice` code, never Jot's notice text). The codes are `models.loading`, `meeting.start-failed`, `meeting.exporting`, `meeting.end-failed`, `meeting.saved-in-parts`, `meeting.exported-uncleaned`, `meeting.stopped`, `paused.sleep`, `microphone.changed`, `microphone.stopped` and `other`; a reader must accept codes it does not know. Without `version`, the reply is byte-for-byte version 1, so `jot controls` and `jot listen` are unchanged. Any other `version` is an error.

Jot posts `space.jot.app.controlsChanged` through DistributedNotificationCenter when shortcut, listening, meeting, dictation or suggestion state changes. This carries no object or payload. It is an invalidation hint, never authoritative state or a command. Read the existing same-user Unix socket to get the snapshot; poll conservatively to recover from missed hints and refresh microphone levels only during a visible active action. Notifications do not need to be enabled to use the endpoint.

Controllers use the existing `speech.pause`, `speech.resume`, `speech.meeting_start` and `speech.meeting_end` methods. Starting capture remains an explicit user action. Opening `/Applications/Jot.app` raises the app through its existing reopen handler. A delivery-unverified state must never be presented as confirmed insertion. No controller should subscribe to transcripts merely to animate a microphone.
