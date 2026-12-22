# Round 17 Windows desktop audit

The final full Dell XPS run passes 70 cases, fails one, and blocks one. Ten verified features raise the Windows total from 231 to 241 of 380 and complete Video Editing and GIF Editing at 9 of 9 each. The desktop harness uses real Windows input, synthetic fixtures, and isolated profiles under `apps/windows-native/out/`. The report links the captured screenshots and saved files. Shipped comparison images are unavailable in this checkout.

## Verified features

| Feature | Desktop evidence |
| --- | --- |
| VID-002 | The timeline shows five distinct fixture frames at 0.80, 2.40, 4.00, 5.60, and 7.20 seconds. The screenshots show the five labels at 900 and 700 px window widths. Clicking the center seeks to 4.000 seconds. |
| VID-005 | The selected H.264 exports decode at 384 × 216 and 24 fps with 192 frames. The high and compact quality settings produce 228,157 and 89,157 bit/s in this fixture. |
| VID-006 | The mono and stereo AAC exports decode with one and two channels at the selected 192 and 128 kbps settings. The silent export contains one video stream. |
| VID-008 | The save dialog accepts a new destination folder. Canceling a 4K export leaves the source and existing destination intact, with no partial output. |
| VID-009 | WinShot resolves the packaged default video handler and activates its file contract. Media Player reports the unique completed export in Now Playing and its seek position advances from 0.754 to 3.885. Explorer selects the exact file. Deleting it produces a missing-file message, and the editor recreates it. Windows cloaks the player frame on this Dell, so playback evidence comes from the live player controls. |
| GIF-009 | The export decodes six frames from a 16-frame source. Canceling the destination dialog and selecting the existing source preserve its bytes. |
| QAC-004 | Quick Access launches the image, GIF, and video editors. The edited image returns to its original card and the neighboring card keeps its pixels. Copying each edited media card returns its own completed export. |
| OCR-007 | Both QR fixtures return the same exact loopback link once in the clipboard result. The low-contrast code exercises adaptive decoding. Escape dismisses the link menu, and explicit activation produces the loopback HTTP request. |
| OCR-008 | Mouse input selects one word, Shift+Right extends the selection, and Ctrl+A selects both lines. Ctrl+C returns the exact text for all three selections. |
| CLR-002 | The live loupe shows the exact center and four neighboring colors. The screenshot shows the crosshair and matching swatch. Changing the source behind the picker changes the final clipboard sample. |

## Open checks

- OCR-001 and OCR-009. The full rerun copies `WINSHOT LOCAL TEXT` exactly from a dedicated single-line target and preserves the clipboard for a blank selection. The harness does not see the configured notification. Denied screen access and missing-language feedback still need live proof.
- CLR-001. Windows reports one display. The live result on that display passes. A second connected display is required for the cross-monitor check.
- QAC-015 and HIS-009. The documented Windows Share path still produces no visible Share sheet on 26H2 build 26300.10253. The other Quick Access menu commands complete. The independent Round 16 Win32 probe reproduces the shell behavior.

## Dell XPS 14 DA14260 measurements

Each row uses 20 new processes and measures time until the tray and hotkeys are ready. Idle and encode CPU use one core as the denominator. The encode includes finalization and produces 120 H.264 packets at 3840 × 2160 and 60 fps with AAC audio.

| Build | Round | EXE bytes | Launch median / p95 (ms) | Idle private / working set (bytes) | Idle CPU | Encode fps | Encode CPU | Dropped frames |
| --- | ---: | ---: | --- | --- | ---: | ---: | ---: | ---: |
| Standalone | 16 | 1,359,872 | 134.8892 / 151.5428 | 6,549,504 / 20,160,512 | 0% | 76.046 | 17.823% | 0 |
| Standalone | 17 | 1,383,424 | 213.1742 / 660.6832 | 6,557,696 / 20,160,512 | 0% | 58.546 | 20.583% | 0 |
| Rust-linked | 16 | 2,070,528 | 116.6264 / 128.6509 | 6,569,984 / 20,176,896 | 0% | 75.041 | 15.633% | 0 |
| Rust-linked | 17 | 2,095,104 | 261.1342 / 690.1250 | 6,590,464 / 20,197,376 | 0% | 38.606 | 14.578% | 0 |

The standalone and Rust-linked executables grow by 23,552 and 24,576 bytes compared with Round 16. The earlier Round 17 builds measured 78.006 and 76.584 encode fps. The freshly rebuilt playback binaries measure lower encode speed and longer launch times in this run. Both still produce all 120 video packets. These timings do not isolate a cause.

Both playback builds compile with zero warnings. Standalone self-tests pass 210 of 210. Rust-linked self-tests pass 261 of 261. The Rust release workspace passes 129 tests, and the shared fixture check validates 86 of 86 cases.

The existing recording-file drag case passes in the final full run. The tracker passes 14 of 14 on the Round 16 inputs and 13 of 14 with the new candidate. Its shared assertion still expects 231 Windows passes. The saved Round 11–16 candidate entries are unchanged.
