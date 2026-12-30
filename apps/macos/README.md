# WinShot X for macOS

WinShot X is a free, MIT-licensed screen capture app by Kal Voe. This build uses
native macOS frameworks and requires macOS 15 or later. It stores its settings,
capture history, and recording sources in `~/Library/Application Support/WinShotX`.

## Build and verify

Quit WinShot X, then run these commands from this directory.

```sh
cargo build --locked --manifest-path ../../Cargo.toml --release -p winshot-ffi
swift test
scripts/build-app.sh --install
open "/Applications/WinShot X.app"
```

The installer replaces the signed app in `/Applications` and removes the build
copy from `dist` so macOS lists one copy in Open With. For packaging only,
`scripts/build-app.sh` leaves a signed bundle in `dist/WinShot X.app`.

To build and verify the drag-to-Applications disk image, run the following command.

```sh
scripts/build-dmg.sh
```

The command writes `dist/WinShot-X-macOS-arm64.dmg` and its `.sha256` file. Local
builds require a valid code-signing certificate. They prefer Apple Development,
then Developer ID Application, then a trusted keychain identity named
`WinShot X Local Code Signing`. Set `WINSHOT_SIGN_IDENTITY` to choose a
specific identity. Automatic signing checks the existing app in Applications
and dist before replacing the build.
To prepare a public build, set `DEVELOPER_ID_APP` to
your Developer ID Application identity and `NOTARY_PROFILE` to an existing
`notarytool` keychain profile. The build signs the app and disk image, then
submits and staples the disk image when a profile is supplied.

The macOS release workflow builds on Apple silicon and publishes assets on
`macos-vX.Y.Z` tags after it verifies the stapled ticket. Its signing secrets
are `DEVELOPER_ID_APP`, `MACOS_CERTIFICATE_P12_BASE64`, `MACOS_CERTIFICATE_PASSWORD`,
`MACOS_NOTARY_KEY_ID`, `MACOS_NOTARY_ISSUER`, and `MACOS_NOTARY_KEY_BASE64`.
CI generates the release cask from `homebrew/winshot-x.rb` with the tagged version
and the final DMG digest. The checked-in digest identifies the local candidate
build. CI runs the Swift suite without the physical hardware encoder test. Run
the full suite and the benchmark on an Apple silicon Mac before release.
See [Publish WinShot X for macOS](RELEASE-MACOS.md) for the release and appcast steps.

Render eight native demo windows offscreen in dark and light appearance:

```sh
"dist/WinShot X.app/Contents/MacOS/WinShotX" --visual-proof /path/to/screenshots
```

Run the benchmark on the bundled release:

```sh
scripts/bench-macos.py --output /path/to/results.json
```

The benchmark starts fresh processes, leaves the system file cache in place, and
reports the first launch, the median, and the time spent registering shortcuts.
It samples physical memory using `footprint` and records CPU time and wakeups
over two 60-second idle windows. The OCR test checks all 12 lines on 20 warm runs.
The hardware test measures encoder throughput using generated 4K frames with
60 FPS timestamps. Pass `--editor-fixture` to time the same v1 project across
builds. The editor probe measures the canvas draw and on-screen window on first
use, on a second open in the same process, and on a cold Launch Services open.
The benchmark samples Shottr and CleanShot X during the same idle windows when
they are already running.

To exercise scrolling and recording on a live desktop, give the test runner
Screen Recording and Accessibility access. The tests open temporary windows,
move the pointer into a scroll view, post wheel events, and decode the saved files.
Leave the pointer alone until the test restores its position.

```sh
WINSHOT_TEST_OWN_WINDOW=1 WINSHOT_TEST_LIVE_SCROLL=1 swift test --filter CaptureSessionTests
```

Set `WINSHOT_TEST_MICROPHONE=1` as well to include an already authorized microphone
in the temporary MP4. The tests use separate settings and delete their captures
during teardown.

Run `scripts/verify-release.sh` from the desktop session to test the installed
bundle and DMG. Quit WinShot X first. The runner uses a temporary profile for
settings and capture history. The runner needs Accessibility and Screen Recording
access, and macOS must allow the installed app to record the screen.

For idle measurements on the installed bundle, run
`scripts/bench-macos.py --app "/Applications/WinShot X.app" --idle-only --output dist/idle-release.json`.

## When Screen Recording is on but capture is blocked

Capture Window uses WinShot X’s selector. macOS must grant Screen Recording
access for window and display captures.

macOS can keep an entry for an older signature, especially after an ad hoc
build. Save your work and quit WinShot X. Under System Settings → Privacy &
Security → Screen & System Audio Recording, remove only the old WinShot X
entry with −. Click +, press ⇧⌘G, and enter the exact path shown in the
WinShot X alert. Allow access and reopen that copy. Keep using the same
signing identity for updates. Changing a shortcut does not change access.

## Capture and edit

Open the menu bar icon or use a default Control+Shift+number shortcut. Region
capture draws from a frozen display image. Click a highlighted window to use
its bounds, scroll to widen or narrow to a parent or child element, and press
Space to switch between area and window. Shift while dragging keeps a square;
Shift-click combines several windows or elements. A snaps the edges to nearby
content, C copies the color under the frame or pointer (Command-Shift-C for
CMYK), and Option toggles the loupe. Return captures and Escape cancels.

Measure reads the distance between edges as you move. The scroll wheel sets how
sensitive it is, H and V hold a width or height, Shift-H and Shift-V place
guides, Option-click two points checks contrast, and Return captures. Escape
clears the marks first, then leaves.

Scrolling capture waits for **Start**. Pause, pick a speed, or press Return to
finish; a manual capture left for ten minutes, or paused for an hour, finishes
and keeps the result.

Before a recording starts, drag or resize its outlined region on screen. The
outline stays up while recording, and Restart and Discard ask first.

A video export is saved beside the original (or in the chosen folder) under a
new name. Choose **Save as…** to pick the file, including one to replace.

Select an arrow to drag its bend handle. Click each point of a polygon or
polyline, then press Return or double-click to finish. Shift-click to add to the
selection. Drag right for marks fully inside the marquee or left for any mark
it crosses. Hold Space to pan. Shift-S toggles edge snapping. Use Text Select
and Command-C to copy the selected Vision text. Option-V activates Lasso
Select. Start to the right to enclose marks, or to the left to catch marks
the loop crosses. Command-/ opens the shortcut list and lets you change
tool keys. Choose **Counter Series** in the editor's Actions menu to start,
continue, or delete a series and set its numbering format and first index.

The macOS app accepts the repository's `winshot://` capture commands. For example:

```sh
open 'winshot://capture-area?then=copy,edit'
```

Use **Save Project** to keep the source, layers, and annotations editable in a
v1 `.winshot` file. **Export Image** saves PNG, JPG or lossless WebP. It flattens the visible canvas and keeps the
appearance of editable blur and pixelation. Choose **Irreversible Sanitized
Export** to replace opaque, blur, and pixelate regions with black and save only
the flattened PNG with no metadata or editable layers. The **Before/After GIF**
uses aligned frames and covers marked redactions in both frames.

Crop keeps an adjustable box until you press Return or **Apply crop**. Escape or
**Don't crop** drops it. Right-click a mark for cut, copy, paste, lock, order and
group commands. Text boxes take several lines; Command-Return finishes them.

While the pointer rests on a Quick Access card, Command-C copies and Command-E
opens Annotate without clicking it. Once the card is clicked, C, S, E, P, O, B,
Command-S and Command-W work too. Middle-click closes a pinned capture. In History, Space opens and closes
the preview, the arrow keys step through it, Delete removes the selection, and
captures can be dragged out to other apps.

Recording options are opt-in for audio, camera, and keyboard shortcuts. **Silence
notifications while recording** keeps banners out of a full-screen video; they
still appear on screen. The
keyboard overlay shows modified shortcuts while recording; the first such
recording adds WinShot X to Input Monitoring. Camera and microphone
access use their macOS prompts. Screen capture, auto-scroll, and the shortcut
overlay depend on the relevant Privacy & Security grants. A GIF recording opens
the GIF editor from the captured video. In the repeat field, zero loops forever
and a negative value plays once.

The signed release builds and links the shared Rust archive from the repository.
The feature library checks ABI version 1 when it loads. The Rust core handles
v1 project I/O, revision cloud geometry, redaction effects, scrolling, color
conversion, QR decode, lossless WebP, and GIF timing. The editor can also read older v1 files with gaps in embedded image IDs.

## Current limits

A region is confined to one display. Fullscreen capture combines the displays.
The editor supports the v1 ZIP and preserves
unrecognized per-mark fields on save. Some Windows styles and editor commands
still differ. The video trimmer exports a new MP4. System audio and
microphone are separate capture tracks. Interrupted recording recovery and
full Windows settings parity are pending.
