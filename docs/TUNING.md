# Tune together

Balanced now uses a 1.5-second paragraph pause and a 1.2-second minimum speaker turn, keeping confidence at 0.65. Existing saved settings are preserved; choose Balanced to try the new values.

Dictations now folds unfinished-sentence continuations just like session exports, including up to 100 ms of timestamp overlap. Raw SQLite rows and MCP recent/search results remain unchanged; use MCP session export for readable conversation context. Brief uncertainty under two seconds can retain the preceding speaker during new capture; sustained uncertainty remains unattributed. This is a continuity heuristic, not verified speaker identity.

Open **General → Speakers & paragraphs** in the native app. Each setting's (i) explains it. Start with Balanced, or use Steadier speakers when brief hesitations cause extra speaker turns.

| Control | Effect | Tradeoff |
| --- | --- | --- |
| Speaker confidence | Requires a stronger speaker score | Higher values can leave more speech unknown |
| Minimum speaker turn | Requires sustained evidence before changing the current speaker | Short real replies can stay with the preceding speaker |
| (built in) | A reply of 0.3 s or more whose voice the diarizer is sure about (0.85 or higher, nobody else above the confidence setting) switches speaker regardless of the minimum turn | A quiet or mumbled short reply still merges |
| Paragraph pause | Groups nearby words and same-speaker rows | Longer values create fewer, longer rows; live recognition still submits short chunks |
| Hide filler-only rows | Hides isolated um/uh/hmm rows in Dictations | Original text remains in SQLite and CLI/MCP; fillers within sentences remain visible |

Speaker settings apply to new audio and to any session you regroup. Dictations presentation changes immediately for paragraph grouping and filler visibility. This does not rerun old audio: recordings are not retained unless you [keep them for tuning](#keep-session-audio-for-tuning). Source words are not rewritten or deleted. Settings persist and are reported by `jot status` / MCP status.

## Regroup a saved session

Jot keeps each ambient row's words with their timings and speaker probabilities. **Regroup** in Sessions runs the current speaker settings over those words and relabels the session's rows; a row whose speaker changes inside it splits there. Rows keep their cleaned text, and speaker names, the title, and capture events stay. Right after a session ends, Regroup waits for its last phrase to be cleaned before it changes any row. A session recorded before words were kept cannot be regrouped, and a session that is still recording must be stopped first.

## Compare settings with jot lab

`jot lab` runs a recording through the real pipeline once per settings variant and compares the results. That covers capture chunking, recognition, live speakers, cleanup and the speaker pass. It runs in its own process with its own settings and a temporary store, so Jot keeps listening and history and preferences are untouched.

```
jot lab debate.wav --variants variants.json --out ~/Documents/jot-lab/debate-1 --captions debate.srt
```

`variants.json` lists named variants. Each one changes settings from Jot's current values, using the keys `jot settings` lists:

```json
[
  {"name": "current", "settings": {}},
  {"name": "steadier speakers", "settings": {"minimumSpeakerTurn": 2.0, "paragraphPause": 2.0}},
  {"name": "no cleanup", "settings": {"cleanUpTranscriptions": false}}
]
```

- Grouping settings (`speakerConfidence`, `minimumSpeakerTurn`, `paragraphPause`) reuse one recognition run. That run records under your current grouping, and each variant then regroups the stored words, the same way Regroup does in Sessions.
- Capture, recognition and cleanup settings each need their own run. Cleanup gets its own run too, so phrases are assembled exactly as they are live. Settings that don't change transcription are refused.
- The speaker pass runs once per recording.
- `--captions` takes SubRip (`.srt`) or WebVTT (`.vtt`). Each variant gets a word error rate for its recognized words and for its cleaned text.
- When the captions name speakers with voice tags (`<v Kim>`), each variant also gets **speaker words right**, for its live speakers and for the speaker pass: the share of recognized words whose speaker matches the captions. Each speaker id is paired with at most one caption voice, the pairing that gets the most words right, so a voice split across two ids counts once. Words in a row with no speaker count as wrong, even where Sessions shows that row under the speaker before it. Words between cues, or in a cue without a voice tag, aren't scored.

The output folder must be new and outside any git repository: the recording's transcript is private. It holds two files:
- `variants.json`: each variant's stored rows (times, live speaker, pass speaker, raw and cleaned text, cleanup outcome), its paragraphs as Sessions shows them, its timings and its score.
- `report.html`: the variants side by side.

Limits:
- The lab feeds audio as fast as recognition and cleanup keep up, so it never shows the cleanup skips a busy Mac can produce live.
- It shares the Neural Engine and the on-device cleanup model with Jot. While a lab runs, live recognition can fall behind and live phrases can go uncleaned.
- YouTube's auto-generated captions repeat each line in the next cue, and the lab hasn't been checked against one yet. Use uploaded captions or a hand-made SRT.

A row with no cleaned text was left alone by cleanup. That covers cleanup off or failing, and also cleanup returning the words unchanged, which Jot doesn't save. The run's phrase outcomes in the report tell these apart.

Apply the variant you choose with `jot settings import variants.json "steadier speakers"`. It sets each of that variant's settings on the running app, as `jot settings set` would.

## Score a fixed set

`jot lab --set` runs every recording of a set and writes the scores side by side, so a recognition, speaker or cleanup change can be compared against `main` on the same audio. A set is a folder with `set.json` beside the audio and captions:

```json
{"name": "synthetic", "items": [
  {"name": "script-clean", "audio": "script-clean.wav", "captions": "script.vtt"},
  {"name": "conversation", "audio": "conversation.wav", "captions": "conversation.vtt"}
]}
```

The folder stays outside any git checkout: real recordings are private, and even the synthetic set is regenerated rather than committed. `scripts/make-lab-set.py <folder>` makes the synthetic set with macOS `say` (nothing plays aloud): the #215 script in four conditions (clean, −21 dB, with reverb, and in a room with a hum and pink noise) and a seeded four-voice conversation with WebVTT voice tags, ten minutes by default (`--minutes 30` for the #218 length). The same seed on the same Mac gives the same files. Add your own kept sessions ([below](#keep-session-audio-for-tuning)) with hand-made captions as further items.

```
python3 scripts/make-lab-set.py ~/Documents/jot-lab/sets/synthetic
jot lab --set ~/Documents/jot-lab/sets/synthetic --out ~/Documents/jot-lab/runs/synthetic-1
```

Each item gets its own folder under the output with the usual `variants.json` and `report.html`, which hold the transcripts and stay private. `set-scores.json` and `set-report.md` hold numbers only: word error rate raw and cleaned with substitutions, deletions and insertions, speaker words right live and after the pass, rows and paragraphs, and CPU seconds per minute of audio for the recognition run and the speaker pass together (Neural Engine time is not counted). Those two files can go into a PR. `--variants` scores more than the current settings.

`scripts/compare-lab-scores.py baseline/set-scores.json candidate/set-scores.json` prints the two side by side and exits 1 when the candidate's word error rate rose by more than 1 point, speaker words right fell by more than 2 points, or CPU per audio minute rose by more than 30% (`--max-wer-rise`, `--max-speaker-drop`, `--max-cpu-rise`). `scripts/lab-accuracy-check.py --set <folder> --baseline-ref origin/main` does the whole comparison: it builds `jot-lab` at the baseline commit in `work/lab-baseline` once per commit and set (scores cached in `work/lab-baselines/`), builds and scores this checkout, and writes `work/lab-accuracy/<head>/accuracy-report.md`. `local-pr-check` runs it as the `accuracy` gate for diffs that touch recognition, speakers, cleanup or the lab with the set `JOT_LAB_SET` or `--lab-set` names, or else the synthetic set above if you have made it; without a set the gate is unavailable and the verdict stays incomplete, because a build and tests passing said nothing when #215 dropped words. Both sides read the app's current settings as the lab always does, so run them on one Mac. Cleanup is the exception: the check passes `--on-device`, so it uses Apple's model even when Settings → Providers sends cleanup elsewhere, and never waits on a Keychain prompt. If the baseline commit is from before `--on-device`, both sides are scored without cleanup. A baseline commit from before `jot lab --set` cannot score a set: the check then scores this checkout alone, reports `NO BASELINE`, and exits 3, which `local-pr-check` shows as the gate being unavailable rather than failed.

## Trace a recognition boundary

When words are dropped or doubled where one recognition window hands over to the next, first check the commit window's bookkeeping. This test steps two overlapping decodes of fixed dummy words through `RecognitionCommitWindow` and prints the committed words and the pending tail at each boundary. It uses no microphone, audio or transcripts, and writes nothing to disk.

```sh
swift test --filter RecognitionCommitWindowTests/testOverlappingDecodesTraceCommittedWordsAndPendingTail 2>&1 | grep -E 'commit-window|error:|Executed 1 test'
```

Expected checkpoint (times are on the session clock):

```
[commit-window] step 1 commit [0.00, 1.00) decoded: alpha@0.20 bravo@0.60 charlie@1.20 delta@2.20
[commit-window] step 1 committed: alpha@0.20 bravo@0.60 | pending tail: charlie@1.20 delta@2.20
[commit-window] step 2 commit [1.00, 4.00) decoded: bravo@0.85 delta@2.25 echo@3.20 foxtrot@4.20
[commit-window] step 2 committed: charlie@1.20 delta@2.25 echo@3.20 | pending tail: foxtrot@4.20
[commit-window] transcript: alpha bravo charlie delta echo | pending tail: foxtrot
```

The second decode re-hears `bravo` moved across the cursor and misses `charlie`, which only the first decode's pending tail heard. The test stops at the first wrong step and its `error:` line names it: an extra `bravo` in step 2 means the seam dedupe failed, and a missing `charlie` means the held tail was not recovered.

A passing trace proves only the window's arithmetic on the timings it is given. Whether Parakeet returns timings like these, whether capture hands the window contiguous offsets (a gap or session change resets it), and what cleanup and insertion do afterwards still need the real recognizer: a `jot lab --set` comparison on the synthetic set ([above](#score-a-fixed-set)), or a live check with the microphone.

## Keep session audio for tuning

Jot deletes a session's audio once the speaker pass has read it. To keep real sessions for `jot lab`, run `jot settings set keepTuningAudio true`. Each session whose audio reaches the speaker pass then leaves an encrypted 16 kHz mono 16-bit recording, about 115 MB an hour, at `~/Library/Application Support/Jot/tuning-audio/<session-id>.jotaudio`, encrypted with a key derived from your keychain History key. While Jot.app is running, `jot lab <session-id>.jotaudio …` decrypts it automatically into a temporary folder that is wiped on exit or signal, and `jot tuning export <session-id|file.jotaudio> <out.wav>` writes a `0600` WAV outside any git repository without overwriting existing files. Existing unencrypted `.wav` copies from earlier versions are encrypted in place on first launch. A session ended with the Pause button, or recorded with **Keep audio for speaker pass** off, keeps nothing. At launch and whenever a new file is added, kept files more than 30 days old are deleted, and then the oldest go while the rest total more than 10 GB, about 87 hours of audio. Deleting a session deletes its kept file too. `jot settings reset keepTuningAudio` stops keeping new files and deletes nothing, so the kept ones age out. `jot status` reports the count, total bytes, oldest date and both limits under `tuningAudio`. This is private audio of everything Jot heard, kept only on this Mac and never uploaded. It is off by default, and an update never turns it on.

## A short comparison

1. Choose 30–60 seconds with a clear speaker change and a hesitation. Keep microphone position, playback volume, and source fixed.
2. Enable the player's English captions and note its playback time. Resume Jot for that passage, then Pause to stop listening and finish saving it.
3. Separately judge missed/wrong words, unnecessary speaker changes, and annoying paragraph breaks. Do not count every caption omission of a filler as an ASR mistake.
4. Change one control and replay the same passage. If genuine short replies merge into the preceding speaker, lower Minimum speaker turn. If rows are merely too short, increase Paragraph pause.
5. Pause the service when done. Unload Models in the menu frees the models' memory if you need it back. No automatic tuning or reference-text injection is performed.

## Heretic reference

For the 2024 A24 film:

- [Official A24 screenplay](https://a24awards.com/assets/Heretic-screenplay.pdf). The dialogue observed near the user's roughly 27-minute checkpoint matches script page 19 (PDF page 20). This is a content match, not exact timecode alignment. The screenplay is a draft reference and may differ from the finished film.
- [Correct Apple TV listing](https://tv.apple.com/us/movie/heretic/umc.cmc.4w5pkhqxkzn3nclhayej0fxvh) identifies A24, 2024, and English CC. The playback service was not specified, so no specific caption track was downloaded or synchronized.

Use actual playback captions for wording/timing and human judgment for speaker continuity. No movie text/audio is stored in this repository and no accuracy score has been fabricated from the reference.
