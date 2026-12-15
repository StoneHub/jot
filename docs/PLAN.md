# Plan

## Goal and current state

Say it once. Jot types it where you are and remembers who said it, all on your Mac.

Updated December 2026 (post-0.3.9). [AGENTS.md](../AGENTS.md) governs delivery and preservation; [SWARM.md](SWARM.md) governs claims and integration. GitHub issues hold the work; this page orders current Mac priorities.

Shipped baseline:
- Core architecture & modules: direct owners in `JotService` (#401), `RecordingLifecycle` state machine with loud-closed startup failures and bounded Quit draining, `DictationRecovery` separated from delivery, shared `FieldAssist` lifecycle across suggestions and typo fixes, `JotEngine` (#220) with `RecognitionEngine` seam (#367), `JotLabCore` extracted with `jot-lab` unbundled (#406), Swift 6 complete strict concurrency, and direct `FoundationModels` calls (#391).
- Storage & privacy: encrypted SQLite history (#369) over one shared serialized `SQLiteConnection` with typed helpers, an explicit migration ladder, and `transcript_dictation_time` partial indexing (#413); encrypted ephemeral session audio, tuning audio, and `user_voice` (#400); scaled incremental dictation recovery and materialized session summaries (#208/#209 via #407); whole-day opt-out guards in anonymous usage analytics; and unsupported-database preservation (#205).
- Audio, speakers & accuracy: speaker scoring and local accuracy gate (#218, #222 via #231/#370), dropped-words fix (#215), #219 window-length experiment (kept 3 s ambient default while keeping held-dictation recovery writes short and independent), bounded session-audio writes (#207), real-time capture/VAD/encrypted-audio hot-path hardening (#402), and bounded `jot listen` CLI (#192) plus MCP `transcripts_wait`.
- Dictation, cleanup & assist: 🎤 (F5) key dictation alongside Fn and sentence-level typo fixes (#390), verified AX + Unicode HID insertion including empty-editor VS Code handling (#410, #411), cleanup answer-rejection validation (#393), grounded local reply suggestions (#235 via #408), and simplification cuts removing Vorssaint (#399), the suggestion evaluator (archived at `archive/suggestion-eval`, #401), window screenshots and clipboard paste fallback (#403), SQLite `SuggestionHistory` (replaced by a bounded 200-entry in-memory ring buffer, #405), and `ModelUpdate` checks (#406).

## Next work, in order

| Priority | Work | Reason and boundary |
| --- | --- | --- |
| 1 | Real-audio recognition & speaker quality | Evaluate kept tuning audio with `jot lab` before changing recognition defaults or models; preserve the 3 s live cadence unless real-audio measurements show a clear gain. |
| 2 | #37 mid-session speaker pass | Live speakers stay unnamed until a session ends; keep CPU overhead low when running passes during long sessions. |
| 3 | #221 per-row speaker corrections | Allow correcting wrong speaker attributions in Sessions so real audio can score and improve speaker matching. |
| 4 | Remaining agent-listening follow-ups (#195–#200) | Verify hook wake behavior and opt-in prompt context before expanding CLI/MCP listening surfaces. |
| 5 | Public release & notarized distribution | Follow [RELEASING.md](RELEASING.md) once the real-app insertion matrix and release gates are green. |

Parked / later work:
- Field-aware dictation style (#39), meeting notes (#38), vocabulary suggestions (#42), calendar meeting names (#40), and microphone proximity (#33).
- Broader suggestion scope (#79 Jot-managed Terminal bridge, #90 drafting quality, #139/#140 multi-session tuning) remains parked behind the priorities above. Window screenshots (#162) and the old evaluation harness were removed rather than kept dormant.

When release delivery is requested, ship the completed batch so Monroe's other Mac updates in-app.

## Refactor only the next responsibility being changed

`SpeechService`, `DictationInput`, `TranscriptStore` and `SuggestionCoordinator` remain large. Prefer coherent owners over moving arbitrary extensions to satisfy a line count:

- Extract database opening/schema/feed ownership when changing those contracts, keeping one serialized connection and atomic transactions.
- Separate focus/target lifecycle from delivery transactions when adding insertion behavior. Keep generation and cancellation checks together with the write they protect.
- Separate suggestion source preparation from receipt/card orchestration when adding context sources. Preserve request, field and source revision validation across every suspension.
- Move settings/status projection out of service lifecycle orchestration when changing those surfaces; avoid a new layer of forwarding protocols.

## Evidence and delivery

Judge Jot by release-to-field median/p95, transcript and speaker quality on known audio, no lost audio, and no main-thread stall over 50 ms while listening. Compare the same configuration, models and workload; export `jot diagnostics` before restarting. Static work-growth findings are not measured speedups.

Follow [AGENTS.md](../AGENTS.md) for proportional checks and solo delivery. Keep one owner for overlapping changes and use a worktree or PR when coordination needs it. Run the affected checks available in the environment and report what remains uncompiled or untested; broaden for affected boundaries, failures or unresolved risk. Use local audio comparisons for relevant recognition-quality changes rather than every layout edit. Installation/release follows the requested delivery boundary, with capture paused and work idle; preserve transcript selection, history and preferences. Unsupported databases are refused intact.
