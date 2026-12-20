# WinShot X for macOS

WinShot X is a free, MIT-licensed screen capture app by Kal Voe. This build uses
native macOS frameworks and requires macOS 15 or later. It stores its settings,
capture history, and recording sources in `~/Library/Application Support/WinShotX`.

## Build and verify

From this directory, run:

```sh
swift test
scripts/build-app.sh --run
```

The signed app is in `dist/WinShot X.app`. The script signs the launcher and bundled libraries ad hoc by default.
Set `WINSHOT_SIGN_IDENTITY` to use an installed Apple Development identity.

Run the benchmark on the bundled release:

```sh
scripts/bench-macos.py --output /path/to/results.json
```

The benchmark starts fresh processes, leaves the system file cache in place, and
reports the first launch and the median separately. It samples physical memory
using `footprint` and measures CPU time over a 60-second idle window. The OCR and
4K60 tests use generated images and frames. Pass `--editor-fixture` to time the
same v1 project across builds. The editor timing ends when its window appears.
If Shottr is already running, the benchmark samples its footprint and CPU in the
same interval without interacting with it.

## Capture and edit

Open the menu bar icon or use a default Control+Shift+number shortcut. Region
capture draws from a frozen display image. Hold Shift when releasing a region to
adjust it in physical pixels with the arrow keys. Return captures it and Escape
cancels. In Measure, Return copies the width and height.

Select an arrow to drag its bend handle. Click each point of a polygon or
polyline, then press Return or double-click to finish. Shift-click to add to the
selection. Drag right for marks fully inside the marquee or left for any mark
it crosses. Hold Space to pan. Shift-S toggles edge snapping. Use Text Select
and Command-C to copy the selected Vision text.

The macOS app accepts the repository's `winshot://` capture commands. For example:

```sh
open 'winshot://capture-area?then=copy,edit'
```

Use **Save Project** to keep the source, layers, and annotations editable in a
v1 `.winshot` file. **Export PNG** flattens the visible canvas and keeps the
appearance of editable blur and pixelation. Choose **Irreversible Sanitized
Export** to replace opaque, blur, and pixelate regions with black and save only
the flattened PNG with no metadata or editable layers. The **Before/After GIF**
uses aligned frames and covers marked redactions in both frames.

Recording options are opt-in for audio, camera, and keyboard shortcuts. The
keyboard overlay shows modified shortcuts while recording. Camera and microphone
access use their macOS prompts. Screen capture, auto-scroll, and the shortcut
overlay depend on the relevant Privacy & Security grants. A GIF recording opens
the GIF editor from the captured video. In the repeat field, zero loops forever
and a negative value plays once.

The Swift scrolling stitcher is built in. To link a compatible Rust static
library, set `WINSHOT_FFI_ARCHIVE` to its absolute path. The optional overlap ABI
is declared in `Sources/WinShotCoreBridge/include/WinShotCoreBridge.h`. Compare
the ABI with the Rust core when it lands.

## First-build limits

A region is confined to one display. Fullscreen capture combines the displays.
The window picker uses a list. The editor supports the v1 ZIP and preserves
unrecognized per-mark fields on save. Some Windows styles and editor commands still differ, including lasso, custom
tool shortcuts and full counter series management. The video trimmer exports a new MP4. System audio and
microphone are separate capture tracks. Interrupted recording recovery and
full Windows settings parity are pending.
