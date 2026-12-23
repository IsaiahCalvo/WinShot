# WinShot X benchmarks

## Current builds

The [scorecard](../evals/SCORECARD.md) includes these build measurements. Release qualification remains blocked on the full feature and scrolling checks.

### Round 20

| Build | Verified result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures across 66 files and report zero compiler warnings. |
| Dell XPS, native Windows | 311/380 contract checks, including 311/350 desktop checks, up 38 from Round 19 (14 in Round 20 and 24 in Round 20B). Scrolling reaches 15/15, and Round 20B adds 13 Recording and 11 Settings checks. The new passes are CAP-011, CAP-020, CFG-025 through CFG-032, CFG-047 through CFG-049, CFG-082, CFG-084, CFG-085, CFG-088, HIS-009, OS-015, OS-017, REC-001, REC-005, REC-007, REC-010 through REC-016, REC-018, REC-019, REC-023, SCR-008 through SCR-011, and SCR-014. Standalone (`MT-Size`) and Rust-linked (`MT-Size-Rust`) builds pass 217/217 and 268/268 self-tests with zero compiler warnings. |
| Mac mini M4, native macOS | 350/380 contract checks, including 350/350 desktop checks (100% of all non-browser native contracts and 100/100 `CFG-*` controls), up 16 from Round 19. The new passes are CFG-019, CFG-020, CFG-034 through CFG-037, CFG-096, CFG-097, OS-003, OS-013, OS-020, REC-006, REC-009, REC-020, REC-021, and SET-002. Only the 30 companion browser extension checks remain open. |

The Dell end-to-end run records 103 passes, one Windows Share broker failure (`quick-access-each-menu-command`), and one cross-monitor check blocked by the single display (`color-sample-each-connected-display`). All 99 prior passes and all four Round 20B cases pass in one unbroken 105-case run without reference images. [Dell desktop audit](../evals/windows-computer-use/round20-desktop-audit.md) · [Dell end-to-end results](../evals/windows-computer-use/round20-windows-e2e-results.json)

On the M4, debug and release each execute 513 XCTests: 467 pass, 46 skip, and none fail, with zero compiler warnings. All 11 packaged Round 20 parity tests and the packaged TCC denial test pass, and `hdiutil verify` marks the 1,688,709-byte ad hoc signed DMG valid. Four new 2× Retina Settings proofs pass visual review. The installed computer-use preflight blocks all 65 cases before launch because the console belongs to user 501 and the runner is user 502. [M4 computer-use results](../evals/macos-computer-use/round20-m4.json)

[Dell measurements](../evals/candidates/windows-native-wave4.json)

| Dell measurement | Standalone, Round 19 → 20B | Rust-linked, Round 19 → 20B |
| --- | ---: | ---: |
| Launch readiness, median / p95 (ms) | 188.6696 / 211.3368 → 186.2919 / 196.4734 | 196.8952 / 269.0177 → 188.5562 / 206.5357 |
| 4K60 encode throughput (fps) | 69.469 → 75.668 | 76.740 → 79.154 |
| Encode CPU, percent of one core | 19.900% → 24.631% | 24.981% → 24.736% |
| Idle private memory (bytes) | 6,594,560 → 6,606,848 (6.30 MiB) | 6,578,176 → 6,586,368 (6.28 MiB) |
| Idle CPU | 0% | 0% |
| Dropped frames | 0 | 0 |
| Executable size (bytes) | 1,535,488 → 1,536,512 | 2,242,048 → 2,247,168 |

Across 20 launches per build, Round 20B cuts launch p95 by 14.8634 ms standalone and 62.4820 ms Rust-linked relative to Round 19, while 4K60 H.264/AAC encode throughput rises by 6.199 and 2.414 fps with zero drops. Compared with Round 19, the standalone executable grows by 1,024 bytes and the linked executable by 5,120 bytes (after shrinking in Round 20 and growing in Round 20B for the recording HUD, countdown/pause controls, scaling, and keystroke/cursor overlays).

The M4 ad hoc signed diagnostic bundle is 3,329,625 logical bytes (3.175 MiB), 3,350,528 allocated bytes, and keeps the same 110,640-byte executable as Round 19. Its settled 60-second idle footprint holds at 10.172 MiB at 0.0% CPU (no regression). The M4 media suite encodes 4K60 H.264 via VideoToolbox at 60.91 fps with zero dropped frames at 1.68% CPU and passes 20/20 exact 12-line Vision OCR runs (46.99 ms warm median). The scorecard keeps the earlier accepted M4 matched measurements. [M4 conformance results](../evals/candidates/macos-rust-linked.json) · [M4 resource results](../evals/candidates/macos-m4-matched.json)

Against `b9d860b2`, the hill-climb tracker reports zero regressions, 98 gains, and zero missing comparisons. The gains include 54 newly passing platform checks (+38 Windows, +16 macOS) and 44 new Windows measurements across Round 20 and Round 20B. Against the accepted checkpoints, the four Round 20 candidates report 1,036 gains and the full tracker reports 1,149 gains. Both report zero regressions and 29 missing or incomparable measurements. The checkpoint gate remains blocked.

### Round 19

| Build | Verified result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures across 66 files and report zero compiler warnings. |
| Dell XPS, native Windows | 273/380 contract checks, including 273/350 desktop checks, up 20 from Round 18. The new passes are CAP-006, CAP-007, CAP-018, CAP-025, CAP-027, CAP-028, CFG-050 through CFG-058, CFG-063, CFG-064, CFG-098, OS-018, and SET-007. Standalone and Rust-linked builds pass 214/214 and 265/265 self-tests with zero compiler warnings. |
| Mac mini M4, native macOS | 334/380 contract checks, including 334/350 desktop checks, up 33 from Round 18. The new passes are CAP-003, CAP-006, CAP-007, CAP-011, CAP-019, CAP-020, CAP-021, CAP-026, CFG-025, CFG-027 through CFG-031, CFG-033, CFG-080, CFG-086, CFG-087, OS-001, OS-002, OS-006, OS-009, OS-016, OS-019, QAC-017, REC-002, REC-010, REC-011, REC-012, REC-017, SCR-008, SCR-009, and SCR-010. |

The Dell end-to-end run records 92 passes, one Windows Share timeout, and one cross-monitor check blocked by the single display. All 79 cases that passed in Round 18 still pass. The run checks fixture pixels without the shipped reference images. [Dell desktop audit](../evals/windows-computer-use/round19-desktop-audit.md) · [Dell end-to-end results](../evals/windows-computer-use/round19-windows-e2e-results.json)

On the M4, debug and release each execute 502 XCTests. In each run, 456 pass, 46 skip, and none fail. Both report zero compiler or AppKit layout warnings. The Quick Access slide-out timing test now passes. It measures the animation separately from the time AppKit takes to hide the window afterward. All 13 Round 19 live tests pass. The visual review covers 20 PNGs rendered at 2× Retina scale. The installed computer-use preflight blocks all 65 cases before launch because the console belongs to user 501 and the runner is user 502. [M4 computer-use results](../evals/macos-computer-use/round19-m4.json)

[Dell measurements](../evals/candidates/windows-native-wave4.json)

| Dell measurement | Standalone, Round 18 → 19 | Rust-linked, Round 18 → 19 |
| --- | ---: | ---: |
| Launch readiness, median / p95 (ms) | 190.6180 / 205.2668 → 188.6696 / 211.3368 | 185.5786 / 209.3359 → 196.8952 / 269.0177 |
| 4K60 encode throughput (fps) | 75.082 → 69.469 | 78.895 → 76.740 |
| Encode CPU, percent of one core | 18.575% → 19.900% | 28.764% → 24.981% |
| Idle private memory (bytes) | 6,623,232 → 6,594,560 | 6,606,848 → 6,578,176 |
| Idle CPU | 0% | 0% |
| Dropped frames | 0 | 0 |
| Executable size (bytes) | 1,519,104 → 1,535,488 | 2,226,688 → 2,242,048 |

The standalone executable grows by 16,384 bytes and the linked executable by 15,360 bytes. Across 20 launches per build, p95 rises by 6.0700 ms standalone and 59.6818 ms linked. Encode throughput falls by 5.613 and 2.155 fps respectively. Both builds use 28,672 fewer private bytes at idle.

The M4 ad hoc signed diagnostic bundle is 3,296,281 logical bytes, 3,313,664 allocated bytes, and has a 110,640-byte executable. Compared with Round 18, the bundle grows by 369,200 logical bytes and the settled 60-second idle footprint falls by 0.313 MiB to 10.172 MiB at 0.0% CPU. The scorecard keeps the earlier accepted M4 matched measurements. [M4 conformance results](../evals/candidates/macos-rust-linked.json) · [M4 resource results](../evals/candidates/macos-m4-matched.json)

Against `f94f33d5`, the hill-climb tracker reports zero regressions, 67 gains, and zero missing comparisons. The gains include 53 newly passing platform checks and 14 new Windows measurements. The tracker counts each round’s Windows measurements separately, so it does not flag the larger executables, higher launch p95, or lower encode throughput. Against the accepted checkpoints, the four Round 19 candidates report 938 gains and the full tracker reports 1,051 gains. Both report zero regressions and 29 missing or incomparable measurements. The checkpoint gate remains blocked.

### Round 18

| Build | Verified result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Dell XPS, native Windows | 253/380 contract checks, including 253/350 desktop checks, up 12 from Round 17: PIN-002, OCR-001, OCR-009, CAP-002, CAP-008, CAP-009, CAP-010, CAP-014, CAP-021, SET-010, OS-002, and OS-021. Standalone and Rust-linked builds pass 214/214 and 265/265 self-tests with zero compiler warnings. |
| Mac mini M4, native macOS | 301/380 contract checks, including 301/350 desktop checks, up 14 from Round 17: CAP-001, CAP-002, CAP-004, CAP-009, CAP-010, CAP-012, CFG-026, CLR-001, OCR-009, OS-012, OS-017, REC-007, SCR-011, and SCR-014. Two macOS 26.3 scrolling capture bugs are fixed: capture refused to start, then read blank frames. |

The Dell end-to-end run records 79 passes, one Windows Share failure, and one cross-monitor check blocked by the single display. On the M4, debug and release each execute 359 XCTests: 326 pass, 32 skip, and one fails. The failing test times the Quick Access slide-out at 0.57 to 0.66 seconds against a 0.57-second limit, and it also fails on the unchanged starting commit `d6bac80a`. All 12 new live tests pass. The installed computer-use run blocks all 65 cases because the console belongs to user 501 and the runner is user 502. [Dell desktop audit](../evals/windows-computer-use/round18-desktop-audit.md) · [Dell end-to-end results](../evals/windows-computer-use/round18-windows-e2e-results.json) · [M4 computer-use results](../evals/macos-computer-use/round18-m4.json)

[Dell measurements](../evals/candidates/windows-native-wave4.json)

| Dell measurement | Standalone, Round 17 → 18 | Rust-linked, Round 17 → 18 |
| --- | ---: | ---: |
| Launch readiness, median / p95 (ms) | 213.17 / 660.68 → 190.62 / 205.27 | 261.13 / 690.13 → 185.58 / 209.34 |
| 4K60 encode throughput (fps) | 58.546 → 75.082 | 38.606 → 78.895 |
| Encode CPU, percent of one core | 20.583% → 18.575% | 14.578% → 28.764% |
| Idle private memory (bytes) | 6,557,696 → 6,623,232 | 6,590,464 → 6,606,848 |
| Idle CPU | 0% | 0% |
| Dropped frames | 0 | 0 |
| Executable size (bytes) | 1,383,424 → 1,519,104 | 2,095,104 → 2,226,688 |

Executable size and idle private memory grow. Most of the size growth is already in the starting commit, whose Rust-linked build is 2,221,056 bytes; this round adds 5,632 bytes to it. Encode speed varies from about 57 to 86 fps between runs of the same recorder code, so the change from Round 17 reflects machine load more than the code.

The M4 ad hoc signed diagnostic bundle is 2,927,081 logical bytes, 2,940,928 allocated bytes, and has a 110,304-byte executable. Idle footprint is 10.49 MiB at 0% CPU after 60 seconds. Compared with Round 17, the bundle grows by 116,594 logical bytes and idle memory rises. That growth is already in `d6bac80a`; this round adds 32 logical bytes. The scorecard keeps the earlier accepted M4 matched measurements. [M4 conformance results](../evals/candidates/macos-rust-linked.json) · [M4 resource results](../evals/candidates/macos-m4-matched.json)

Against the Round 17 commit, the hill-climb tracker's checks report zero regressions, 40 gains, and zero missing comparisons: 26 new passing features and 14 new Windows measurements. The tracker counts per-round Windows measurements as new entries, so it does not flag the size and memory growth above. Against the accepted checkpoints, the full tracker reports zero regressions, 984 gains, and 29 missing or incomparable measurements. The checkpoint gate remains blocked.

### Round 17

| Build | Verified result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Dell XPS, native Windows | 241/380 contract checks, including 241/350 desktop checks, up 10 from Round 16. Video Editing and GIF Editing each reach 9/9. The other gains cover Quick Access editing, OCR link and text selection, and the live color loupe. Standalone and Rust-linked builds pass 210/210 and 261/261 self-tests with zero compiler warnings. |
| Mac mini M4, native macOS | 287/380 contract checks, including 287/350 desktop checks, up one from Round 16 for packaged app exit and relaunch. Debug and release each pass 320 of 338 XCTests, with 18 skipped and zero compiler or AppKit layout warnings. The exit test uses a visible countdown and on-disk recording fixtures. Active screen-recording shutdown remains open. |

Both native builds pass all 69 editor contract checks and all 57 deterministic contract checks. The desktop totals exclude 30 browser extension checks. The Dell end-to-end run records 70 passes, one Windows Share timeout, and one cross-monitor check blocked by the single-display setup. The M4 installed computer-use run blocks all 65 cases at preflight because the runner is outside the active console. [Dell desktop audit](../evals/windows-computer-use/round17-desktop-audit.md) · [Dell end-to-end results](../evals/windows-computer-use/round17-windows-e2e-results.json) · [M4 computer-use results](../evals/macos-computer-use/round17-m4.json)

The Dell benchmark uses 20 fresh launches per build. Launch readiness includes tray registration and hotkeys. The hardware H.264/AAC test includes finalization of a generated 120-frame 4K60 clip. Both builds encode all 120 frames with zero drops. [Dell measurements](../evals/candidates/windows-native-wave4.json)

| Dell measurement | Standalone, Round 16 → 17 | Rust-linked, Round 16 → 17 |
| --- | ---: | ---: |
| Launch readiness, median / p95 (ms) | 134.89 / 151.54 → 213.17 / 660.68 | 116.63 / 128.65 → 261.13 / 690.13 |
| 4K60 encode throughput (fps) | 76.046 → 58.546 | 75.041 → 38.606 |
| Encode CPU, percent of one core | 17.823% → 20.583% | 15.633% → 14.578% |
| Idle private memory (MiB) | 6.246 → 6.254 | 6.266 → 6.285 |
| Executable size (bytes) | 1,359,872 → 1,383,424 | 2,070,528 → 2,095,104 |

The M4 ad hoc signed diagnostic bundle shrinks by 28,023 logical bytes to 2,810,487 bytes and by 28,672 allocated bytes to 2,818,048 bytes. Two fresh launches register 11 hotkeys without conflicts in 152.56 and 157.30 ms. Their settled physical footprints are 10.094 and 10.126 MiB at 0% of one core. Both exceed the fresh Round 16 reference of 10.063 MiB, so the idle memory gate remains blocked. The scorecard keeps the earlier accepted M4 matched measurements. [M4 conformance results](../evals/candidates/macos-rust-linked.json) · [M4 resource results](../evals/candidates/macos-m4-matched.json)

Against the Round 16 commit, the hill-climb tracker reports zero regressions, 25 gains, and zero missing comparisons across Windows, macOS, and the M4 matched track. The gains include 11 new passing features and 14 new Windows measurements. The tracker counts the Round 17 Windows measurements as new entries. The direct benchmark comparison shows slower Windows launch and encoding. Against the accepted checkpoints, the full tracker reports zero regressions, 944 gains, and 29 missing or incomparable measurements. The checkpoint gate remains blocked.

### Round 16

| Build | Verified result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Dell XPS, native Windows | 231/380 contract checks, including 231/350 desktop checks, up 10 from Round 15. The new passes cover capture history and pin creation. The recorded standalone build passes 210/210 self-tests. The Rust-linked build passes 261/261 before the merge and again after rebuilding with the merged Rust core. Both builds report zero compiler warnings. |
| Mac mini M4, native macOS | 286/380 contract checks, including 286/350 desktop checks, up one from Round 15 for first-run onboarding and About. Debug and release each pass 316 of 332 XCTests, with 16 skipped and zero compiler or AppKit layout warnings. |

Both native builds pass all 69 editor contract checks and all 57 deterministic contract checks. The desktop totals exclude 30 browser extension checks. The Dell end-to-end run passes 61 of 62 cases. The Quick Access menu case fails when Windows Share times out. The M4 installed computer-use run blocks all 65 cases at preflight because the runner is outside the active console. [Dell desktop audit](../evals/windows-computer-use/round16-desktop-audit.md) · [Dell end-to-end results](../evals/windows-computer-use/round16-windows-e2e-results.json) · [M4 computer-use results](../evals/macos-computer-use/round16-m4.json)

The Dell benchmark uses 20 fresh launches per build with caches as found. The launch figures include tray registration and hotkey readiness. The hardware H.264/AAC test includes finalization of a generated 120-frame 4K60 clip. Both builds encode all 120 frames with zero drops. [Dell measurements](../evals/candidates/windows-native-wave4.json)

| Dell measurement | Standalone, Round 15 → 16 | Rust-linked, Round 15 → 16 |
| --- | ---: | ---: |
| Launch readiness, median / p95 (ms) | 198.23 / 294.83 → 134.89 / 151.54 | 201.42 / 261.86 → 116.63 / 128.65 |
| 4K60 encode throughput (fps) | 74.029 → 76.046 | 77.316 → 75.041 |
| Encode CPU, percent of one core | 21.206% → 17.823% | 31.208% → 15.633% |
| Idle private memory (MiB) | 6.270 → 6.246 | 6.262 → 6.266 |
| Executable size (bytes) | 1,294,848 → 1,359,872 | 2,009,600 → 2,070,528 |

The M4 ad hoc signed diagnostic bundle grows by 83,344 logical bytes to 2,838,510 bytes and by 81,920 allocated bytes to 2,846,720 bytes. Settled physical footprint drops from 10.172 to 10.126 MiB over two 60-second idle windows. The settled CPU sample reads 0% of one core. The launch registers 11 hotkeys with zero conflicts in 155.28 ms. [M4 conformance results](../evals/candidates/macos-rust-linked.json) · [M4 resource results](../evals/candidates/macos-m4-matched.json)

In an inactive Aqua session on the M4, 50 alternating pairs per size measure capture plus PNG save. Apple Screenshot takes 13.35× as long at the median and 3.45× at p95 for 1080p. It takes 8.57× as long at the median and 2.80× at p95 for 800 × 600. The scorecard keeps the earlier accepted comparison measurements. [M4 matched trials](../evals/candidates/macos-m4-matched.json)

The hill-climb tracker reports zero regressions, 919 gains, and 29 missing or incomparable measurements against its accepted checkpoints. The tracker remains blocked. The Round 15-to-16 measurements use different reference builds and show a larger M4 bundle, larger Dell executables, and lower Rust-linked encode throughput.

### Round 15

| Build | Verified result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The unified Dell workspace passes 129/129 release tests and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Dell XPS, native Windows | 221/380 contract checks, including 221/350 desktop checks, up 10 from Round 14. The new passes cover frozen capture, Quick Access file drag, pin appearance, color history, and settings. Standalone and Rust-linked self-tests pass 207/207 and 258/258. |
| Mac mini M4, native macOS | 285/380 contract checks, including 285/350 desktop checks, up 16 from Round 14. The new passes cover capture, recording controls and recovery, and desktop integration. Debug and release each pass 295 of 313 XCTests, with 18 skipped and zero compiler or layout warnings. |

Both native builds pass all 69 editor contract checks and all 57 deterministic contract checks. The desktop totals exclude 30 browser extension checks.

The Dell end-to-end run passes 55 of 56 cases. The Quick Access menu case fails when the Windows Share window times out. [Windows end-to-end results](../evals/windows-computer-use/round15-windows-e2e-results.json)

The Dell benchmark uses 20 fresh process launches per build with caches as found. It measures tray registration and global hotkey readiness. A separate hardware H.264/AAC encode test uses a generated 120-frame 4K60 clip and includes finalization time. Both builds encode all 120 video frames. [Windows results](../evals/candidates/windows-native-wave4.json)

| Dell measurement | Standalone | Rust-linked |
| --- | ---: | ---: |
| Launch to input readiness, median / p95 | 198.23 / 294.83 ms | 201.42 / 261.86 ms |
| 4K60 test clip throughput | 74.029 fps | 77.316 fps |
| Encode CPU, percent of one core | 21.206% | 31.208% |
| Idle private memory | 6.270 MiB | 6.262 MiB |

Both Windows builds start more slowly and encode faster than in Round 14. The idle measurement uses the hidden tray before any capture or editor GPU initialization. [Round 14 results](#round-14)

The M4 follow-up uses an ad hoc signed diagnostic bundle. It ends the second 60-second idle window at 10.17 MiB of physical footprint with 11 hotkeys registered. Recording checks use synthetic inputs with native encoding and readback. The earlier Round 15 installed computer-use run blocks all 65 cases during preflight because the runner is outside the active console. The follow-up leaves physical hotkey dispatch and clean install-channel registration open. The scorecard retains earlier matched Apple Screenshot results. Round 15 has no new same-scene Apple comparison. [M4 conformance results](../evals/candidates/macos-rust-linked.json) · [M4 resource results](../evals/candidates/macos-m4-matched.json) · [M4 computer-use results](../evals/macos-computer-use/round15-m4.json)

The hill-climb tracker reports zero regressions, 894 gains, and 29 missing or incomparable measurements against its accepted checkpoints. The tracker decision stays blocked. That checkpoint comparison and the Round 14-to-15 Windows timing comparison use different reference builds.

### Round 14

| Build | Verified result |
| --- | --- |
| Shared Rust core | Holds at 102/102 contract checks. The merged Dell workspace passes 129/129 release tests and the Mac mini M4 passes 127/127. Both runs report zero compiler warnings and validate 86/86 shared fixtures. |
| Dell XPS, native Windows | Passes 211/380 contract checks, up from 209/380. The two new passes cover Quick Access Open With and restoring recently closed captures (QAC-013, QAC-016). Standalone and Rust-linked self-tests pass 206/206 and 257/257. |
| Mac mini M4, native macOS | Passes 269/380 contract checks, up from 253/380. The 16 new passes cover capture overlays and guides, capture and recording settings, History and Quick Access file actions, recording controls, and video output actions (CAP-013, CAP-014, CAP-028, CFG-057, CFG-058, CFG-063, CFG-064, CFG-077, CFG-085, HIS-009, HIS-010, QAC-013, QAC-014, QAC-015, REC-016, VID-009). Debug and standard release each pass all 283 enabled XCTests with 19 skipped and zero warnings. |

The Windows end-to-end run records 50 PASS, 1 FAIL, and 0 BLOCKED. The Quick Access case opens the selected capture in Paint through Open With, verifies chooser cancellation and missing-file feedback, and completes reveal, recycle, and Save All. The case fails when the Windows Share window times out. A separate case restores the edited capture from Recently Closed. [Windows end-to-end results](../evals/windows-computer-use/windows-e2e-results.json)

On the Dell, the benchmark uses 20 launches per build and a generated 120-frame 4K60 H.264/AAC clip. Launch to input readiness rises from 109.1701 / 121.7562 ms to 160.2512 / 292.3795 ms standalone and falls from 144.3949 / 250.2164 ms to 130.499 / 249.2927 ms with Rust linked, using median / p95. Encode throughput falls from 60.812 to 42.53 fps standalone and from 85.015 to 48.3 fps linked. Both builds record zero dropped frames. Encode CPU falls from 21.379% to 14.398% of one core standalone and from 32.102% to 22.641% linked. Idle private memory is 6.2539 MiB standalone and 6.2812 MiB linked at 0% idle CPU. The executables use 1,279,488 and 1,993,728 bytes, respectively. [Windows results](../evals/candidates/windows-native-wave4.json)

The M4 live release suite records 295 passed, one failed, three skipped, three excluded, and zero warnings. The selected-region MP4 recorder measures 52.989132 fps against 60 ± 3 fps. The installed computer-use preflight blocks before launch because Isaiah (UID 502) is off console while Darius (UID 501) owns it. The suite excludes global hotkey dispatch, the live screenshot pointer settings check, and live Retina capture and recording. Both attached displays run at 1×. Offscreen visual checks verify capture overlays and recording controls at 2×. [M4 conformance results](../evals/candidates/macos-rust-linked.json)

The M4 measures 50 fresh capture-and-save pairs per size against Apple Screenshot on macOS 26.3 at 1×, after four warmups per tool per size. Each tool goes first in 25 pairs. Apple timing includes process startup and exit. All 216 PNGs, including warmups, decode at the expected dimensions. All 108 WinShot files match their own fresh source captures pixel for pixel. The same-run comparison clears 10× at the median for both sizes. The p95 ratios are 6.37× and 5.27×.

| PNG workload | WinShot median / p95 | Apple median / p95 | Apple time / WinShot time |
| --- | ---: | ---: | ---: |
| 1920 × 1080 full display | 19.901542 / 51.802208 ms | 263.2431665 / 330.233625 ms | **13.23× / 6.37×** |
| 800 × 600 region | 14.2719165 / 50.962209 ms | 199.505521 / 268.358625 ms | **13.98× / 5.27×** |

The M4 ad hoc signed bundle uses 2,754,763 logical bytes and 2,760,704 allocated bytes, with a 92,064-byte executable. All three sizes increase from Round 13. Shottr 1.10.0 uses 2.64× the logical bundle space, 2.67× the allocated space, and 64.60× the executable space. Over two consecutive 30-second windows, the existing Shottr process uses 15.29× and 15.48× the ending footprint of the fresh WinShot diagnostic launch with hotkeys disabled. The scorecard retains all 19 accepted M4 observations and all 21 M3 observations. [Mac mini M4 results](../evals/candidates/macos-m4-matched.json)

The hill-climb tracker finds zero regressions and 854 gains against the accepted checkpoint. The assessment remains blocked by 21 missing and eight incomparable measurements against the released Windows v1.6.2 and macOS probe checkpoints. The accepted history stays in place.

### Round 13

| Build | Verified result |
| --- | --- |
| Shared Rust core | Holds at 102/102 contract checks. The merged Dell workspace passes 129/129 release tests and the Mac mini M4 passes 127/127. Both runs report zero compiler warnings and validate 86/86 shared fixtures. |
| Dell XPS, native Windows | Passes 209/380 contract checks, up from 205/380. The four new passes cover direct capture-to-editor, file association and command-line open, Quick Access print, and Quick Access reveal and trash (CAP-029, OS-008, QAC-010, QAC-014). Standalone and Rust-linked self-tests pass 203/203 and 254/254. |
| Mac mini M4, native macOS | Passes 253/380 contract checks, up from 249/380. The four new passes cover color preview, single-process file and URL routing, pin creation, and Quick Access print (CLR-002, OS-004, PIN-001, QAC-010). Debug and standard release each pass all 271 enabled XCTests with 16 skipped and zero warnings. One offscreen 2× color-picker test verifies all three modes (loupe, crosshair, and swatch). |

The Windows end-to-end run records 50 PASS, 1 FAIL, and 0 BLOCKED. In `quick-access-each-menu-command`, reveal, recycle, Save All, and missing-file handling complete. The Windows Open With chooser times out, and Share times out during UI Automation lookup and while waiting for the window to close. The separate Print dialog case passes. [Windows end-to-end results](../evals/windows-computer-use/windows-e2e-results.json)

On the Dell, the clean benchmark uses 20 launches per build and a generated 120-frame 4K60 H.264/AAC clip. Launch to input readiness rises from 37.2356 / 40.8281 ms to 109.1701 / 121.7562 ms standalone and from 43.5442 / 48.473 ms to 144.3949 / 250.2164 ms with Rust linked, using median / p95. Encode throughput falls from 91.417 to 60.812 fps standalone and from 90.508 to 85.015 fps linked. Both builds record zero dropped frames. Encode CPU changes from 26.187% to 21.379% of one core standalone and from 9.428% to 32.102% linked. Idle private memory is 6.2227 MiB standalone and 6.2734 MiB linked at 0% idle CPU. The executables use 1,260,544 and 1,975,296 bytes, respectively. [Windows results](../evals/candidates/windows-native-wave4.json) · [Rust checkpoint](../evals/candidates/rust-core.json)

The M4 live release suite records 281 passed, one failed, three skipped, two excluded, and zero warnings. The selected-region MP4 recorder measures 55.372944 fps against 60 ± 3 fps. The installed computer-use preflight blocks before launch because Isaiah (UID 502) is off console while Darius (UID 501) owns it. Global hotkey dispatch and live Retina capture and recording are excluded. Both displays run at 1×. [M4 conformance results](../evals/candidates/macos-rust-linked.json)

The M4 measures 50 fresh capture-and-save pairs per size against Apple Screenshot on macOS 26.3 at 1×, after four warmups per tool per size. Each tool goes first in 25 pairs. Apple timing includes process startup and exit. All 216 PNGs, including warmups, decode at the expected dimensions. All 108 WinShot files match their own fresh source captures pixel for pixel. The Round 13 console and capture scene differ from Round 12, so compare the tools within this run.

| PNG workload | WinShot median / p95 | Apple median / p95 | Apple time / WinShot time |
| --- | ---: | ---: | ---: |
| 1920 × 1080 full display | 21.308771 / 51.6235 ms | 210.622813 / 284.72125 ms | **9.88× / 5.52×** |
| 800 × 600 region | 15.899708 / 62.635917 ms | 209.8678125 / 272.577166 ms | **13.20× / 4.35×** |

The M4 ad hoc signed bundle uses 2,720,907 logical bytes and 2,727,936 allocated bytes, with a 91,824-byte executable. Shottr 1.10.0 uses 2.67× the logical bundle space, 2.70× the allocated space, and 64.77× the executable space. Over two consecutive 30-second windows, the existing Shottr process uses 15.24× and 15.43× the ending footprint of the fresh WinShot diagnostic launch with hotkeys disabled. The scorecard retains all 19 accepted M4 observations and all 21 M3 observations. [Mac mini M4 results](../evals/candidates/macos-m4-matched.json)

The hill-climb tracker finds zero regressions and 814 gains against the accepted checkpoint. The assessment is blocked by 21 missing and eight incomparable measurements against the released Windows v1.6.2 and macOS probe checkpoints. The accepted history stays in place.

### Round 12

| Build | Verified result |
| --- | --- |
| Shared Rust core | The accepted checkpoint holds at 102/102 contract checks. The merged Dell workspace passes 129/129 release tests with zero compiler warnings. Both ARM64 Macs pass 127/127 release tests, and the M4 records zero Rust compiler warnings. All three hosts validate 86/86 shared fixtures. |
| Dell XPS, native Windows | Passes 205/380 contract checks, up 30 from 175/380, including all 69 editor checks and all 57 deterministic fixtures. Standalone and Rust-linked self-tests pass 202/202 and 253/253. Both merged builds compile with zero warnings. |
| MacBook Pro M3, native macOS | Passes 249/380 contract checks, up 17 from 232/380, including all 69 editor checks and all 57 deterministic fixtures. The locked-console suite passes 261 of 275 XCTests with 14 skipped, zero failures, and zero compiler warnings. |
| Mac mini M4, native macOS | Passes 247 Swift debug XCTests with 14 skipped and 258 live release XCTests with one skipped and two excluded. Both runs report zero failures and zero warnings. |

On the Dell, launch to input readiness falls from 47.93 / 56.35 ms to 37.24 / 40.83 ms standalone and from 64.01 / 82.99 ms to 43.54 / 48.47 ms with Rust linked, using median / p95. The linked build uses 6.152 MiB of idle private memory at 0% CPU. The generated 4K60 H.264/AAC encode reaches 91.417 fps standalone at 26.187% of one core and 90.508 fps linked at 9.428%, both with zero drops. Linked encode CPU falls from 20.168%. The executables use 1.124 MiB (1,178,112 bytes) standalone and 1.805 MiB (1,892,864 bytes) linked. [Windows results](../evals/candidates/windows-native-wave4.json) · [Rust checkpoint](../evals/candidates/rust-core.json)

On the M3, the signed bundle uses 2,485,708 logical bytes and 2,494,464 allocated bytes. The saved CleanShot X reference uses 30.95× the logical space and 31.00× the allocated space. The settled 60-second footprint is 11,764,504 bytes (11.220 MiB), with 0% settled idle CPU and 0.000088% of one core in the first minute. The saved CleanShot X footprint is 18.08× as large. Warm editor receipt-to-draw falls from 17.53 to 5.00 ms and request-to-visible time from 130.71 to 110.58 ms. Warm OCR takes 34.85 ms at the median and 40.01 ms at p95. The generated 4K60 H.264 encode reaches 56.89 fps at 1.766% of one core with zero reported drops. [MacBook Pro M3 results](../evals/candidates/macos-rust-linked.json)

The M4 remeasures the retained build from `303aec41` in 50 alternating fresh capture-and-save pairs per size against Apple Screenshot on macOS 26.3 at 1×. Apple timing includes command startup and exit. The locked console and display leave global hotkey dispatch and Retina coverage out of the live run.

| PNG workload | WinShot median / p95 | Apple median / p95 | Apple time / WinShot time |
| --- | ---: | ---: | ---: |
| 1920 × 1080 full display | 19.771 / 24.489 ms | 206.639 / 214.236 ms | **10.45× / 8.75×** |
| 800 × 600 region | 12.117 / 19.440 ms | 139.402 / 143.530 ms | **11.50× / 7.38×** |

The reverted 64-strip trial cuts median 1080p PNG encode time by 0.520 ms (5.790 to 5.269 ms) and raises capture-and-save p95 by 2.505 ms. The retained ad hoc signed bundle uses 2,521,771 logical bytes and 2,531,328 allocated bytes, with a 91,824-byte executable. The saved Shottr reference uses 2.88× the logical bundle space and 64.77× the executable space. WinShot's idle footprint is 10.313 MiB at 30 seconds and 10.329 MiB at 60 seconds. The saved Shottr reference is 5.72× and 5.71× as large, respectively. All 19 accepted historical M4 observations stay in the scorecard. [Mac mini M4 results](../evals/candidates/macos-m4-matched.json)

The hill-climb tracker finds zero regressions and 652 gains against the accepted checkpoint. The assessment is blocked by 21 missing and eight incomparable measurements against the released Windows and macOS probe checkpoints. The accepted history stays in place.

### Round 11

| Build | Verified result |
| --- | --- |
| Shared Rust core | The accepted checkpoint holds at 102/102 contract checks. The merged Dell workspace passes 129/129 release tests and 86/86 shared fixture cases. |
| Dell XPS, native Windows | Passes 175/380 contract checks, up from 145/380, including all 57 deterministic fixtures. Standalone and Rust-linked self-tests pass 172/172 and 223/223. |
| MacBook Pro M3, native macOS | Passes 232/380 contract checks, up from 215/380, including all 69 editor checks and all 57 deterministic fixtures. The locked-console suite passes 246 of 260 XCTests with 14 skipped, zero failures, and zero warnings. ARM64 Rust passes 127/127 release tests and 86/86 shared fixtures. |
| Mac mini M4, native macOS | Passes 232 Swift debug tests with 14 skipped and 243 live release tests with one skipped and two excluded. Both runs report zero failures and zero warnings. ARM64 Rust passes 127/127 release tests and 86/86 shared fixtures. |

On the Dell, launch to input readiness takes 47.93 ms at the median and 56.35 ms at p95 standalone, and 64.01 ms at the median and 82.99 ms at p95 with Rust linked. The linked build uses 6.117 MiB of idle private memory at 0% CPU. The generated 4K60 H.264/AAC encode reaches 95.428 fps standalone and 73.758 fps linked, both with zero drops. From Round 10, the linked executable grows from 1.609 to 1.670 MiB and linked encode CPU rises from 5.653% to 20.168% of one core. [Windows results](../evals/candidates/windows-native-wave4.json) · [Rust checkpoint](../evals/candidates/rust-core.json)

On the M3, the signed logical bundle shrinks from 2,419,868 to 2,419,372 bytes and allocated size holds at 2,428,928 bytes. The saved CleanShot X reference gives ratios of 31.80× for logical size, 31.84× for allocated size, and 18.06× for idle footprint. Settled footprint rises from 11.173 to 11.235 MiB, with 0% settled idle CPU and 0.000096% CPU in the first minute. Warm editor receipt-to-draw improves from 18.08 to 17.53 ms, while request-to-visible time rises from 122.65 to 130.71 ms. Warm OCR median rises from 35.68 to 35.95 ms and p95 falls from 40.30 to 39.91 ms. The generated 4K H.264 encode reaches 56.88 fps at 1.682% of one core with zero reported drops. [MacBook Pro M3 results](../evals/candidates/macos-rust-linked.json)

The M4 runs 50 alternating fresh capture-and-save pairs per size against Apple Screenshot on macOS 26.3 with a 1× display. Apple timing includes command startup and exit. The locked console and display leave global hotkey dispatch and Retina coverage out of the live run.

| PNG workload | WinShot median / p95 | Apple median / p95 | Apple time / WinShot time |
| --- | ---: | ---: | ---: |
| 1920 × 1080 full display | 21.578 / 29.072 ms | 139.555 / 144.939 ms | 6.47× / 4.99× |
| 800 × 600 region | 13.346 / 14.355 ms | 140.648 / 143.893 ms | **10.54× / 10.02×** |

Against a fresh Round 10 build, median lossless PNG encode time falls from 8.209 to 5.793 ms at 1080p and from 1.460 to 0.890 ms for the region. Median PNG size rises by 0.38% and 1.10%, respectively. The ad hoc signed bundle uses 2,538,747 logical bytes and 2,547,712 allocated bytes. The saved Shottr reference gives ratios of 2.86× for logical bundle size, 64.77× for the 91,824-byte executable, and 5.73× for the 10.282 MiB idle footprint. The 30-second footprint falls by 96 KiB compared with the fresh Round 10 build. The host lacks a certificate identity for release signing. All 19 accepted historical M4 observations stay in the scorecard. [Mac mini M4 results](../evals/candidates/macos-m4-matched.json)

The hill-climb tracker finds zero regressions against the accepted history. Windows and macOS gain coverage and evidence, with Rust level at its accepted checkpoint. The assessment is blocked by 29 missing or incomparable measurements against the released Windows and macOS probe checkpoints. The accepted history stays in place.

### Round 10

| Build | Verified result |
| --- | --- |
| Shared Rust core | The accepted checkpoint holds at 102/102 contract checks. The integrated Dell workspace passes 129/129 release tests and 86/86 shared fixtures with zero compiler warnings. |
| Dell XPS, native Windows | 145/380 contract checks, up from 114/380, with 57/57 deterministic fixtures. Standalone and Rust-linked self-tests pass 142/142 and 193/193. The linked build samples 0% idle CPU and 6.156 MiB of idle private memory. |
| MacBook Pro M3, native macOS | 215/380 contract checks, up from 177/380, with 57/57 deterministic fixtures. The default suite passes 231 of 245 XCTests, with 14 skipped and zero failures. ARM64 Rust passes 127/127 release tests and 86/86 shared fixtures. |
| Mac mini M4, native macOS | The live suite passes 210 XCTests with one skipped, two excluded and zero failures. ARM64 Rust passes 127/127 release tests and 86/86 shared fixtures. The ad hoc signed bundle uses 2,471,819 logical bytes and 2,482,176 allocated bytes. The 91,728-byte executable and 10.20 MiB idle footprint give Shottr ratios of 64.84× and 5.78×, respectively, using the saved Shottr idle sample. |

On the Dell, the Rust-linked EXE grows from 1.557 to 1.609 MiB. Median launch-to-inputs-ready drops from 120.15 to 78.17 ms. The generated 4K60 H.264/AAC encode runs at 72.35 fps, down from 78.42 fps, with zero dropped frames. CPU use for that workload drops from 17.36% to 5.65% of one core. [Windows results](../evals/candidates/windows-native-wave4.json) · [Rust checkpoint](../evals/candidates/rust-core.json)

The locked M3 console limits live test coverage. The candidate retains the passing Round 9 evidence for those cases. On the signed development build, the settled physical footprint drops from 11,764,504 to 11,715,352 bytes, and the signed bundle grows to 2,419,868 logical bytes and 2,428,928 allocated bytes. The saved CleanShot X reference gives ratios of 18.16× for idle footprint, 31.79× for logical size and 31.84× for allocated size. Warm OCR drops from 37.50 to 35.68 ms at the median and from 49.87 to 40.30 ms at p95. Warm editor receipt-to-draw rises from 2.43 to 18.08 ms, and the WindowServer request-to-visible measurement rises from 112.58 to 122.65 ms. Generated 4K60 H.264 runs at 56.73 fps and 1.80% of one core with zero reported drops. [MacBook Pro M3 results](../evals/candidates/macos-rust-linked.json)

The M4 records 50 alternating fresh-capture-to-PNG-save pairs per size on a 1× display. The test excludes global hotkey dispatch because the console is locked and Retina coverage because the display runs at 1×. Apple Screenshot timing includes command startup and exit.

| PNG workload | WinShot median / p95 | Apple median / p95 | Apple time / WinShot time |
| --- | ---: | ---: | ---: |
| 1920 × 1080 | 25.365 / 27.372 ms | 140.477 / 144.303 ms | 5.54× / 5.27× |
| 800 × 600 | 15.838 / 19.140 ms | 137.861 / 143.798 ms | 8.70× / 7.51× |

The M4 reverted the encoder trial after 1080p latency rose. The scorecard retains the accepted Round 6 results. The host had no certificate-based signing identity for release package verification. [Mac mini M4 results](../evals/candidates/macos-m4-matched.json)

The hill-climb tracker finds zero regressions against the accepted checkpoints and reports `blocked`. The Windows release and macOS probe checkpoints lack 29 comparable measurements across the two native candidates, so the accepted history stays in place.

### Round 9

| Build | Verified result |
| --- | --- |
| Shared Rust core | The accepted Round 7 checkpoint stays at 102/102 contract checks. The integrated Windows workspace passes 129/129 release tests with zero compiler warnings and validates 86/86 shared fixtures. |
| Dell XPS, native Windows | 114/380 contract checks, up from 100/380, with 57/57 deterministic fixtures. The Dell passes 112/112 standalone and 163/163 Rust-linked self-tests. The Rust-linked build encodes the 4K60 H.264/AAC fixture at 78.42 fps, up from 75.46 fps, including MP4 finalization and with zero dropped frames. It samples 0% idle CPU and 6.156 MiB of idle private memory. |
| MacBook Pro M3, native macOS | 177/380 contract checks, up from 156/380, and 57/57 deterministic fixtures, up from 52/57. The M3 passes 207/208 XCTests with one live PNG test skipped and zero failures. It also passes 127/127 ARM64 Rust release tests and 86/86 shared fixtures. |
| Mac mini M4, native macOS | The M4 passes 182/182 enabled XCTests with 11 skipped, plus the separately enabled live PNG test. It passes 127/127 ARM64 Rust release tests and 86/86 shared fixtures. The ad hoc signed ARM64 bundle uses 2,318,491 logical bytes. Shottr's executable is 65.45× the 90,880-byte WinShot executable, and Shottr's saved 30-second idle footprint is 5.75× the measured 10.25 MiB WinShot result. |

The Dell's Rust-linked EXE grows from 1.437 to 1.557 MiB. Median launch-to-inputs-ready rises from 66.12 to 120.15 ms. The Round 9 median from process creation to app entry is 108.54 ms. Readiness covers hotkey registration and the command pipe. [Windows results](../evals/candidates/windows-native-wave4.json) · [Rust checkpoint](../evals/candidates/rust-core.json)

On M3, settled 60-second physical footprint rises from 11,698,968 to 11,764,504 bytes. CleanShot X 5.0.4 uses 16.10× the WinShot footprint in the simultaneous run, up from 8.09× in Round 8. The saved CleanShot X baseline gives an 18.08× ratio. Settled idle CPU drops from 0.000109% to 0.000038% of one core. Warm 12-line OCR median drops from 41.02 to 37.50 ms, while its p95 rises from 43.91 to 49.87 ms. The signed bundle grows from 2,254,515 to 2,355,788 logical bytes and from 2,265,088 to 2,367,488 allocated bytes. CleanShot X uses 32.66× the logical and 32.67× the allocated space. Warm editor receipt-to-draw rises from 2.03 to 2.43 ms, and request-to-visible time rises from 85.83 to 112.58 ms. The generated 4K60 H.264 workload runs at 56.74 fps and 1.48% of one core with zero reported drops. [MacBook Pro M3 results](../evals/candidates/macos-rust-linked.json)

The M4 compares fresh capture through PNG file save over 50 alternating pairs per size on a 1920 × 1080 display at 1× scale. Apple Screenshot timing includes command startup and exit.

| PNG workload | WinShot median / p95 | Apple median / p95 | Apple time / WinShot time | Median PNG bytes, WinShot / Apple |
| --- | ---: | ---: | ---: | ---: |
| 1920 × 1080 | 26.151 / 28.387 ms | 138.549 / 144.277 ms | 5.30× / 5.08× | 757,118 / 883,193 |
| 800 × 600 | 16.541 / 18.925 ms | 141.623 / 143.860 ms | 8.56× / 7.60× | 159,035 / 186,278 |

The Round 9 M4 capture trials fall short of 10× at both sizes. The scorecard uses the accepted Round 6 measurements. The ad hoc signed bundle provides local test measurements. The signed-release packaging check remains blocked on this host. [Mac mini M4 results](../evals/candidates/macos-m4-matched.json)

### Round 8

| Build | Verified result |
| --- | --- |
| Shared Rust core | The accepted Round 7 checkpoint holds at 102/102 contract checks. The integrated workspace passes 129/129 release tests and validates 86/86 shared fixtures. |
| Dell XPS, native Windows | 100/380 contract checks, including 57/57 deterministic fixtures, and 148/148 Rust-linked self-tests on the integrated build. The Round 8 benchmark uses 6.15 MiB of private memory at idle and encodes the 4K60 H.264/AAC fixture at 75.46 fps including MP4 finalization. |
| MacBook Pro M3, native macOS | 156/380 contract checks, including 52/57 deterministic fixtures, and 188/189 XCTests. The warm editor draws in 2.03 ms from receipt and appears on screen in 85.83 ms from request. The signed bundle uses 2,254,515 logical bytes and 2,265,088 allocated bytes. |

[Windows benchmark results](../evals/candidates/windows-native-v8.json) · [MacBook Pro M3 results](../evals/candidates/macos-rust-linked.json)

### Round 7

| Build | Verified result |
| --- | --- |
| Dell XPS, shared Rust core | 102/102 contract checks, 119/119 release tests, and 86/86 fixtures. From Round 6, median 4K blur including the clone drops from 21.570 to 14.341 ms, scroll stitching from 2.283 to 1.301 ms, and lossless 4K WebP from 3.061 to 2.764 ms. The stripped DLL is 581,120 bytes and the static library drops from 4,727,492 to 4,724,480 bytes. |
| Dell XPS, native Windows | 79/380 contract checks, up from 72/380. Rust-linked hotkeys and the command pipe are ready in a median of 56.23 ms from process launch. The same binaries pass 78/78 standalone and 124/124 Rust-linked self-tests after rerunning with the input desktop available. |
| MacBook Pro M3, native macOS | 138/380 contract checks, up from 105/380, and 178/178 live-enabled XCTest passes. Settled 60-second physical footprint is 11.58 MB (11.05 MiB) and warm editor receipt-to-draw takes 2.41 ms. CleanShot X 5.0.4 uses 34.64× the logical and 34.65× the allocated bundle space. |
| Mac mini M4, native macOS | The repeatable adaptive-PNG benchmark uses 50 timed pairs per size, with tool order alternating. The pinned run measures 31.38 ms at 1080p and 13.09 ms for an 800 × 600 region. The 1× selector crosshair now aligns to backing pixels. The plain run passes 168/168 enabled XCTests with 11 skipped. The locked-desktop live run passes 178/179, with global shortcut dispatch blocked by the locked console. ARM64 Rust passes 117/117 tests. |

The Rust tracker accepts the submission as history round 6 with 13 gains, zero regressions, and zero missing comparisons. The Dell timings are as recorded and include differences in background CPU load. Windows input readiness measures hotkey registration and command pipe startup. Visible capture feedback needs its own test. On M3, bundle size, request-to-visible editor time, and OCR timing rise from Round 6. The M4 tuning trial exceeds its limits, so the scorecard retains the earlier M4 measurements.

[Dell Rust results](../evals/candidates/rust-core.json) · [Windows results](../evals/candidates/windows-native-wave4.json) · [M3 results](../evals/candidates/macos-rust-linked.json) · [M4 results](../evals/candidates/macos-m4-matched.json)

### WinShot X 2.0.0 integration

The Windows and macOS apps both report version 2.0.0. The integration brings together the Windows native icon and Settings v2, the Mac icon and Settings v2, and the M4 adaptive lossless PNG encoder. [Settings v2 design](../contracts/settings-v2-design-spec.md)

| Dell XPS verification | Result |
| --- | --- |
| Native Windows, standalone | 71/71 checks. The x64 EXE is 0.72 MiB. |
| Native Windows, Rust-linked | 117/117 checks. The x64 EXE is 1.37 MiB. |
| Shared Rust release workspace | 119/119 tests with zero compiler warnings. The shared fixture validator passes 86/86 cases. |

Both native self-test runs check the embedded WinShot icon at 16, 32, 48, and 256 pixels and exercise all eight Settings v2 pages. The native tests run from the build output with isolated test data. [Dell and Mac integration results](../evals/candidates/winshot-x-2.0.0.json)

### macOS integration handoffs

These measurements come from the Mac handoffs for the source branches. The Dell integration repeats the Windows and shared Rust checks.

| Mac and workload | Reported result |
| --- | --- |
| MacBook Pro, Settings v2 (`bbcbe9db`) | 11.13 MiB idle memory, 0.000020% idle CPU, and 152/152 Swift tests with zero AppKit or compiler warnings. |
| Mac mini M4, post-editor memory | WinShot X uses 12.14 MiB and Shottr uses 243.00 MiB, a 20.02× difference. |
| Mac mini M4, lossless PNG (`bf8369a0`) | WinShot X captures and saves 4.5–5.3× faster than Apple Screenshot. The handoff example measures 565 KB in 21.3 ms versus 733 KB in 96.9 ms, making the WinShot X file about 23% smaller. |

### Round 6 and earlier baselines

| Build | Package size | Idle memory | Timing | Tests |
| --- | --- | --- | --- | --- |
| Windows desktop v1.7.0 | 64.388 MiB portable ZIP, 151.529 MiB expanded. 63.333 MiB MSIX, 147.531 MiB expanded. | 5.758 MiB private memory, native tray | 152.21 ms median launch to native tray readiness | 4,029 passed, 0 failed, 2 skipped. All 8 MSIX handoff checks passed. |
| Native Windows v8 | 0.660 MiB standalone and 1.309 MiB Rust-linked | 6.309 MiB standalone and 6.328 MiB Rust-linked private memory | Rust-linked hotkeys and command pipe take 5.39 ms median from app entry, or 103.18 ms median and 115.83 ms p95 from launch | 61/61 standalone and 106/106 Rust-linked self-tests, 72/380 Windows contract checks |
| macOS Round 6, M3 | 2,039,469 bytes logical and 2,052,096 bytes allocated | 11,797,272 bytes settled physical footprint | 4.25 ms from warm editor receipt to draw, 33.77 ms median warm 12-line OCR | 149/149 Swift XCTests, 79/79 Rust tests recorded in the M3 candidate, 86/86 shared fixtures, 105/380 macOS contract checks |
| Shared Rust core, Round 6 | 581,120-byte stripped Windows DLL and 669,984-byte ARM64 dylib | | See the same-machine results below | 119/119 Rust tests on Dell and 117/117 on M4, 86/86 shared fixtures on each, 102/102 Rust contract checks |

- **Windows desktop v1.7.0.** The local package verification measured five starts using the executables extracted from the candidate MSIX on an isolated hidden desktop. It also measured the managed tray directly at 537.19 ms median readiness and 95.035 MiB private memory. The two skipped tests require a live Windows input desktop. Store certification and installed Explorer activation remain pending. [Package results](../evals/candidates/windows-desktop-v1.7.0.json)
- **Native Windows v8.** The Dell XPS hidden-tray run samples 20 launches. The 65 ms median launch-to-input target remains unmet. The run times hotkey registration and pipe readiness. Visible capture feedback needs its own measurement. The source report labels these v8 timings Round 7. [v8 results](../evals/candidates/windows-native-v8.json) · [Windows conformance report](../evals/candidates/windows-native-wave4.json)
- **macOS Round 6.** The matched M3 run uses the Round 5 commit `74003c4d` as its base, plus the Round 6 macOS changes and fast PNG encoder. [M3 matched results](../evals/candidates/macos-rust-linked.json)

## Windows

The Windows runs used a Dell XPS 14 DA14260 with an Intel Core Ultra X7 358H and 16 logical processors. The portable run reports Windows 11 Pro x64 build 26300. The Native Wave 4 and Snipping Tool runs report Windows 26H2 build 26300.10253 and Intel Arc B390 graphics. The Snipping Tool baseline records driver 32.0.101.8860.

| Measurement | WinShot X v1.6.2 portable | WinShot X Native Wave 4, development | Windows Snipping Tool 11.2610.26.0 | ShareX 22.5.0 portable | `winshotx.com` 0.6.4 portable |
| --- | ---: | ---: | ---: | ---: | ---: |
| ZIP download | 66.66 MiB | — | — | 221.81 MiB | 3.64 MiB |
| Expanded ZIP contents | 151.77 MiB | — | — | 516.67 MiB | 7.63 MiB |
| Expanded main app package | — | — | 584.62 MiB | — | — |
| Single executable | — | 0.427 MiB standalone / 0.986 MiB Rust-linked | — | — | — |
| Reported ready time, median / p95 | 87.34 / 193.47 ms | 86.32 / 94.41 ms standalone, 115.10 / 138.74 ms Rust-linked | 1,054.56 / 1,997.97 ms | 2,526.72 / 4,544.76 ms | — |
| Hotkeys and command pipe ready, median / p95 | — | 65.90 / 74.79 ms standalone, 87.98 / 104.37 ms Rust-linked | — | — | — |
| Private memory at idle | 5.72 MiB | 6.30 MiB standalone / 6.35 MiB Rust-linked | 79.21 MiB with home open | 107.56 MiB | — |
| Working set at idle | 15.86 MiB | 17.91 MiB standalone / 19.14 MiB Rust-linked | 153.65 MiB with home open | 224.03 MiB | — |
| Live rectangle overlay, median / p95 | — | — | 884.97 / 1,584.64 ms | — | — |

— means the evidence has no value for that row.

- **Package size.** Expanded ZIP sizes count file bytes and exclude generated settings and shared system components. WinShot's portable files total 70.6% fewer bytes than ShareX's. Snipping Tool's main package excludes 151.83 MiB of shared frameworks and 0.11 MiB of resource splits. The benchmark also counted 147.59 MiB of expanded file entries in the separate v1.6.2 MSIX release asset. The native column measures one EXE for each build. These figures describe payloads, with disk allocation and installation overhead outside the test.
- **Launch.** The v1.6.2 host signals after settings, window, pipe and hotkey setup. Visible tray presentation and managed capture worker startup fall outside that timer. ShareX readiness uses the first observed startup log entry after its hotkey and routing setup. Native Wave 4 records both the earlier hotkey and command-pipe signal and the later hidden tray signal. Snipping Tool ends when its home window is visible and responds to Windows messages. The portable and Snipping Tool series each use 12 trials, and the native tray uses 20. The p95 is the 95th percentile. These endpoints cannot establish how long you wait for the same capture action.
- **Memory.** The portable run samples each owned app process group in settled tray mode. Native Wave 4 samples the tray after a ten-second settle. Snipping Tool keeps its home window open. Private memory and working set are separate counters, and the working set includes shared pages. The v1.6.2 runtime sample comes from the portable ZIP. The Store install needs a separate runtime test.
- **Capture.** Windows denied desktop reads in the hidden portable session. WinShot showed a fallback selector, and ShareX stopped before opening its selector. The live Snipping Tool overlay timer and hidden native composition timer cover different work. The `winshotx.com` results cover package sizes only.

[Portable measurements and method](../evals/competitors/windows-competitors.json) · [Snipping Tool measurements](../evals/competitors/windows-snipping-tool.json) · [Wave 4 comparison inputs](../evals/candidates/windows-native-wave4.json) · [Wave 4 standalone benchmark](../apps/windows-native/native-baseline-v4.json)

### Windows Waves 1–3 and the released app

| Area | What the saved evidence supports |
| --- | --- |
| Store idle memory | The v1.6.2 portable tray measured 5.72 MiB of private memory. The proposed 95.4-to-5.76 MiB Store comparison needs before-and-after runs on the installed Store package. |
| 4K encoder throughput | Native Wave 4 encoded a synthetic 4K60-target H.264/AAC workload at 82.31 fps standalone and 53.60 fps in the refreshed Rust-linked run, including MP4 finalization. The standalone run passed 20/20 headless checks and the Rust-linked run passed 21/21. The proposed 75× CPU reduction needs a matched live webcam recording test. |
| All-in-One selector | The standalone native benchmark recorded a 0.47 ms Wave 3 hidden DirectComposition commit. The proposed 25.5× faster open needs matching hotkey-to-visible-selector trials. |
| Scrolling memory | The shared core stitched the timed 960 × 720 fixture in 3.23 ms. The proposed 63% memory reduction needs matched peak-memory runs of the same scrolling workload. |

## macOS

### MacBook Pro M3 and CleanShot X 5.0.4

The Round 7 build and CleanShot X use the same Apple M3 MacBook Pro with 16 GiB and macOS 27.2.1 (26B131). Logical size counts regular-file bytes. Allocated size counts filesystem space. The apps cover different features.

| Matched measurement | WinShot X | CleanShot X | CleanShot X / WinShot X |
| --- | ---: | ---: | ---: |
| Logical app bundle | 2,221,267 bytes | 76,937,596 bytes | 34.64× |
| Allocated app bundle | 2,232,320 bytes | 77,340,672 bytes | 34.65× |
| Settled 60 s physical footprint, simultaneous run | 11,584,280 bytes | 82,904,192 bytes | 7.16× |

- The warm editor takes 2.41 ms from receipt to draw and 103.34 ms from request to visible. Warm 12-line Vision OCR takes 35.66 ms median and 40.62 ms p95, with exact results in all 20 trials.
- The H.264 hardware test feeds 240 generated 4K frames with 60 fps timestamps. It encodes all 240 with zero drops, 1.49% of one CPU core, and 56.92 fps including drain.
- The M3 candidate records 178/178 live-enabled Swift XCTests, 117/117 Rust tests, 86/86 shared fixtures, and zero compiler warnings. The scorecard counts 138/380 passing macOS contract checks. Its separate saved CleanShot X baseline gives an 18.37× footprint ratio.

[M3 matched results](../evals/candidates/macos-rust-linked.json) · [Checked-in CleanShot X results](../evals/competitors/macos-cleanshot.json)

### Mac mini M4, Shottr 1.10.0, and Apple Screenshot

The WinShot X app run uses base `74003c4d` plus the Round 6 changes on the Apple M4 Mac mini with 16 GiB and macOS 26.3 (25D125). The Shottr figures use the saved results from the same machine. Both timed capture workflows save a PNG. WinShot X writes it atomically and the Apple timing includes command startup and exit.

| Matched measurement | WinShot X | Reference | Reference / WinShot X |
| --- | ---: | ---: | ---: |
| Logical app bundle, Shottr | 2,092,061 bytes | 7,266,713 bytes | 3.47× |
| Logical main executable, Shottr | 109,904 bytes | 5,947,776 bytes | 54.12× |
| 30 s idle physical footprint, Shottr | 12,010,120 bytes | 61,817,744 bytes | 5.15× |
| 1920 × 1080 capture + PNG, live Apple median / p95 | 21.17 / 22.11 ms | 157.58 / 168.27 ms | 7.45× / 7.61× |
| 800 × 600 capture + PNG, live Apple median / p95 | 13.12 / 14.02 ms | 82.87 / 93.40 ms | 6.31× / 6.66× |

- Each workflow ran 50 timed captures per size on the same display in one desktop session. ImageIO decoded every output after timing. The earlier Kernel Lab timed capture alone. The Shottr baseline covers size and idle footprint.
- At 60 s WinShot X used 12,010,120 bytes of physical memory. The run recorded 0% idle CPU. The retained M4 Vision OCR run measured a 43.66 ms median and 46.98 ms p95, with exact results in 20/20 trials.
- The retained M4 H.264 hardware test encoded 240/240 generated 4K frames with zero drops. Burst throughput was 60.93 fps at 1.28% CPU. Paced throughput was 59.25 fps at 1.44% CPU.

[M4 matched results](../evals/candidates/macos-m4-matched.json) · [M4 capture-only lab](../evals/candidates/macos-m4-kernels-r4.json) · [Apple Screenshot results](../evals/competitors/macos-apple-screenshot.json) · [Shottr results](../evals/competitors/macos-shottr.json)

## Shared Rust core

### Dell XPS and Mac mini M4, Round 5 to Round 6

Each time is the median of three run medians for that machine and round. The Dell recorded background CPU activity in both rounds. Compare timings within each machine.

| Workload | Dell Round 5 | Dell Round 6 | M4 Round 5 | M4 Round 6 |
| --- | ---: | ---: | ---: | ---: |
| 4K blur including clone | 31.689 ms | 21.570 ms | 6.689 ms | 5.860 ms |
| 4K blur in place | 17.528 ms | 13.330 ms | 7.031 ms | 6.434 ms |
| 4K seeded mosaic including clone | 23.963 ms | 11.181 ms | 1.613 ms | 1.378 ms |
| 4K seeded mosaic in place | 3.837 ms | 3.490 ms | 0.937 ms | 0.808 ms |
| 4K source clone | 13.924 ms | 7.736 ms | 0.806 ms | 0.677 ms |
| 960 × 720 scroll stitch | 3.279 ms | 2.283 ms | 0.130 ms | 0.110 ms |
| QR decoding | 0.903 ms | 0.651 ms | 0.249 ms | 0.142 ms |
| 8 × 7 project save and reload | 0.039 ms | 0.037 ms | 0.013 ms | 0.011 ms |
| 1080p project save and reload | 8.266 ms | 5.051 ms | 1.875 ms | 0.684 ms |
| 1080p project save | 2.669 ms | 0.016 ms | 1.105 ms | 0.010 ms |
| 1080p project reload | 5.564 ms | 5.054 ms | 0.764 ms | 0.669 ms |
| 4K lossless WebP | 3.638 ms | 3.061 ms | 0.764 ms | 0.617 ms |

Rust contract coverage rises from 50/102 to 102/102. The Dell passes 119/119 release tests, up from 81/81, with 86/86 shared fixtures and zero compiler warnings. The stripped DLL is 581,120 bytes, the static library is 4,727,492 bytes, and the DLL import library is 8,888 bytes.

The M4 passes 117/117 Rust release tests and 121/121 Swift XCTests, with 86/86 shared fixtures and zero compiler warnings. The ARM64 dylib is 669,984 bytes. NEON blur matches the scalar result, and the ImageIO JPEG round trip passes.

The tracker accepts the Round 6 Rust submission as history round 5, with 66 gains, zero regressions, and zero missing comparisons. The release scorecard remains blocked on the full platform contract and scrolling checks.

[Dell Round 6 results](../evals/candidates/rust-core.json) · [M4 Round 6 results](../evals/candidates/m4-rust-core.json) · [Shared fixtures and scorecard guide](../evals/README.md)

## Feature comparison

These tables show capabilities described in the release sources and saved reviews. An unverified cell means the available evidence leaves that question open. The [feature contract](../contracts/feature-parity-evals.json) defines the tests for release parity.

### Windows tools

| Feature | WinShot X v1.6.2 | Windows Snipping Tool | ShareX 22.5.0 | `winshotx.com` 0.6.4 |
| --- | --- | --- | --- | --- |
| Price and license | Free, MIT open source | Included with Windows | Free, GPL open source | Unverified in this review |
| Local workflow | Capture, edit, read text and QR codes, and save locally. No ads, account or cloud storage. | Local capture and saves | Local capture and saves, with optional uploads | Local saves documented |
| Region, window, screen | Yes | Yes, plus freeform | Yes | Yes |
| Scrolling capture | Automatic stitching, including horizontal mode | No documented stitch mode | Scrolling window capture and stitching | Automatic vertical stitching documented |
| Annotation | Image editor, layers and editable projects | Markup, shapes and crop | Image and Photo editors | Image and video marks, backgrounds and crop |
| Blackout or other redaction | Opaque blackout in flattened export. Editable projects retain source pixels. | Quick redact for detected email addresses and phone numbers | Blur and pixelation in flattened export | Mosaic and automated masking documented. Saved output unverified. |
| Screen recording | MP4 and GIF. GPU desktop path with fallback. | Region video with audio and short GIF export | Screen recording with GPU and FFmpeg options | MP4 with separate audio tracks. Encoder path unverified. |
| Offline OCR and QR | Windows OCR and local QR decode | On-device text actions and QR interpretation | Local PaddleOCR and QR tools | Windows OCR and QR decode |
| Color picker | HEX, RGB and HSL | HEX, RGB and HSL documented | Screen picker and palette | HEX in selection loupe |
| Pin and local history | Both | Autosaved files | Both | Both documented |

The v1.6.2 desktop release can contact GitHub to check for updates. The capture tests measure app behavior and resource use, with network traffic and telemetry outside the test scope. Native Wave 4 adds a CMYK option to its prototype picker. The Rust-linked prototype also exercises the opaque-blackout PNG fixture. To share a redacted image from v1.6.2, export it as a flattened image and keep the editable `.winshot` project private.

### Mac tools

| Feature | WinShot X macOS development builds | Apple Screenshot | CleanShot X 5.0.4 | Shottr 1.10.0 |
| --- | --- | --- | --- | --- |
| Price and license | Shared core is MIT. Mac distribution is in development. | Included with macOS | Pricing and license outside the saved test | Pricing and license outside the saved test |
| Local capture | Full-display and direct region capture measured in the M4 lab | Full display, window and region. PNG workflow measured. | Unverified in the saved baseline | Unverified in the saved baseline |
| Scrolling capture | App workflow unverified | No documented stitch workflow in this review | Scrolling capture documented | Unverified in the saved baseline |
| Image editing | Visible `.winshot` project editor opens measured | Markup through the system preview | Annotation workflow documented | Editor memory measured with a 1080p PNG |
| OCR and QR | OCR checked on the M3. OCR and QR fixtures checked on the M4. | Screenshot OCR and QR workflow unverified | Text capture documented. QR unverified. | Unverified in the saved baseline |
| Screen recording | Hardware encoder fixtures | 1080p H.264 workflow measured | Screen recording and GIF documented | No MP4 or GIF screen recording in the tested version |

[Windows release feature inventory](winshot-feature-inventory.md) · [Native Windows prototype notes](../apps/windows-native/README.md) · [CleanShot X workflow review](research/2026-09-02-cleanshot-video-sweep.md)

## Reproduce These Numbers Yourself

From the repository root, check the fixture files and regenerate the scorecard from the saved JSON. The second command rewrites `evals/SCORECARD.md` and `evals/latest-scorecard.json` and reports the release decision. This step reads the recorded benchmarks without launching any apps. [Scorecard script](../evals/scorecard.py)

```text
python evals/fixture_vectors.py --check
python evals/scorecard.py
```

To rerun the native Windows and Rust measurements, use PowerShell on Windows x64 with MSVC, the Windows SDK and an x64 MSVC Rust toolchain. Close your native prototype before running its tray tests so it can register the test hotkeys. `-NoPublish` keeps the saved native baseline JSON files in place.

```powershell
cargo test --workspace --release --locked
cargo run --release --locked -p winshot-core --example microbench
cargo build --release --locked -p winshot-ffi
Get-Item .\target\release\winshot_ffi.dll | Select-Object Name,Length
.\apps\windows-native\bench-native.ps1 -NoPublish
.\apps\windows-native\bench-native.ps1 -NoPublish -RustLibrary .\target\release\winshot_ffi.lib
```

Run the Rust microbenchmark three times to repeat the recorded aggregation. The native script builds each requested variant, measures tray startup and runs the GPU and encoding probes. [Native benchmark script](../apps/windows-native/bench-native.ps1) · [Rust microbenchmark source](../crates/winshot-core/examples/microbench.rs)

You can check the portable sizes from any fresh checkout. Place the three exact release ZIPs in your current directory and run the following in PowerShell. Compare `DownloadMiB` and `ExpandedMiB` to the first two Windows rows.

```powershell
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archives = 'WinShot-win-x64.zip', 'ShareX-22.5.0-portable-x64.zip', 'winshotx-0.6.4-portable-x64.zip'
foreach ($name in $archives) {
    $file = Get-Item -LiteralPath $name
    $archive = [IO.Compression.ZipFile]::OpenRead($file.FullName)
    try {
        $expanded = ($archive.Entries | Measure-Object -Property Length -Sum).Sum
        [pscustomobject]@{
            Archive = $file.Name
            DownloadMiB = [math]::Round($file.Length / 1MB, 2)
            ExpandedMiB = [math]::Round($expanded / 1MB, 2, [MidpointRounding]::AwayFromZero)
        }
    } finally {
        $archive.Dispose()
    }
}
```

The original Windows competitor harnesses live under local `artifacts/` on the measurement machine. A fresh checkout includes the JSON inputs above. If you already have those local harnesses, these are the original commands from the repository root in Windows PowerShell. The portable harness can fetch the pinned release packages. Start the Snipping Tool run from an idle, interactive Windows session with Snipping Tool closed.

```powershell
.\artifacts\evals\windows-competitors\run-windows-bench.ps1 -Runs 12 -SettleSeconds 6 -SampleSeconds 2
.\artifacts\evals\windows-snipping-tool\run-snipping-bench.ps1 -Trials 12 -OverlayTrials 12 -SettleSeconds 6 -SampleSeconds 2
```

The repository includes the Rust-linked macOS app runner and the saved Mac results. To rerun the app benchmark on Apple Silicon, use the linked app build instructions. The saved M4 capture-lab inputs can regenerate the scorecard rows. [macOS build and benchmark instructions](../apps/macos/README.md)
