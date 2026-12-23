# WinShot X listing and release copy

## Microsoft Store description

```text
WinShot X is a free, open-source screenshot and screen recording app for Windows 11. Use a shortcut to capture a region, a window or a display, then copy, save, pin or edit the result from a floating preview.

Capture long pages with scrolling capture. Mark up screenshots with arrows, text, shapes, numbered steps and callouts. Use opaque blackout to cover sensitive details, then export a flattened image to share. Keep the editable project if you want to revise your marks later.

Record to MP4 or GIF and trim clips in WinShot. Supported setups can use GPU desktop capture for recording. You can also record with audio or add a webcam overlay to an MP4.

Copy text and read QR codes on your device. Pick a screen color and copy its HEX, RGB or HSL value. WinShot keeps your captures and history on your device. There are no ads, and you can use the capture and editing tools without a WinShot account or cloud storage.
```

## Microsoft Store What's New

```text
WinShot X v1.6.2

- WinShot is available under the MIT License.
- You can read the bundled licenses and software credits in Settings under About.
```

## Microsoft Store feature bullets

```text
- Capture from a keyboard shortcut while WinShot waits in your system tray.
- Stitch long pages and windows into one image with scrolling capture.
- Annotate screenshots, save editable projects and export flattened images with opaque blackout.
- Record MP4 or GIF, use GPU desktop capture on supported setups and trim your recording in WinShot.
- Copy text and decode QR codes offline. Copy screen colors as HEX, RGB or HSL.
- Pin captures on screen and find them again in local history.
```

The 5.72 MiB memory result belongs to the released portable build. A Store-specific memory claim needs a measurement of the installed Store package. CMYK appears in the native development picker after v1.6.2. The release editor's opaque blackout covers pixels in a flattened export. The editable project keeps the original image so you can revise it. [Windows benchmarks and methods](benchmarks.md#windows)

## GitHub release notes comparison block

### Windows v1.6.2 portable benchmarks

On a Dell XPS 14, the v1.6.2 portable release used 5.72 MiB of private memory at idle. ShareX 22.5.0 used 107.56 MiB in the same settled tray test. Windows Snipping Tool 11.2610.26.0 used 79.21 MiB with its home window open, a different idle state.

| Expanded Windows x64 portable files | Size |
| --- | ---: |
| WinShot X v1.6.2 | 151.77 MiB |
| ShareX 22.5.0 | 516.67 MiB |
| `winshotx.com` 0.6.4 | 7.63 MiB |

### Hill-Climb Round 20 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Dell XPS native Windows | 311/380 contract checks, including 311/350 desktop checks, up 38 from Round 19 (Scrolling 15/15; Recording +13 and Settings +11 in Round 20B). Standalone (`MT-Size`) and Rust-linked (`MT-Size-Rust`) self-tests pass 217/217 and 268/268. The end-to-end run records 103 passes, one Windows Share broker failure, and one cross-monitor check blocked by the single display. Launch readiness drops to 186.29 ms median / 196.47 ms p95 standalone and 188.56 ms median / 206.54 ms p95 linked. 4K60 H.264+AAC encode reaches 75.668 and 79.154 fps (24.736% linked CPU) with zero drops. Idle private memory is 6.30 and 6.28 MiB at 0% CPU, and executables are 1,536,512 and 2,247,168 bytes. |
| Mac mini M4 | 350/380 contract checks, including 350/350 desktop checks (100% of all non-browser native contracts and 100/100 `CFG-*` controls), up 16 from Round 19. Debug and release each execute 513 XCTests (467 passed, 46 skipped, zero failures, zero warnings). Four new 2× Retina Settings proofs pass visual review, and the off-console preflight blocks all 65 installed computer-use cases. The 110,640-byte executable and 3.175 MiB logical bundle hold 10.172 MiB settled 60-second idle footprint at 0.0% CPU, encode 4K60 H.264 at 60.91 fps with zero drops at 1.68% CPU, and pass 20/20 exact 12-line Vision OCR runs. |

These figures describe development builds. The released Microsoft Store listing uses its own package and feature scope. [Round 20 benchmark methods and limits](benchmarks.md#round-20)

### Hill-Climb Round 19 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Dell XPS native Windows | 273/380 contract checks, including 273/350 desktop checks, up 20 from Round 18. Standalone and Rust-linked self-tests pass 214/214 and 265/265. The end-to-end run records 92 passes, one Windows Share timeout, and one cross-monitor check blocked by the single display. Launch readiness p95 rises to 211.34 and 269.02 ms. The 4K60 encode slows to 69.469 and 76.740 fps with zero drops. Idle private memory falls to 6.59 and 6.58 MB at 0% CPU. The executables grow to 1,535,488 and 2,242,048 bytes. |
| Mac mini M4 | 334/380 contract checks, including 334/350 desktop checks, up 33 from Round 18. Debug and release each pass 456 of 502 XCTests with 46 skipped, zero failures, and zero compiler or AppKit layout warnings. The Quick Access timing test and all 13 new live tests pass. The visual review covers 20 Retina PNGs at 2×. The off-console preflight blocks all 65 installed computer-use cases. The ad hoc signed diagnostic bundle grows to 3,296,281 logical bytes. Idle memory falls to 10.172 MiB at 0.0% CPU after 60 seconds. |

These figures describe development builds. The released Microsoft Store listing uses its own package and feature scope. [Round 19 benchmark methods and limits](benchmarks.md#round-19)

### Hill-Climb Round 18 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Dell XPS native Windows | 253/380 contract checks, including 253/350 desktop checks. Standalone and Rust-linked self-tests pass 214/214 and 265/265. Launch readiness p95 is 205.27 ms standalone and 209.34 ms linked. The end-to-end run records 79 passes, one Windows Share failure, and one cross-monitor check blocked by the single display. Idle private memory is 6.62 MB standalone and 6.61 MB linked at 0% CPU. The 4K60 encode runs at 75.1 and 78.9 fps with zero drops. The executables grow to 1,519,104 and 2,226,688 bytes. |
| Mac mini M4 | 301/380 contract checks, including 301/350 desktop checks. Debug and release each pass 326 XCTests with 32 skipped and one failure in a Quick Access slide-out timing test. All 12 new live tests pass. The off-console preflight blocks all 65 installed computer-use cases. The ad hoc signed bundle uses 2,927,081 logical bytes and 10.49 MiB at idle, both above Round 17. |

These figures describe development builds. The released Microsoft Store listing uses its own package and feature scope. [Round 18 benchmark methods and limits](benchmarks.md#round-18)

### Hill-Climb Round 17 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures with zero compiler warnings. |
| Dell XPS native Windows | 241/380 contract checks, including 241/350 desktop checks. Standalone and Rust-linked self-tests pass 210/210 and 261/261. Linked median launch readiness rises from 116.63 to 261.13 ms. Linked 4K60 encode throughput drops from 75.041 to 38.606 fps with zero drops. The end-to-end run records 70 passes, one Windows Share timeout, and one blocked cross-monitor check. |
| Mac mini M4 | 287/380 contract checks, including 287/350 desktop checks. Debug and release each pass 320 of 338 XCTests with 18 skipped. The ad hoc signed bundle shrinks by 28,023 logical bytes. The idle memory gate remains blocked, and the off-console preflight blocks all 65 installed computer-use cases. |

These figures describe development builds. The released Microsoft Store listing uses its own package and feature scope. [Round 17 benchmark methods and limits](benchmarks.md#round-17)

### Hill-Climb Round 16 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures with zero compiler warnings. |
| Dell XPS native Windows | 231/380 contract checks, including 231/350 desktop checks. Standalone and Rust-linked self-tests pass 210/210 and 261/261. Linked median launch readiness drops from 201.42 to 116.63 ms, and encode CPU drops from 31.208% to 15.633% of one core. The linked build encodes at 75.041 fps with zero drops, down from 77.316 fps. The end-to-end run passes 61 of 62 cases, with one Windows Share timeout. |
| Mac mini M4 | 286/380 contract checks, including 286/350 desktop checks. Debug and release each pass 316 of 332 XCTests with 16 skipped. The ad hoc signed bundle grows by 83,344 logical bytes, and settled idle footprint drops from 10.172 to 10.126 MiB. The off-console preflight blocks all 65 installed computer-use cases. |

These figures describe development builds. The released Microsoft Store listing uses its own package and feature scope. [Round 16 benchmark methods and limits](benchmarks.md#round-16)

### Hill-Climb Round 15 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The unified Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures with zero compiler warnings. |
| Dell XPS native Windows | 221/380 contract checks, including 221/350 desktop checks. Standalone and Rust-linked self-tests pass 207/207 and 258/258. The linked build reaches input readiness in a median of 201.42 ms over 20 launches and encodes a generated 120-frame 4K60 H.264/AAC clip at 77.316 fps with zero drops. The end-to-end run passes 55 of 56 cases, with one Windows Share timeout. |
| Mac mini M4 | 285/380 contract checks, including 285/350 desktop checks. Debug and release each pass 295 of 313 XCTests with 18 skipped. An ad hoc signed diagnostic build settles at 10.17 MiB of idle physical footprint. The earlier installed computer-use run stops at off-console preflight. |

These figures describe development builds. The released Microsoft Store listing uses its own package and feature scope. [Round 15 benchmark methods and limits](benchmarks.md#round-15)

### Hill-Climb Round 14 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The Dell passes 129/129 release tests and the Mac mini M4 passes 127/127. Both validate 86/86 shared fixtures and report zero Rust compiler warnings. |
| Dell XPS native Windows | 211/380 contract checks, 206/206 standalone self-tests, and 257/257 Rust-linked self-tests. The linked build reaches input readiness in a median of 130.499 ms over 20 launches and encodes a 120-frame 4K60 H.264/AAC clip at 48.3 fps with zero drops, down from 85.015 fps in Round 13. The end-to-end run records 50 passes and one failure on a Windows Share timeout. |
| Mac mini M4 | 269/380 macOS contract checks. In 50 alternating pairs per size, Apple Screenshot takes 13.23× as long at the median and 6.37× at p95 to capture and save a 1080p PNG. For 800 × 600, the ratios are 13.98× and 5.27×. The live release suite records one recorder failure at 52.989132 fps against 60 ± 3 fps. The off-console computer-use preflight blocks. |

[Round 14 benchmark methods and limits](benchmarks.md#round-14)

### Hill-Climb Round 13 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks. The Dell passes 129/129 release tests and the Mac mini M4 passes 127/127. Both validate 86/86 shared fixtures and report zero Rust compiler warnings. |
| Dell XPS native Windows | 209/380 contract checks, 203/203 standalone self-tests, and 254/254 Rust-linked self-tests. The linked build reaches input readiness in a median of 144.3949 ms over 20 launches and encodes a 120-frame 4K60 H.264/AAC clip at 85.015 fps with zero drops. Both are slower than Round 12. The end-to-end run records 50 passes and one failure on Windows Open With and Share timeouts. |
| Mac mini M4 | 253/380 macOS contract checks. In 50 alternating pairs per size, Apple Screenshot takes 9.88× as long at the median and 5.52× at p95 to capture and save a 1080p PNG. For 800 × 600, the ratios are 13.20× and 4.35×. The live release suite records one recorder failure at 55.372944 fps against 60 ± 3 fps, and the off-console computer-use preflight blocks. |

[Round 13 benchmark methods and limits](benchmarks.md#round-13)

### Hill-Climb Round 12 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks at the accepted checkpoint, with 129/129 release tests on the Dell and 127/127 on each ARM64 Mac. All three hosts validate 86/86 shared fixtures. The Dell and M4 Rust runs report zero compiler warnings. |
| Dell XPS native Windows | 205/380 contract checks, including all 69 editor checks and all 57 deterministic fixtures. The Rust-linked build passes 253/253 self-tests, reaches input readiness in a median of 43.54 ms, and encodes the 4K60 H.264/AAC fixture at 90.508 fps with zero drops. |
| MacBook Pro M3 | 249/380 contract checks, including all 69 editor checks and all 57 deterministic fixtures. The default suite passes 261 of 275 XCTests with 14 skipped. The saved CleanShot X reference uses 18.08× the settled footprint. The warm editor takes 110.58 ms to appear on screen. |
| Mac mini M4 | In 50 alternating pairs per size, Apple Screenshot takes 10.45× as long at the median and 8.75× as long at p95 to capture and save a 1080p PNG. At 800 × 600, the ratios are 11.50× and 7.38×. These figures use a fresh run of the retained build. |

[Round 12 benchmark methods and limits](benchmarks.md#round-12)

### Hill-Climb Round 11 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks at the accepted checkpoint, with 129/129 release tests and 86/86 shared fixtures on the merged Dell workspace. |
| Dell XPS native Windows | 175/380 contract checks and 223/223 Rust-linked self-tests. The linked build takes 64.01 ms to reach input readiness at the median and encodes the 4K60 H.264/AAC fixture at 73.758 fps with zero drops. Compared with Round 10, linked executable size rises to 1.670 MiB and encode CPU rises to 20.168% of one core. |
| MacBook Pro M3 | 232/380 contract checks, including all 69 editor checks. The default suite passes 246 of 260 XCTests with 14 skipped. The saved CleanShot X reference uses 18.06× the settled footprint. Compared with Round 10, settled footprint rises to 11.235 MiB and the editor takes 130.71 ms to appear on screen. |
| Mac mini M4 | In 50 alternating pairs per size, Apple Screenshot takes 10.54× as long at the median and 10.02× as long at p95 to capture and save an 800 × 600 region PNG. At 1080p, the ratios are 6.47× and 4.99×. |

[Round 11 benchmark methods and limits](benchmarks.md#round-11)

### Hill-Climb Round 10 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks at the accepted checkpoint, with 129/129 release tests and 86/86 shared fixtures on the integrated Dell workspace. |
| Dell XPS native Windows | 145/380 contract checks, 57/57 deterministic fixtures, and 193/193 Rust-linked self-tests. Median launch-to-inputs-ready is 78.17 ms. The 4K60 H.264/AAC fixture encodes at 72.35 fps with 5.65% CPU and zero dropped frames. |
| MacBook Pro M3 | 215/380 contract checks and 57/57 deterministic fixtures. The default suite passes 231 of 245 XCTests with 14 skipped. Warm OCR takes a median of 35.68 ms. The saved CleanShot X reference uses 18.16× the settled footprint. |
| Mac mini M4 | In 50 alternating pairs per size, Apple Screenshot takes 5.54× as long to capture and save a 1080p PNG and 8.70× as long for an 800 × 600 region, using medians. The 10.20 MiB idle sample comes from an ad hoc signed development build. |

[Round 10 benchmark methods and limits](benchmarks.md#round-10)

### Hill-Climb Round 9 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks at the accepted Round 7 checkpoint, with 129/129 release tests and 86/86 shared fixtures on the integrated Windows workspace. |
| Dell XPS native Windows | 114/380 contract checks, 57/57 deterministic fixtures, and 163/163 Rust-linked self-tests. The Rust-linked build encodes the 4K60 H.264/AAC fixture at 78.42 fps without drops. It uses 6.156 MiB of private memory at idle, and inputs are ready in a median of 120.15 ms from launch. |
| MacBook Pro M3 | 177/380 contract checks, 57/57 deterministic fixtures, and 207/208 XCTests with one skipped. Warm 12-line OCR takes a median of 37.50 ms. CleanShot X uses 16.10× the settled physical footprint in the simultaneous run. |
| Mac mini M4 | In 50 alternating pairs per size, Apple Screenshot takes 5.30× as long to capture and save a 1080p PNG and 8.56× as long for an 800 × 600 region, using medians. The 10.25 MiB idle sample comes from an ad hoc signed development build. |

[Round 9 benchmark methods and limits](benchmarks.md#round-9)

### Hill-Climb Round 8 development benchmarks

| Build | Recorded result |
| --- | --- |
| Shared Rust core | 102/102 contract checks at the accepted Round 7 checkpoint, with 86/86 shared fixtures on the integrated tree. |
| Dell XPS native Windows | 100/380 contract checks, including 57/57 deterministic fixtures, and 148/148 Rust-linked self-tests on the integrated build. The Round 8 benchmark records 6.15 MiB of private memory at idle and 75.46 fps for 4K60 H.264/AAC encoding. |
| MacBook Pro M3 | 156/380 contract checks, including 52/57 deterministic fixtures, and 188/189 XCTests. The warm editor draws in 2.03 ms from receipt and appears on screen in 85.83 ms from request. |

### Hill-Climb Round 7 development benchmarks

| Build | Recorded result |
| --- | --- |
| Dell XPS shared Rust core | 102/102 Rust contract checks, 119/119 Rust tests, and 86/86 shared fixtures. Median 4K blur including the clone drops from 21.570 to 14.341 ms, and 960 × 720 scroll stitching drops from 2.283 to 1.301 ms. |
| Dell XPS native Windows | 79/380 contract checks, 78/78 standalone and 124/124 Rust-linked self-tests. Rust-linked hotkeys and the command pipe are ready in a median of 56.23 ms from launch. |
| MacBook Pro M3 | 138/380 macOS contract checks and 178/178 live-enabled XCTests. Settled 60-second footprint is 11.05 MiB. The warm editor draws in 2.41 ms from receipt. |
| Mac mini M4 | 117/117 ARM64 Rust tests. The adaptive-PNG benchmark uses 50 pairs per size. The 1× crosshair fix passes its contrast check. Plain XCTest passes 168/168 enabled checks, with 11 skipped. The locked-desktop run passes 178/179, with the shortcut dispatch check blocked. |

These figures describe development builds. Windows and macOS still have open release checks. The Store copy above describes the v1.6.2 release. [Benchmark guide](benchmarks.md)

## Mac direct download and Homebrew README blurb

WinShot X for macOS is in development. On the same MacBook Pro M3, CleanShot X 5.0.4 uses 34.64× the logical and 34.65× the allocated space of the signed Round 7 WinShot X bundle (2,221,267 and 2,232,320 bytes). In the simultaneous idle run, CleanShot X uses 7.16× the settled physical memory.

In the retained Round 6 Mac mini M4 measurements, Shottr 1.10.0 uses 3.47× the logical bundle size, 54.12× the logical executable size, and 5.15× the physical memory after 30 seconds idle. WinShot X captures and saves a PNG 7.45× faster at 1080p and 6.31× faster for an 800 × 600 region against live Apple `screencapture`, using median times. App feature coverage varies.

Direct download and Homebrew install instructions will follow when a Mac release is available.

[macOS benchmark methods](benchmarks.md#macos) · [Saved scorecard](../evals/SCORECARD.md)
