# Cliff Capture

A menu bar screen recorder (no Dock icon) built on ScreenCaptureKit and AVAssetWriter. It replaces BetterCapture for two reasons:

- **Hide the cursor.** Turn off **Show cursor**; the setting is remembered.
- **Its own UI never appears in recordings.** The display filter excludes this whole app, so its menu panel, dialogs, area frame and countdown are left out, including windows opened mid-recording. You can also start and stop with nothing on screen: a hotkey, a URL, or the `cliffcap` command.

macOS draws menu bar icons itself (they are not the app's windows), so excluding the app cannot hide its icon. The icon stays in the menu bar while recording, so you can stop from its panel. If it would show up in a display recording, turn on **Hide Menu Bar Icon While Recording** (Settings → General, off by default): the icon then leaves the menu bar from just before the first frame until the recording is saved, and you stop with the hotkey, URL or `cliffcap stop`. The purple recording indicator is also drawn by macOS; **Hide menu bar** keeps it out.

## Install

Download the latest `Cliff-Capture-…-mac-arm64.zip` from [Releases](../../releases/latest), unzip it, and move **Cliff Capture.app** to your Applications folder. It needs a Mac with Apple silicon and macOS 15 or later, and it is signed and notarized, so it opens without warnings.

Cliff Capture checks for a new version when it opens and every six hours. When one is out it asks first, then downloads it, replaces itself and reopens. **Check for Updates…** in the menu bar menu checks right away.

## Start and stop

| Way | How |
| --- | --- |
| Hotkey | ⌥⌘R by default; change it in Settings → Shortcuts (click it, press the new keys; Delete turns it off). |
| Menu bar | Click the icon, then **Record**, **Stop** or **Pause** (the icon is hidden while recording unless you turn that off). |
| URL | `open -g cliffcapture://toggle` (works from Raycast and Shortcuts) |
| Terminal | `cliffcap record`, `cliffcap stop` (prints the saved file), `cliffcap status` |

Commands, as URLs or `cliffcap` arguments:

| Command | Does |
| --- | --- |
| `toggle` | Start or stop. |
| `toggle-copy` | Same, and copies the file to the clipboard when it's saved. |
| `start` / `record`, `stop` | Start; stop and save. |
| `pause`, `resume`, `toggle-pause` | Pause or resume. |
| `select-area` | Drag out an area and switch to area capture. |
| `trim-last` | Open the last recording in the trim window. |
| `show-menu` | Open or close the menu panel, even while the icon is hidden. |
| `open-settings` | Open the Settings window. |
| `open-recordings` | Open the save folder. |
| `status`, `settings` | (`cliffcap` only) Print the state, or every saved preference. |

`cliffcap` opens the app if it isn't running. `build.py --install` links it into `~/.local/bin`.

## Options

The menu panel is styled like BetterCapture's but kept short: Start Recording, what to record (the chevron switches between display, window, app and area), a preview, then **Show Cursor**, **Capture System Audio** and **Capture Microphone**. The preview is a still of exactly what will be recorded, with the same things left out; press play for a live view, which stops when the panel closes. Everything else is under **Settings...**, a window with General, Video, Audio, Shortcuts and Command Line panes. Everything is saved as you change it, kept across quits and rebuilds, and locked while recording.

- **Record**:
  - **Display**: **Current Display** (whichever one the mouse is on when recording starts), or a specific display.
  - **Window**: the front window of the app you were last using, or windows you pick (click several in the list). One window is recorded cropped to it, and followed if it moves, together with its app's own windows on top of it, such as Ableton Live's Video window, plugin windows and menus; other apps' windows are left out. With **Capture Alpha Channel** on, it's recorded on its own instead, so its corners stay see-through. Several windows record their display with only those windows shown, over the wallpaper, Dock and menu bar unless you've hidden them.
  - **App**: all windows of the front app, or one you pick, on the display showing its front window.
  - **Area**: drag out a rectangle. A dashed red frame shows outside the area while recording; it's never recorded. Turn off **Ask for Area Each Time** to reuse the last area, for example from the hotkey.
- **Show Cursor**, **Show Wallpaper**, **Show Menu Bar**, **Show Dock** (Settings → Video), **Hide Menu Bar Icon While Recording** (Settings → General), and **Highlight Clicks**: draws a fading ring where you click, in the recording only, not on screen. It works with the cursor hidden too. SDR only.
- **System audio**, **Microphone** (with device choice): separate tracks named "System Audio" and "Microphone". Cliff Capture's own sounds are not recorded. Window and app recordings still get all system audio, not just that app's. Audio tracks are padded with silence at the start, so they line up with the video in every player.
- **Frame Rate** 24, 30 or 60 fps. **Codec**: H.264 or HEVC (`.mp4`), ProRes 422 or 4444 (`.mov`).
  - **HDR Recording**: records HEVC Main 10 or ProRes with BT.2020 PQ.
  - **Capture Alpha Channel**: with HEVC or ProRes 4444 (`.mov`), keeps a recorded window's corners and shadow see-through.
  - H.264 recordings larger than 4096 × 2304 are scaled down to fit, the encoder's limit.
  - Frames only arrive when the screen changes; a still screen holds its last frame.
- **Countdown** (Settings → General): 3 or 5 seconds shown on the display being recorded; never in the recording. Press the hotkey again to cancel.
- **Trim After Recording** (Settings → General): opens each finished recording in a trim window. **Trim** replaces the file with the trimmed copy, without re-encoding. **Cancel** or closing the window keeps it as is. The notification, and the clipboard copy for `toggle-copy`, wait until you're done. **Trim Last Recording...** in the panel does the same for the last recording.
- **Output location** (Settings → General): default `~/Movies/Cliff Capture`. A notification appears when a recording is saved; click it to show the file in Finder.
- **Shortcut** (Settings → Shortcuts): the global hotkey.

Quitting while recording finishes and saves the file first. If you choose **Stop Sharing** from macOS's menu bar indicator, the recording is saved too.

## Permissions

On first launch, a window asks for Screen Recording permission and opens the right System Settings pane. The microphone prompt only appears the first time you record with the microphone on.

macOS ties the permission to the code signature. `build.py` signs with a stable certificate (`$CODESIGN_IDENTITY`, or the first Developer ID Application / Apple Development identity in the keychain), so rebuilds keep the permission. If no certificate is found, it signs ad hoc, prints a warning, and the permission resets on every build. `install.sh` keeps a valid signature instead of re-signing ad hoc.

## Build

Requires macOS 15+ and the Apple command-line tools. Run `bun run build` (or `python3 build.py`). Add `:install` / `--install` to copy the app to `~/Applications` and link `cliffcap`.

Source files:

- `main.swift`: app delegate, menu bar item and panel, URL handling, notifications.
- `Recorder.swift`: recording state machine (target, countdown, start, pause, stop, trim, copy, notify) and permissions.
- `Recording.swift`: ScreenCaptureKit streams and filters, AVAssetWriter, pause timing, click highlights, silence padding.
- `Overlays.swift`: area selector, area border, countdown, trim window.
- `Commands.swift`: URL and CLI commands, global hotkey.
- `MenuView.swift`: the menu panel and its rows, and the permission window (SwiftUI).
- `SettingsView.swift`: the Settings window and shortcut recorder.
- `Preview.swift`: the panel's still and live preview.
- `Settings.swift`: preferences, codecs, shortcuts, window list.
- `CLI.swift`: the `cliffcap` tool.
- `Icon.swift`: draws the app icon at build time.
