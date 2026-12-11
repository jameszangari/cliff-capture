"""Build Cliff Capture.app: python3 build.py [--install]

--install quits the installed app if it is running, replaces it, reopens it, and links the
cliffcap command into ~/.local/bin.

Screen Recording permission is tied to the code signature. An ad-hoc signature changes on every
build, so macOS would forget the permission each time; the build signs with a stable certificate
instead: $CODESIGN_IDENTITY if set, otherwise the first Developer ID Application or Apple
Development identity in the keychain. Without one it falls back to ad hoc and says so.
"""
import argparse
import os
import plistlib
import re
import shutil
import subprocess
import time
from pathlib import Path


HERE = Path(__file__).resolve().parent
NAME = 'Cliff Capture'
BUNDLE_ID = 'local.jameszangari.CliffCapture'
EXECUTABLE = 'CliffCapture'
APP_SOURCES = ['main.swift', 'Settings.swift', 'Recording.swift', 'Recorder.swift', 'Commands.swift', 'MenuView.swift', 'Overlays.swift', 'Preview.swift', 'SettingsView.swift', 'Updater.swift']
TARGET = 'arm64-apple-macos15.0'
VERSION = (HERE / 'VERSION').read_text().strip()
# Updater.swift checks this repository's releases and installs only builds signed by this team.
UPDATES = {'UpdateRepository': 'jameszangari/cliff-capture', 'UpdateTeamID': 'WNZ8H4UHQE'}


def run(*arguments):
    return subprocess.check_output([str(argument) for argument in arguments], stderr=subprocess.STDOUT).decode()


def signing_identity() -> str:
    if os.environ.get('CODESIGN_IDENTITY'):
        return os.environ['CODESIGN_IDENTITY']
    identities = run('/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning')
    for kind in ['Developer ID Application', 'Apple Development']:
        match = re.search(rf'"({kind}: [^"]+)"', identities)
        if match:
            return match.group(1)
    print('warning: no signing certificate found; signing ad hoc, so Screen Recording permission resets on every build', flush=True)
    return '-'


def running(app: Path) -> bool:
    return subprocess.run(['/usr/bin/pgrep', '-f', str(app / f'Contents/MacOS/{EXECUTABLE}')], capture_output=True).returncode == 0


def quit_app(app: Path) -> bool:
    """Quits the installed app if it is running, so it can be replaced; returns whether it was."""
    if not running(app):
        return False
    subprocess.run(['/usr/bin/osascript', '-e', f'tell application id "{BUNDLE_ID}" to quit'], capture_output=True)
    for _ in range(100):
        if not running(app):
            return True
        time.sleep(0.2)
    raise RuntimeError(f'Quit {NAME} and run the install again')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--install', action='store_true', help='also copy the app into ~/Applications')
    arguments = parser.parse_args()
    build = HERE / 'build'
    build.mkdir(exist_ok=True)
    app = build / f'{NAME}.app'
    if app.exists():
        shutil.rmtree(app)
    resources = app / 'Contents/Resources'
    executable = app / 'Contents/MacOS'
    resources.mkdir(parents=True)
    executable.mkdir(parents=True)
    swiftc = ['/usr/bin/xcrun', 'swiftc', '-swift-version', '5', '-O', '-target', TARGET]
    run(*swiftc, *[HERE / source for source in APP_SOURCES], '-o', executable / EXECUTABLE)
    run(*swiftc, HERE / 'CLI.swift', '-o', executable / 'cliffcap')
    iconset = build / f'{EXECUTABLE}.iconset'
    iconset.mkdir(exist_ok=True)
    run('/usr/bin/xcrun', 'swiftc', '-framework', 'AppKit', HERE / 'Icon.swift', '-o', build / 'make-icon')
    run(build / 'make-icon', build / 'icon.png')
    for size in [16, 32, 128, 256, 512]:
        for retina in [False, True]:
            pixels = size * (2 if retina else 1)
            name = f'icon_{size}x{size}' + ('@2x' if retina else '') + '.png'
            run('/usr/bin/sips', '-z', pixels, pixels, build / 'icon.png', '--out', iconset / name)
    run('/usr/bin/iconutil', '-c', 'icns', iconset, '-o', resources / f'{EXECUTABLE}.icns')
    info = {
        'CFBundleName': NAME, 'CFBundleDisplayName': NAME, 'CFBundleIdentifier': BUNDLE_ID,
        'CFBundleVersion': VERSION, 'CFBundleShortVersionString': VERSION, 'CFBundleExecutable': EXECUTABLE,
        'CFBundlePackageType': 'APPL', 'CFBundleIconFile': EXECUTABLE, 'LSMinimumSystemVersion': '15.0',
        'LSUIElement': True, 'NSHighResolutionCapable': True, 'NSPrincipalClass': 'NSApplication',
        'CFBundleURLTypes': [{'CFBundleURLName': BUNDLE_ID, 'CFBundleURLSchemes': ['cliffcapture']}],
        'NSMicrophoneUsageDescription': 'Cliff Capture records your microphone into its own track when you turn it on.',
        'NSHumanReadableCopyright': 'Local screen recorder.',
        **UPDATES,
    }
    with (app / 'Contents/Info.plist').open('wb') as stream:
        plistlib.dump(info, stream)
    identity = signing_identity()
    # Nested code is signed before the bundle that contains it.
    run('/usr/bin/codesign', '--force', '--sign', identity, '--identifier', f'{BUNDLE_ID}.cli', executable / 'cliffcap')
    run('/usr/bin/codesign', '--force', '--sign', identity, app)
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
    print('Signed with:', identity, flush=True)
    # The repo keeps the latest build next to the source.
    committed = HERE / f'{NAME}.app'
    if committed.exists():
        shutil.rmtree(committed)
    run('/usr/bin/ditto', app, committed)
    print('Built:', committed, flush=True)
    if arguments.install:
        destination = Path.home() / f'Applications/{NAME}.app'
        destination.parent.mkdir(exist_ok=True)
        was_running = quit_app(destination)
        if destination.exists():
            existing_info = plistlib.loads((destination / 'Contents/Info.plist').read_bytes())
            if existing_info.get('CFBundleIdentifier') != BUNDLE_ID:
                raise RuntimeError('An unrelated app occupies the installation path')
            shutil.rmtree(destination)
        run('/usr/bin/ditto', app, destination)
        run('/usr/bin/codesign', '--verify', '--deep', '--strict', destination)
        print('Installed:', destination, flush=True)
        link = Path.home() / '.local/bin/cliffcap'
        link.parent.mkdir(parents=True, exist_ok=True)
        if link.is_symlink() or not link.exists():
            link.unlink(missing_ok=True)
            link.symlink_to(destination / 'Contents/MacOS/cliffcap')
            print('Linked:', link, flush=True)
        if was_running:
            run('/usr/bin/open', destination)
            print('Reopened', NAME, flush=True)


if __name__ == '__main__':
    main()
