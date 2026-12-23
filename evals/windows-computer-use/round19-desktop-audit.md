# Round 19 Windows desktop audit

Windows now passes 273 of 380 contracts, up from 253. All 253 prior feature entries are unchanged. The full desktop run passed 92 cases, failed one and blocked one. All 79 desktop cases that passed in Round 18 still passed. The [Round 19 report](round19-windows-e2e-results.json) and [current report](windows-e2e-results.json) contain the same run.

The Dell XPS run used the Rust-linked native executable, a synthetic fixture and SendInput. The harness redirected WinShot settings, local data and temporary files under `apps/windows-native/out/`. It ran with `-NoComparisons` because this checkout lacks the shipped reference images. The visual checks below use the rendered selector and known fixture pixels.

## Capture and settings evidence

Each new settings test for the background, selector, shortcut, prompt or notification options saves through the visible dialog, restarts the host, reopens Settings and checks the persisted value. The report records the corresponding desktop case and local screenshot paths.

| Contract | Desktop observation |
| --- | --- |
| CAP-006 | All-in-one produced a 640 × 360 screenshot. Reopening restored the area for OCR and a 640 × 360 H.264 recording. The OCR check requires the fixture text and all six digits after removing whitespace. |
| CAP-007, CFG-063, CFG-064 | A 480 × 300 window stayed unpadded with wallpaper off. Wallpaper surrounds the same window at 512 × 332, 544 × 364 and 608 × 428 for 16, 32 and 64 px margins. |
| CAP-025, CFG-057 | A rounded window with an explicit window region retains solid interior pixels near its edges. The two tested opposite corners become transparent when trimming is enabled. The fallback for windows without a region estimates their radius from the DWM preference and DPI. |
| CFG-054, CFG-055, CFG-056 | The 640 × 360 fixture gains 32 px on all sides. The border matches sky and coral, and enabling shadow darkens the inner margin while preserving the outer color. |
| CFG-058 | Moving a marker after selection changes its horizontal offset from 120 to 320 px. Both the visible selection and saved PNG retain the original position when frozen and follow the marker when live. |
| CAP-018 | Two disjoint regions retain the blue and green fixture pixels at their relative offsets inside a 420 × 60 image. The gap and an unselected corner have zero alpha. |
| CAP-027, CAP-028 | At the bottom-right display edge the badge flips left and up. The fixture remains clear within the selection and darkens outside. The staged bar, badge and exports agree for 320 × 320, 320 × 240, 320 × 180 and typed 280 × 150. |
| CFG-050, SET-007 | Cancel writes no file. Confirm writes the chosen filename. Disabling the prompt restores generated filenames. The isolated default folder works and a missing directory or one denying file creation opens Save As for recovery. |
| CFG-051, CFG-052, CFG-053 | OCR, image copy and save each exercise all three routes. The harness checks the in-app card pixels, Explorer’s NIN_BALLOONSHOW callback for system delivery and absence of either signal when off. Shell acknowledgement alone cannot establish banner visibility or recovery from denied permissions. |
| CFG-098 | The last capture pins via Ctrl+Alt+Shift+F11 after restart. Holding that shortcut externally causes conflict feedback. After removing the shortcut and restarting, it has no effect and the harness can register it. |
| OS-018 | A new profile shows the welcome card once. About displays WinShot X 2.0.0 and Kal Voe. The local notices dialog contains the Microsoft PowerToys license. |

## Dell XPS 14 DA14260 measurements

Windows 11 26H2 build 26300.10253, Intel Arc B390, 16 logical processors. Each build uses 20 new hidden tray processes, a 10-second idle settle and a 3-second CPU sample. CPU uses one core as the denominator. Both hardware encodes contain 120 H.264 packets at 3840 × 2160 and 60 fps with AAC audio. Throughput includes finalization.

| Build | EXE bytes | Launch median / p95 (ms) | Idle private / working set (bytes) | Idle CPU | Encode fps | Encode CPU | Drops |
| --- | ---: | --- | --- | ---: | ---: | ---: | ---: |
| MT-Size | 1,535,488 | 188.6696 / 211.3368 | 6,594,560 / 20,242,432 | 0% | 69.469 | 19.900% | 0 |
| MT-Size-Rust | 2,242,048 | 196.8952 / 269.0177 | 6,578,176 / 20,246,528 | 0% | 76.740 | 24.981% | 0 |

Compared with Round 18, standalone grew by 16,384 bytes and linked by 15,360 bytes. Launch p95 increased by 6.0700 and 59.6818 ms respectively. Throughput fell by 5.613 and 2.155 fps. Both builds used 28,672 fewer private bytes at idle.

Both builds compiled without warnings. Fresh benchmark artifact directories yielded 214/214 standalone and 265/265 linked self-tests. The release Rust workspace passed 129 tests without warnings. Fixture validation matched 86 cases across 66 files.

## Open checks and integration

- Windows Share still times out in `quick-access-each-menu-command`. The foreground WinRT path now resolves the local file before opening Share and supplies the storage item synchronously in DataRequested. No new Share window was observed in 12 seconds. QAC-015 and HIS-009 remain open. The timeout does not identify the underlying cause.
- Windows reports one 120 DPI display. CLR-001 remains blocked. The three crosshair modes responded correctly before, during and after Ctrl at 125% scale. CAP-013 still needs 100%, 150% and 200%.
- OS-001, OS-004, OS-012 and OS-016 remain open. The existing tray checks, command forwarding and notification callbacks do not cover recording and update state, file forwarding, every documented route or denial recovery.
- The shared hillclimb suite passed 14/14 before publication of the Windows evidence. It now passes 13/14. The current-candidate test still expects 253 at lines 279 and 403 and compares the current report to Round 18 at line 353. The orchestrator owns the shared test update. The scorecard parsed 273 Windows passes and returned its blocked decision with 107 Windows contracts outstanding. Generated scorecard files were redirected under the isolated output directory.
