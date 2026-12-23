# WinShot

A CleanShot X-style screenshot and screen-recording tool for Windows 11. Personal
daily-driver: everything local, no cloud.

## Download

Choose [WinShot X on the Microsoft Store](https://apps.microsoft.com/detail/9PK17F2DXD2F) for automatic updates and **Edit with WinShot** directly in the Windows 11 right-click menu. The Store signs and installs the app, so you skip the unsigned installer's SmartScreen warning.

### Unsigned GitHub releases and source

[Download WinShot-Setup.exe](https://github.com/IsaiahCalvo/WinShot/releases/latest/download/WinShot-Setup.exe), get the ZIP from [GitHub Releases](https://github.com/IsaiahCalvo/WinShot/releases/latest), or [build from source](#build--run). These builds are unsigned, so Windows SmartScreen may warn you when you run them. For the top-level Windows 11 right-click command, use the Store-signed build.

## Why WinShot X (Verified Benchmarks)

WinShot X is free and MIT-licensed. The Windows v1.7.0 desktop candidate's native tray uses **5.758 MiB of private memory** at idle in local package tests. The native Windows and macOS development builds use a shared Rust core.

| Build | Measured result |
| --- | --- |
| Native Windows Round 20, Dell XPS | 311/380 contract checks, including 311/350 desktop checks (+38 over Round 19; Scrolling 15/15; Recording +13 and Settings +11 in Round 20B). Standalone (`MT-Size`) and Rust-linked (`MT-Size-Rust`) self-tests pass 217/217 and 268/268. Launch readiness drops to 186.29 ms median / 196.47 ms p95 standalone and 188.56 ms median / 206.54 ms p95 linked, with 6.30 and 6.28 MiB idle private memory at 0% CPU and 75.668 / 79.154 fps 4K60 H.264+AAC encode with zero drops. The end-to-end run records 103 passes, one Windows Share broker failure, and one cross-monitor check blocked by the single display. |
| macOS Round 20, M4 | 350/380 contract checks, including 350/350 desktop checks (100% of all non-browser native contracts and 100/100 `CFG-*` controls, +16 over Round 19). Debug and release each execute 513 XCTests with 467 passed, 46 skipped, zero failures, and zero warnings. Four new 2× Retina Settings proofs pass, and the off-console preflight blocks all 65 installed computer-use cases. The 110,640-byte executable (3.175 MiB logical bundle) holds 10.172 MiB settled 60-second idle footprint at 0.0% CPU, encodes 4K60 H.264 at 60.91 fps with zero drops at 1.68% CPU, and passes 20/20 exact 12-line Vision OCR runs. |
| Shared Rust core, Round 20 | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Native Windows Round 19, Dell XPS | 273/380 contract checks, including 273/350 desktop checks. Standalone and Rust-linked self-tests pass 214/214 and 265/265. Launch readiness p95 rises to 211.34 ms standalone and 269.02 ms linked. The end-to-end run records 92 passes, one Windows Share timeout, and one cross-monitor check blocked by the single display. |
| macOS Round 19, M4 | 334/380 contract checks, including 334/350 desktop checks. Debug and release each pass 456 of 502 XCTests with 46 skipped and zero failures. The Quick Access slide-out timing test now passes. All 13 new live tests pass. The off-console preflight blocks all 65 installed computer-use cases. The diagnostic bundle grows and idle memory falls to 10.172 MiB. |
| Shared Rust core, Round 19 | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Native Windows Round 18, Dell XPS | 253/380 contract checks, including 253/350 desktop checks. Standalone and Rust-linked self-tests pass 214/214 and 265/265. Launch readiness p95 is 205.27 ms standalone and 209.34 ms linked. The end-to-end run records 79 passes, one Windows Share failure, and one cross-monitor check blocked by the single display. |
| macOS Round 18, M4 | 301/380 contract checks, including 301/350 desktop checks. Debug and release each pass 326 XCTests with 32 skipped and one failure in a Quick Access slide-out timing test. All 12 new live tests pass. The off-console preflight blocks all 65 installed computer-use cases. The ad hoc signed bundle and idle memory are larger than in Round 17. |
| Shared Rust core, Round 18 | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded Mac mini M4 run passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Native Windows Round 17, Dell XPS | 241/380 contract checks, including 241/350 desktop checks. Standalone and Rust-linked self-tests pass 210/210 and 261/261. Linked median launch readiness rises from 116.63 to 261.13 ms. Linked 4K60 encode throughput drops from 75.041 to 38.606 fps with zero drops. The end-to-end run records 70 passes, one Windows Share timeout, and one blocked cross-monitor check. |
| macOS Round 17, M4 | 287/380 contract checks, including 287/350 desktop checks. Debug and release each pass 320 of 338 XCTests with 18 skipped. The ad hoc signed bundle shrinks by 28,023 logical bytes. The idle memory target remains open, and the off-console preflight blocks all 65 installed computer-use cases. |
| Shared Rust core, Round 17 | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded M4 run passes 127/127. Both validate 86/86 shared fixtures with zero compiler warnings. |
| Native Windows Round 16, Dell XPS | 231/380 contract checks, including 231/350 desktop checks. Standalone and Rust-linked self-tests pass 210/210 and 261/261. Linked median launch readiness drops from 201.42 to 116.63 ms, and encode CPU drops from 31.208% to 15.633% of one core. The linked build encodes a generated 120-frame 4K60 H.264/AAC clip at 75.041 fps with zero drops. One of 62 end-to-end cases fails on a Windows Share timeout. |
| macOS Round 16, M4 | 286/380 contract checks, including 286/350 desktop checks. Debug and release each pass 316 of 332 XCTests with 16 skipped. The ad hoc signed bundle grows by 83,344 logical bytes, and settled idle footprint drops from 10.172 to 10.126 MiB. The off-console preflight blocks all 65 installed computer-use cases. |
| Shared Rust core, Round 16 | 102/102 contract checks. The merged Dell workspace passes 129/129 release tests, and the recorded M4 run passes 127/127. Both validate 86/86 shared fixtures with zero compiler warnings. |
| Native Windows Round 15, Dell XPS | 221/380 contract checks, including 221/350 desktop checks. Standalone and Rust-linked self-tests pass 207/207 and 258/258. Over 20 launches, the linked build reaches input readiness in a median of 201.42 ms. It encodes a generated 120-frame 4K60 H.264/AAC clip at 77.316 fps with zero drops. One of 56 end-to-end cases fails on a Windows Share timeout. |
| macOS Round 15, M4 | 285/380 contract checks, including 285/350 desktop checks. Debug and release each pass 295 of 313 XCTests with 18 skipped. An ad hoc signed diagnostic build settles at 10.17 MiB of idle physical footprint. The earlier installed computer-use run stops at off-console preflight. |
| Shared Rust core, Round 15 | 102/102 contract checks. The unified Dell workspace passes 129/129 release tests, and the recorded M4 run passes 127/127. Both validate 86/86 shared fixtures with zero compiler warnings. |
| Native Windows Round 14, Dell XPS | 211/380 contract checks, 206/206 standalone self-tests, and 257/257 Rust-linked self-tests. Over 20 launches, the linked build reaches input readiness in a median of 130.499 ms. It encodes a 120-frame 4K60 H.264/AAC clip at 48.3 fps with zero drops, down from 85.015 fps in Round 13. The end-to-end run records 50 passes and one failure on a Windows Share timeout. |
| macOS Round 14, M4 | 269/380 contract checks. In 50 alternating pairs per size, Apple Screenshot takes 13.23× as long at the median to capture and save a 1080p PNG and 13.98× as long for an 800 × 600 PNG. The live release suite records one recorder failure at 52.989132 fps against 60 ± 3 fps. The off-console computer-use preflight blocks. |
| Shared Rust core, Round 14 | 102/102 contract checks. The Dell passes 129/129 release tests and the Mac mini M4 passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Native Windows Round 13, Dell XPS | 209/380 contract checks, 203/203 standalone self-tests, and 254/254 Rust-linked self-tests. The linked build reaches input readiness in a median of 144.3949 ms over 20 launches and encodes a 120-frame 4K60 H.264/AAC clip at 85.015 fps with zero drops. Both are slower than Round 12. The end-to-end run records 50 passes and one failure on Windows Open With and Share timeouts. |
| macOS Round 13, M4 | 253/380 contract checks. In 50 alternating pairs per size, Apple Screenshot takes 9.88× as long at the median to capture and save a 1080p PNG and 13.20× as long for an 800 × 600 PNG. The live release suite records one recorder failure at 55.372944 fps against 60 ± 3 fps, and the off-console computer-use preflight blocks. |
| Shared Rust core, Round 13 | 102/102 contract checks. The Dell passes 129/129 release tests and the Mac mini M4 passes 127/127. Both validate 86/86 shared fixtures and report zero compiler warnings. |
| Native Windows Round 12, Dell XPS | 205/380 contract checks, 202/202 standalone self-tests, and 253/253 Rust-linked self-tests. The linked build reaches input readiness in a median of 43.54 ms and encodes a 4K60 H.264/AAC test clip at 90.508 fps with zero drops. |
| macOS Round 12, M3 | 249/380 contract checks and 261 of 275 XCTests passed with 14 skipped. The warm editor takes 5.00 ms from receipt to draw and 110.58 ms from request to on-screen display. The saved CleanShot X reference uses 18.08× the settled footprint. |
| macOS Round 12, M4 | In 50 alternating pairs per size, Apple Screenshot takes 10.45× as long at the median to capture and save a 1080p PNG and 11.50× as long for an 800 × 600 PNG, using a fresh run of the retained build. |
| Shared Rust core, Round 12 | The accepted checkpoint holds at 102/102 contract checks. The Dell passes 129/129 release tests and both ARM64 Macs pass 127/127. All three hosts validate 86/86 shared fixtures. |
| Native Windows Round 11, Dell XPS | 175/380 contract checks, 172/172 standalone self-tests, and 223/223 Rust-linked self-tests. The linked build reaches input readiness in a median of 64.01 ms and encodes a 4K60 H.264/AAC test clip at 73.758 fps with zero drops. Linked executable size and encode CPU both rise from Round 10. |
| macOS Round 11, M3 | 232/380 contract checks, including all 69 editor checks. The default suite passes 246 of 260 XCTests with 14 skipped. The saved CleanShot X reference uses 18.06× the settled footprint. Compared with Round 10, settled footprint rises and the editor takes longer to appear on screen. |
| macOS Round 11, M4 | In 50 alternating pairs, Apple Screenshot takes 10.54× as long at the median and 10.02× as long at p95 to capture and save an 800 × 600 region PNG. |
| Shared Rust core, Round 11 | The accepted checkpoint holds at 102/102 contract checks. The merged Dell workspace passes 129/129 release tests and 86/86 shared fixtures. |
| Native Windows Round 10, Dell XPS | 145/380 contract checks, 57/57 deterministic fixtures, and 193/193 Rust-linked self-tests. The linked build reaches input readiness in a median of 78.17 ms and encodes the 4K60 H.264/AAC fixture at 72.35 fps with zero drops. |
| macOS Round 10, M3 | 215/380 contract checks, 57/57 deterministic fixtures, and 231 of 245 XCTests passed with 14 skipped. Warm OCR takes a median of 35.68 ms. The saved CleanShot X reference uses 18.16× the settled footprint. |
| macOS Round 10, M4 | In 50 alternating pairs per size, Apple Screenshot takes 5.54× as long to capture and save a 1080p PNG and 8.70× as long for an 800 × 600 region, using medians. The ad hoc signed build uses 10.20 MiB at 30 seconds idle. |
| Shared Rust core, Round 10 | The accepted checkpoint holds at 102/102 contract checks. The integrated Dell workspace passes 129/129 release tests and 86/86 shared fixtures. |
| Native Windows Round 9, Dell XPS | 114/380 contract checks, 57/57 deterministic fixtures, and 163/163 Rust-linked self-tests. The Rust-linked build uses 6.156 MiB of idle private memory and encodes the 4K60 H.264/AAC fixture at 78.42 fps with zero drops. |
| macOS Round 9, M3 | 177/380 contract checks, 57/57 deterministic fixtures, and 207/208 XCTests with one skipped. Warm OCR takes a median of 37.50 ms. CleanShot X uses 16.10× the settled physical footprint in the simultaneous run. |
| macOS Round 9, M4 | In 50 alternating pairs per size, Apple Screenshot takes 5.30× as long to capture and save a 1080p PNG and 8.56× as long for an 800 × 600 region, using medians. The ad hoc signed build uses 10.25 MiB at 30 seconds idle. |
| Shared Rust core, Round 9 | The accepted checkpoint stays at 102/102 contract checks. The integrated Windows workspace passes 129/129 release tests and 86/86 shared fixtures. |
| Native Windows Round 8, Dell XPS | 100/380 contract checks, including 57/57 deterministic fixtures, and 148/148 Rust-linked self-tests on the integrated build. The Round 8 benchmark uses 6.15 MiB of private memory at idle and encodes the 4K60 H.264/AAC fixture at 75.46 fps. |
| macOS Round 8, M3 | 156/380 contract checks, including 52/57 deterministic fixtures, and 188/189 XCTests. The warm editor takes 2.03 ms from receipt to draw and 85.83 ms from request to on-screen display. |
| WinShot X 2.0.0, Dell XPS | 1.37 MiB Rust-linked EXE with the WinShot icon. The Dell passes 117/117 Rust-linked checks, 71/71 standalone checks, 119/119 Rust release tests, and 86/86 shared fixtures. |
| WinShot X Settings v2, MacBook Pro | The Mac handoff reports 11.13 MiB idle memory, 0.000020% idle CPU, and 152/152 Swift tests. |
| Windows desktop v1.7.0 | 64.388 MiB portable ZIP and 63.333 MiB MSIX. The native tray is ready in a median of 152.21 ms. The desktop suite passes 4,029 tests with 2 skipped. |
| Native Windows Round 7, Dell XPS | A 1.37 MiB Rust-linked EXE. From launch, hotkeys and the command pipe are ready in a median of 56.23 ms. With the input desktop available, 78/78 standalone and 124/124 Rust-linked self-tests pass. Windows passes 79/380 contract checks. |
| macOS Round 7, M3 | 178/178 live-enabled XCTests and 138/380 macOS contract checks. The signed bundle uses 2,221,267 logical bytes and 2,232,320 allocated bytes. The settled 60-second footprint is 11.05 MiB. The warm editor takes 2.41 ms from receipt to draw. |
| Shared Rust core, Round 7 | 102/102 contract checks. The Dell passes 119/119 Rust tests and 86/86 shared fixtures. Median 4K blur including the clone drops from 21.570 to 14.341 ms, and scroll stitching drops from 2.283 to 1.301 ms. The stripped Windows DLL is 581,120 bytes. |
| macOS Round 7, M4 | The adaptive-PNG benchmark uses 50 timed pairs per size. The 1× crosshair fix passes its contrast check. Plain XCTest passes 168/168 enabled checks with 11 skipped. The locked-desktop run passes 178/179, with the shortcut dispatch check blocked. ARM64 Rust passes 117/117 tests. |

Round 20 adds 38 passing Windows contract checks and 16 passing macOS checks, reaching 350/350 native macOS desktop contracts and 311/350 native Windows desktop contracts. Release qualification still requires full app conformance and scrolling quality checks. [Benchmark methods and limits](docs/benchmarks.md#round-20)

### Same-machine macOS comparisons

| Reference | Measured result |
| --- | --- |
| Shottr, M4 post-editor memory | The M4 handoff reports 12.14 MiB for WinShot X and 243.00 MiB for Shottr, a 20.02× difference. |
| Apple Screenshot, M4 lossless PNG | The M4 handoff reports 4.5–5.3× faster capture and save. One sample is 565 KB in 21.3 ms versus Apple's 733 KB in 96.9 ms, a 23% smaller file. |
| CleanShot X 5.0.4, M3 | CleanShot X uses 34.64× the logical and 34.65× the allocated Round 7 bundle space. In the simultaneous idle run its settled physical footprint is 7.16× the WinShot X result. |
| Shottr 1.10.0, M4 Round 6 | Shottr uses 3.47× the logical bundle space, 54.12× the logical main executable size, and 5.15× the 30-second idle physical footprint. |
| Apple Screenshot, M4 Round 6 | WinShot X captures and saves a PNG 7.45× faster at 1080p and 6.31× faster for an 800 × 600 region, using the live Apple command medians. |

### Earlier Windows peer benchmarks

| Compared with | WinShot X v1.6.2 | What we measured |
| --- | --- | --- |
| ShareX 22.5.0 | 151.77 vs 516.67 MiB | Expanded Windows portable ZIPs. WinShot was 70.6% smaller. |
| Windows Snipping Tool | 5.72 vs 79.21 MiB | Private memory for the WinShot portable tray and the open Snipping Tool home window, two different idle states. |
| `winshotx.com` 0.6.4 | 151.77 vs 7.63 MiB | Expanded Windows portable ZIPs. The v0.6.4 ZIP expanded to the smaller footprint. |

[Benchmarks and test methods](docs/benchmarks.md) · [Saved results and qualification status](evals/SCORECARD.md)

## Features

- **Region / window / fullscreen capture** — `Ctrl+Shift+1` opens a frozen-screen
  selector (drag a region, or click a highlighted window), `Ctrl+Shift+2` grabs
  every monitor at once.
- **Quick-actions overlay** — every capture pops a floating thumbnail bottom-right
  with Copy / Save / Edit / Pin / OCR.
- **Annotation editor** — arrow, line, rectangle, ellipse, freehand, highlighter,
  text, numbered steps, crop, undo and redo, and exports at source resolution.
- **Shottr-style conceal and erase tools** in the Windows WPF and Native editors
  and on macOS. **Blur** softens a region with eight strength settings. **Blur
  Text** blurs recognized text. **Pixelate** obscures a region with blocks, and
  **Blackout** covers it with solid black. **Erase** fills a selection using the
  surrounding image. **Erase Text** fills only the recognized text areas.
- **Pin to screen** — float any capture always-on-top; wheel to resize,
  Ctrl+wheel for opacity, double-click to close.
- **Screen recording** — `Ctrl+Shift+3`, MP4 (H.264, optional mic) or GIF;
  press the hotkey again or use the control bar to stop.
- **OCR** — `Ctrl+Shift+4`, select a region, text lands on the clipboard
  (Windows' built-in offline OCR).
- **Screen color picker** — `Alt+C` or **Pick screen color** in the tray. Preview the color and HEX value under the pointer, then tap `Alt` to swap the crosshair for a rectangular pixel grid. Copy HEX, RGB, or HSL, and reopen up to eight recent colors after restarting WinShot.
  Click a pixel or press Enter to copy its hex value. You can change the shortcut in Settings.
- **Scrolling capture** — `Ctrl+Shift+5`, select a region, WinShot auto-scrolls
  and stitches the page into one tall image.
- **Browser capture extension** — local-first visible, full-page, selection, and
  exact scrolling-element capture with tile-backed output beyond 32K. See
  [browser-extension/README.md](browser-extension/README.md).
- **History** — every capture auto-saved locally (default cap 200), browsable
  from the tray menu.
- **Settings** — hotkeys, save folder, formats, FPS, launch-at-startup.

## Build & run

```powershell
dotnet build src\WinShot\WinShot.csproj -c Release
src\WinShot\bin\x64\Release\net8.0-windows\win-x64\WinShot.exe
```

WinShot targets Windows x64. Run `./tools/run-tests.ps1` to test on a hidden desktop.

See [CHANGELOG.md](CHANGELOG.md) for changes and [GitHub releases](https://github.com/IsaiahCalvo/WinShot/releases) for installers.

Settings live in `%APPDATA%\WinShot\settings.json`; history and logs in
`%LOCALAPPDATA%\WinShot\`. The app is tray-only — look for the blue circle icon.

## Design

See [docs/specs/2026-06-12-winshot-design.md](docs/specs/2026-06-12-winshot-design.md).

## License

Copyright © 2026 Kal Voe.

WinShot is open source under the [MIT License](LICENSE).

See the [desktop notices](THIRD_PARTY_NOTICES.md) and
[browser extension notices](browser-extension/THIRD_PARTY_NOTICES.md)
for third-party credits and licenses.
