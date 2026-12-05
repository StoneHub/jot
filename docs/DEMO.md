# Demo copy

The demo copy is the real app hearing a public-domain recording instead of the microphone, so its windows can be recorded with nothing private on screen. Recognition, speaker labels, cleanup, Live and Sessions all run as they do in the installed app.

## What keeps it apart from your Jot

- It is a copy of the Debug app with its own bundle identifier, `space.jot.app.demo`, so it has its own preferences.
- It runs with `CFFIXED_USER_HOME` set to `~/Documents/jot-demo/home`, so its history, socket and exports live there.
- Its history uses a fixed key. It never reads or writes the login keychain.
- `JOT_DEMO_AUDIO` is refused by any other copy of Jot, and by the demo copy under your real home (`DemoFixture.audio`). Release builds do not contain the demo code.
- The model cache is shared with the installed app through a link, so nothing is downloaded.

Dictation is off in the demo copy until you turn it on, so it does not tap the Fn key and the installed Jot can keep running. Quit the installed Jot before turning Dictation on in the demo copy.

## Run it

```
python3 scripts/demo-run.py prepare
python3 scripts/demo-run.py audio
python3 scripts/demo-run.py launch interview
python3 scripts/demo-run.py jot meeting start "Earnest, Act 1"
python3 scripts/demo-run.py jot label <session-id> speaker-1 "Lady Bracknell"
python3 scripts/demo-run.py jot meeting end
python3 scripts/demo-run.py jot pause
python3 scripts/demo-run.py quit
```

The recording starts from its beginning each time capture starts, and is followed by silence. `launch` takes any excerpt name from `EXCERPTS` in the script. Speaker numbers are assigned by the live speaker model, so check which voice got which number before naming them.

To start over, delete `~/Documents/jot-demo/home/Library/Application Support/Jot` and run `defaults delete space.jot.app.demo`, then `prepare` again.

## The recording

LibriVox's full-cast reading of Oscar Wilde's *The Importance of Being Earnest* (version 3). The play was published in 1895 and LibriVox dedicates its recordings to the public domain. The audio is downloaded from the Internet Archive into the demo folder and never enters this repository.

## When recording the screen

- Capture the demo window only, with Do Not Disturb on.
- Do not open the Microphone picker: it names this Mac's real default input.
- Do not open Settings → Privacy.
