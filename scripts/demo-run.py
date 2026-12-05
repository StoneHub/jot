#!/usr/bin/env python3
"""Run the demo copy of Jot: the real app hearing a public-domain recording instead of the microphone (docs/DEMO.md).

    python3 scripts/demo-run.py prepare            build, make the demo copy and its home folder
    python3 scripts/demo-run.py audio              download the recording and cut the excerpts
    python3 scripts/demo-run.py launch interview   open the demo copy hearing one excerpt
    python3 scripts/demo-run.py jot <arguments>    the jot command line, talking to the demo copy
    python3 scripts/demo-run.py quit

Everything lands in ~/Documents/jot-demo (or --folder), outside any git checkout. Nothing here reads or writes Jot's own
history, preferences or keychain item: the copy has its own bundle identifier, home folder and fixed history key.
"""
import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import urllib.request
import wave

sys.path.insert(0, str(Path(__file__).resolve().parent))
from signing import local_signing_configuration  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
DEMO_ID = 'space.jot.app.demo'
# LibriVox, The Importance of Being Earnest (version 3), Oscar Wilde, 1895. Text and recording are in the public domain.
RECORDING = 'https://archive.org/download/importanceofbeingearnest_1205_librivox/importanceofbeingearnest_{act}_wilde.mp3'
# name: (act, start second, seconds). Times are into the LibriVox file.
EXCERPTS = {
    'interview': (1, 1780, 170),        # Lady Bracknell questions Jack; two voices, few stage directions
    'cigarette-case': (1, 420, 150),    # Algernon and Jack
    'diary': (2, 1560, 150),            # Algernon proposes to Cecily
    'carelessness': (1, 1976, 11),      # one voice, one sentence, for a dictation hold
}
PREFERENCES = {
    'setupStatus': 'completed', 'modelsPrepared': True, 'servicePaused': True, 'checkForUpdates': False, 'shareUsage': False,
    'suggestionsEnabled': False, 'typoFixEnabled': False, 'keepAudioForSpeakerPass': False, 'declinedApplicationsInstall': True,
}


def run(*args, **kwargs):
    return subprocess.run([str(arg) for arg in args], check=True, **kwargs)


def environment(folder, audio=None):
    env = dict(os.environ, CFFIXED_USER_HOME=str(folder / 'home'))
    if audio:
        env['JOT_DEMO_AUDIO'] = str(audio)
    return env


def prepare(folder):
    run(sys.executable, ROOT / 'scripts/build-install.py', '--build-only', cwd=ROOT)
    app = folder / 'Jot.app'
    shutil.rmtree(app, ignore_errors=True)
    shutil.copytree(ROOT / 'build/products/Debug/Jot.app', app, symlinks=True)
    info = app / 'Contents/Info.plist'
    values = plistlib.loads(info.read_bytes())
    values['CFBundleIdentifier'] = DEMO_ID
    info.write_bytes(plistlib.dumps(values))
    entitlements = folder / 'entitlements.plist'
    entitlements.write_bytes(subprocess.check_output(['codesign', '-d', '--entitlements', '-', '--xml', str(app)], stderr=subprocess.DEVNULL))
    identity, _ = local_signing_configuration()
    run('codesign', '--force', '--sign', identity, '--entitlements', entitlements, app)
    # The models are shared, read as the installed app reads them; everything else under the home is the demo's own.
    support = folder / 'home/Library/Application Support'
    support.mkdir(parents=True, exist_ok=True)
    models = support / 'FluidAudio'
    if not models.exists():
        models.symlink_to(Path.home() / 'Library/Application Support/FluidAudio')
    for key, value in PREFERENCES.items():
        kind = ['-bool', 'true' if value else 'false'] if isinstance(value, bool) else ['-string', value]
        run('defaults', 'write', DEMO_ID, key, *kind)
    print(f'Demo copy: {app}')


def audio(folder):
    source = folder / 'source'
    source.mkdir(parents=True, exist_ok=True)
    for name, (act, start, seconds) in EXCERPTS.items():
        whole = source / f'earnest-act{act}.wav'
        if not whole.exists():
            mp3 = source / f'earnest-act{act}.mp3'
            if not mp3.exists():
                print(f'Downloading act {act}…', flush=True)
                urllib.request.urlretrieve(RECORDING.format(act=act), mp3)
            run('afconvert', '-f', 'WAVE', '-d', 'LEI16@16000', '-c', '1', mp3, whole)
        with wave.open(str(whole)) as reader:
            rate = reader.getframerate()
            reader.setpos(int(start * rate))
            frames = reader.readframes(int(seconds * rate))
        with wave.open(str(folder / f'{name}.wav'), 'w') as writer:
            writer.setnchannels(1)
            writer.setsampwidth(2)
            writer.setframerate(rate)
            writer.writeframes(frames)
        print(f'{name}.wav: {seconds} s from act {act} at {start} s')


def launch(folder, name):
    excerpt = folder / f'{name}.wav'
    if not excerpt.exists():
        raise SystemExit(f'No {excerpt}; run the audio step, or choose one of: {", ".join(EXCERPTS)}')
    log = (folder / 'demo.log').open('a')
    subprocess.Popen([str(folder / 'Jot.app/Contents/MacOS/Jot')], env=environment(folder, excerpt), stdout=log, stderr=log,
                     start_new_session=True)
    print(f'Launched the demo copy hearing {excerpt.name}; log: {folder / "demo.log"}')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--folder', type=Path, default=Path.home() / 'Documents/jot-demo')
    parser.add_argument('step', choices=('prepare', 'audio', 'launch', 'jot', 'quit'))
    parser.add_argument('rest', nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    folder = args.folder.expanduser().resolve()
    folder.mkdir(parents=True, exist_ok=True)
    inside = subprocess.run(['git', '-C', str(folder), 'rev-parse', '--is-inside-work-tree'], capture_output=True, text=True)
    if inside.stdout.strip() == 'true':
        raise SystemExit('Keep the demo folder outside any git checkout: it holds audio and a transcript history.')
    if args.step == 'prepare':
        prepare(folder)
    elif args.step == 'audio':
        audio(folder)
    elif args.step == 'launch':
        launch(folder, args.rest[0] if args.rest else 'interview')
    elif args.step == 'jot':
        raise SystemExit(subprocess.run([str(folder / 'Jot.app/Contents/Helpers/jot'), *args.rest], env=environment(folder)).returncode)
    else:
        subprocess.run(['pkill', '-f', str(folder / 'Jot.app/Contents/MacOS/Jot')])


if __name__ == '__main__':
    main()
