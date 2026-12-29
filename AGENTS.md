# Jot agreements

Jot is a personal Mac app, and Monroe is its only user. Merge authorized fixes and features once a Mac run of `scripts/local-pr-check.py` passes at the PR's current head, docs and tooling included. Monroe's end-to-end use when he updates is the acceptance test.

## Delivery

- Choose the smallest checks that expose a failure in the changed behavior. Use focused tests and the affected build, with representative UI interaction when relevant; broaden for affected integration boundaries, failures or unresolved risk. Keep tests for history, privacy, field insertion and audio loss. When touching an area, prune superseded code, fixtures, tests and instructions after checking current consumers; retain compatibility for an identified consumer or migration.
- `scripts/build-install.py` cleans Xcode intermediates automatically in linked worktrees and exports only the verified app under `build/products`; `--disposable-build` requests the same behavior in the ordinary checkout. The ordinary checkout otherwise retains its one development cache. Generated app exports can be replaced during prototype iteration, including through configured build-output directory symlinks.
- Keep commits small and recoverable. Use a PR or isolated worktree when coordination or repository rules need it. GitHub Actions stays manual-only, except the analytics Worker deploy below; merge authorized work without waiting on GitHub runners, manual device validation or a mandatory reviewer. Leave a short test-when-you-sit-down list in the issue or PR and say plainly which relevant checks could not run. A portable pass does not prove native behavior.
- `python3 scripts/local-pr-check.py <PR>` selects checks from the diff, and its pass at the PR's head is the merge gate. Only a Mac run with `--post` counts, and a cloud session never posts it. The pass shows as the `jot/local-pr-check` status or the posted report naming the head SHA; a pass on an older head does not count, and the Mac's regenerated `Jot.xcodeproj` commit moves the head. `--filter TEST` runs only those Swift tests; `--all` requests every gate and the full suite. For cloud work or the optional `--publish-status` mode, read [docs/CLOUD-WORK.md](docs/CLOUD-WORK.md). Manual attestations are evidence, not merge requirements.
- Merging a change under `services/analytics/` to `main` deploys the live analytics Worker (`deploy-analytics-worker.yml`). Agents may merge one once its checks pass, then confirm that the deploy run succeeded and the Worker answers (a GET to `/v1/usage` returns 405).
- When installation or release is requested, deliver the checked Release product and verify it using [docs/RELEASING.md](docs/RELEASING.md). A release needs the [real-app insertion matrix](docs/INSERTION-MATRIX.md) to pass on that commit; it is the delivery check the synthetic gates cannot give. Batch delivery rather than rebuilding each intermediate change. The installer needs Jot paused and idle; ask only if replacing the running app would interrupt capture. Tooling/documentation changes need no app installation.
- Fix forward. When `main` fails to build or the installed app misbehaves, fixing that comes before new work. A small revert is acceptable when the fix is not obvious.
- For recognition, speaker or cleanup changes, run the lab set comparison against `main` (`local-pr-check`'s `accuracy` gate, or `scripts/lab-accuracy-check.py`; see [docs/TUNING.md](docs/TUNING.md#score-a-fixed-set)); the synthetic recovery check does not prove accuracy. Keep private audio local: a set folder and the lab's transcripts never enter the repository, only `set-scores.json`.
- For a CPU problem, export `jot diagnostics` before relaunching Jot. Its buffer clears on quit.

In a cloud session, read [docs/CLOUD-WORK.md](docs/CLOUD-WORK.md) first. Linux cannot build the Swift package, and installing Swift does not change that.

These gates do not relax:

- Preserve active capture, transcript selection and local history. Never delete or reset Jot's Application Support folder or preferences to make a task easier, and do not start or stop capture unless the task is about capture.
- Private transcripts, captured audio and signing credentials stay on the Mac.
- Run a trusted checker and review PR-controlled scripts/tests before executing them with local credentials. The published status is validation evidence, not a sandbox or proof that GitHub requires it. Repository rules and credential setup are separate decisions; do not change them as part of a code fix.
- Public distribution follows [docs/RELEASING.md](docs/RELEASING.md). It is separate from the installed development app.

## Rules agents miss

- Make project changes in `project.yml`, never in `Jot.xcodeproj`. The Mac run commits the regenerated project to the PR branch, so pull before pushing again and never force-push.
- In the Xcode build, warnings are errors (`project.yml`). `swift test` does not catch them, so an unused value or a concurrency warning fails the Mac's app build.
- A new socket method is a `LocalMethod` case, handled in `Sources/JotService/SpeechServiceIPC.swift` and listed in `LocalDispatchTests` in declaration order. Add it to `isLongRunning` (and that test's list) when it can take over the 30 s default timeout.
- `jot status` keys are pinned by `StatusReport`. Add an always-present key to `keys` (and the count in `StatusReportTests`) or a conditional one to `optionalKeys`, and fill it in `SpeechServiceIPC.swift`. Never drop a key; rename one only by keeping the old name in `StatusReport.aliases` and still reporting it.
- A new usage counter is a `UsageCounter` case, an entry in its hand-written `allCases`, and a name in `services/analytics/src/counters.js` in the same order; `UsageCounterTests` compares the two lists and pins the total. The live Worker drops names it does not list, and merging the change deploys it.
- A change users will notice adds a paragraph to `docs/release-notes/next.md` (create it if it is missing). On a merge conflict there, keep every paragraph.

## Design

Prefer lifecycle events, observers and hooks over recurring state polling. Every repeating task, timer, observer and resource lease needs an owner, active-state gating and teardown; retain clock-based sampling or bounded operation waits only for a concrete requirement. Verify hidden/paused behavior and cancellation when changing resource ownership.

Use the Mac's accent color and native Liquid Glass where available. Keep a material fallback for macOS 14–25.

Take radii, accent tints, card padding and display type from `JotTheme` (`Sources/JotService/JotTheme.swift`), read the accent from `\.jotAccent`, and reuse the shared surfaces in `GlassStyles.swift` (`JotCard`, `GroupSurface`, `WellSurface`, `AccentFill`) instead of adding literals or private card types.

Jot uses no DevFeedback overlay, commands, or view tags. Keep performance investigation in local reports and CLI diagnostics, outside the product UI, unless Monroe asks for a UI change.

Before sharing an app with another Mac, run `./scripts/build-install.py --configuration Release --build-only`. Its checks must pass against the actual product. A signed local build is separate from notarization and Gatekeeper distribution proof.
