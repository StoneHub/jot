<p align="center">
  <img src="Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="96" alt="Jot app icon">
</p>

<h1 align="center">Jot</h1>
<p align="center"><strong>Hold Fn. Speak. Done.</strong><br>Local dictation and ambient transcription for your Mac.</p>
<p align="center">Apple Silicon · macOS 14+ · Free and open source · Prerelease</p>
<p align="center"><a href="https://github.com/StoneHub/jot/releases"><strong>Download</strong></a> · <a href="#download">Install steps</a> · <a href="docs/GUIDE.md">Guide</a></p>

Jot is dictation and transcription for your Mac. Hold **Fn** in any app, speak, let go, and Jot inserts your words where the cursor is. While listening is on, it also keeps a searchable transcript of what it hears, labels who spoke, and saves named meetings as Markdown. Speech recognition runs on your Mac through [FluidAudio](https://github.com/FluidInference/FluidAudio): no account and no cloud transcription.

![Jot's Live view following a named meeting, with two speakers labeled by name and the newest line shown large](docs/images/jot-live.png)

*Live following a named meeting, in Jot built from `main` on December 6, 2026; this Live layout is newer than Jot 0.3.8. The audio is LibriVox's public-domain reading of The Importance of Being Earnest, played to a [demo copy](docs/DEMO.md) of Jot in place of the microphone.*

## Download

Requires a Mac with **Apple silicon** and **macOS 14 or later**. The first model download needs internet.

1. Open [Releases](https://github.com/StoneHub/jot/releases) and download `Jot-<version>.zip` from the newest release, at the top of the list.
2. Unzip it, move **Jot.app** to **Applications**, and open it from there.
3. The first time, macOS says it cannot verify the developer. Open **System Settings → Privacy & Security** and choose **Open Anyway** once.

Or install with Homebrew:

```sh
brew tap stonehub/jot https://github.com/StoneHub/jot
brew install --cask stonehub/jot/jot
```

The cask checks Jot's signature and signing team, then clears the quarantine flag, so there is no **Open Anyway** step. See [Homebrew](docs/HOMEBREW.md).

**Jot is in prerelease.** Every release so far is a prerelease build, signed with a development certificate and not notarized by Apple. Until notarized releases ship, a build may not open on every Mac. The first supported public release is being prepared; see the [release checklist](docs/RELEASING.md). You can also [build Jot from source](#build-and-install).

Jot updates itself. Once a day it asks GitHub for its list of releases; when one is newer, a dot appears on **Models & updates**. Nothing downloads until you press **Update Jot**.

## First launch

**Setup** opens on the first launch. It downloads the speech models when you choose, asks for microphone access and for Accessibility (so Jot can type into other apps), and walks you through a first dictation. Apple Intelligence suggestions and cleanup are separate, optional choices at the end; Jot never turns Apple Intelligence on for you.

If Fn triggers a macOS shortcut, set the Fn/Globe action to **Do Nothing** in Keyboard settings.

## What Jot does

- **Dictate into any app.** Hold Fn, or your own shortcut, and speak. Release to insert the words without sending the message: Jot never presses Return and skips password fields. If an insertion cannot be verified, **Review saved dictation** keeps the text for you to copy.
- **Keep a transcript.** **Resume** listens and saves a searchable transcript on this Mac. **Pause** stops listening and keeps the models loaded, so Resume is immediate; there is no separate ambient switch. **Start meeting** names a session, and **End meeting** saves it as Markdown in `~/Documents/Jot Sessions`.
- **Know who spoke.** When a session ends, a speaker pass labels its rows by voice. Name a speaker once and Jot names that voice in later sessions. It keeps a small voice signature, never audio.
- **Suggestions on request.** Double-tap Fn to continue your text, rewrite a selection, or draft a reply in an empty chat box. Tab accepts it. Suggestions use Apple's on-device model on macOS 26, or a model you choose.
- **Fix typos.** Press **⌃⌥Space** in a text field to fix misspellings and keep your wording.
- **Your spellings.** Personal vocabulary makes dictation spell names and terms your way.
- **For agents.** A bundled `jot` command and MCP server let Claude Code and other agents search transcripts, follow a meeting live, or write session notes on request.
- **At home on the Mac.** A menu bar app with system accent colors, Liquid Glass on macOS 26, and material fallbacks on earlier versions.

Dictation, transcripts, speakers and vocabulary work on macOS 14 and 15 without Apple Intelligence. Suggestions, cleanup and Fix typos need [macOS 26 with Apple Intelligence](docs/GUIDE.md#without-apple-intelligence), or a [custom model](docs/GUIDE.md#custom-model-optional) you set up.

## Privacy

- **Audio stays on this Mac.** Speech is recognized locally, and session audio kept for the speaker pass is deleted when the pass finishes. You can turn that off.
- **Transcripts are stored on this Mac.** They live in a local database encrypted with SQLCipher, with the key in your login keychain.
- **Two requests of its own, both switchable.** The daily update check asks GitHub for the list of releases, with no ID or cookies. Anonymous usage counts, on by default, send daily counts with no text, audio or ID ([exactly what is sent](docs/ANALYTICS.md)). Turn either off in **General → Privacy**.
- **Other models only if you ask.** A custom model for cleanup, suggestions or notes receives text only for the uses you switch on.
- **Programs you run can read them.** Any program running as you can read transcripts through `jot` and the MCP server; `jot clients` lists which programs asked.

Details are in [Your data stays local](docs/GUIDE.md#your-data-stays-local).

## Guide

[The Jot guide](docs/GUIDE.md) covers the app in full:

- [Setup and controls](docs/GUIDE.md#setup-and-controls): listening, pausing, the dictation shortcut, saved dictations, microphones, meetings, sessions, cleanup, text insertion and updates
- [Without Apple Intelligence](docs/GUIDE.md#without-apple-intelligence) and [Custom model](docs/GUIDE.md#custom-model-optional)
- [Suggestions](docs/GUIDE.md#suggestions) and [Fix typos](docs/GUIDE.md#fix-typos)
- [Personal vocabulary](docs/GUIDE.md#personal-vocabulary), [tuning](docs/GUIDE.md#tune-it-to-the-conversation) and [People](docs/GUIDE.md#people)
- [Your data stays local](docs/GUIDE.md#your-data-stays-local) and [Microphones and updates](docs/GUIDE.md#microphones-and-updates)
- [CLI and MCP](docs/GUIDE.md#cli-and-mcp): every `jot` command, `jot listen`, and MCP client setup

## Android

The Android app lives in [jot-android](https://github.com/StoneHub/jot-android), a standalone repository and Android Studio project. Its current **Jot Model Lab** compares local NPU speech recognition and cleanup before cross-app integration. Clone that repository for Android development; see its [device requirements](https://github.com/StoneHub/jot-android#hardware-contract-and-current-limits) and [maintenance roadmap](https://github.com/StoneHub/jot-android/issues/1).

## Build and install

Jot is a SwiftUI app. Building it from source requires Xcode and an installed Apple Development or Developer ID Application signing identity. The installer prefers Monroe's development identity on his Mac; other contributors use their own installed identity or set `JOT_SIGN_IDENTITY` and `JOT_SIGN_TEAM`. The project pins FluidAudio to an exact revision. Jot calls Apple's on-device model through the system FoundationModels framework (`OnDeviceModel`) and keeps its transcript cleanup rules, validation, and deadline. If XcodeGen is installed, the script regenerates the project from `project.yml`.

```sh
swift test
./scripts/build-install.py
```

The installer builds, verifies signatures, installs to Applications, and checks the running executable. It refuses to replace the app during capture, inference, or model preparation. Set `JOT_SIGN_IDENTITY` and `JOT_SIGN_TEAM` to override signing defaults. Build logs and installation proof are in `build/`. Then open Jot from Applications.

See [architecture and limits](docs/ARCHITECTURE.md), [the plan](docs/PLAN.md), [contextual suggestions and Jot-managed Terminal integration](docs/CONTEXTUAL-SUGGESTIONS.md), and [local control surfaces and Vorssaint](docs/CONTROL-SURFACES.md). To build a Release app without changing your installed copy, use `./scripts/build-install.py --configuration Release --build-only`. Debug and Release builds contain no UI feedback tool. A signed local build is not a notarized download or proof of installation on another Mac.

For cloud development, see the [cloud work guide](docs/CLOUD-WORK.md). Jot's complete Swift build still requires Apple SDKs.

## License and credits

Jot is open source under the [MIT License](LICENSE), copyright 2026 Monroe Stone.

Speech recognition and speaker processing use [FluidAudio](https://github.com/FluidInference/FluidAudio), pinned to a reviewed revision and distributed under Apache License 2.0. Jot's app bundle includes `ThirdPartyNotices.txt` with the licenses and attribution for FluidAudio, its models, and its bundled dependencies.
