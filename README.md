# WinShot

A CleanShot X-style screenshot and screen-recording tool for Windows 11. Personal
daily-driver: everything local, no cloud.

## Download

[![Download WinShot X from the Microsoft Store](https://img.shields.io/badge/Download_WinShot_X-Microsoft_Store-0067B8?style=for-the-badge&logo=windows)](https://apps.microsoft.com/detail/9PK17F2DXD2F?hl=en-us&gl=US)

Choose [WinShot X on the Microsoft Store](https://apps.microsoft.com/detail/9PK17F2DXD2F?hl=en-us&gl=US) for automatic updates and **Edit with WinShot** directly in the Windows 11 right-click menu. The Store signs and installs the app, so you skip the unsigned installer's SmartScreen warning.

### Unsigned GitHub releases and source

[Download WinShot-Setup.exe](https://github.com/IsaiahCalvo/WinShot/releases/latest/download/WinShot-Setup.exe), get the ZIP from [GitHub Releases](https://github.com/IsaiahCalvo/WinShot/releases/latest), or [build from source](#build--run). These builds are unsigned, so Windows SmartScreen may warn you when you run them. For the top-level Windows 11 right-click command, use the Store-signed build.

## Why WinShot X (Verified Benchmarks)

WinShot X is free and MIT-licensed. The Windows v1.7.0 desktop candidate's native tray uses **5.76 MiB of private memory** at idle in local package tests. The Rust-linked Native Windows v7 and macOS RC5 builds use a shared Rust core.

| Current build | Measured result |
| --- | --- |
| Windows desktop v1.7.0 | 64.39 MiB portable ZIP and 63.33 MiB MSIX. The native tray is ready in a median of 152.21 ms. The desktop suite passes 4,029 tests with 2 skipped. |
| Native Windows v7, Rust-linked | 1.319 MiB EXE and 6.31 MiB of private idle memory. Entry to hotkeys takes 6.79 ms. Process launch to hotkeys and command pipe takes 172.42 ms. Both are medians. All 33 headless checks pass. |
| macOS RC5, M3 | 1.99 MiB logical app bundle, 2.00 MiB allocated, and 11.20 MiB settled physical footprint. Warm 12-line OCR takes a median of 42.27 ms. The build passes 80/80 Swift XCTests and 11/380 macOS contract checks. |
| Shared Rust core, Round 5 | 50/102 contract checks and all 86 shared fixtures. The Dell passes 81/81 Rust tests and stitches a clean vertical scroll 2.36× faster in the kernel A/B. The Mac mini M4 passes 79/79 Rust tests and 80/80 Swift XCTests. |
| Round 5 Rust on M4 | Against the Round 3 M4 handoff, NEON 4K blur goes from 11.787 to 6.689 ms (1.76×), scroll stitch from 0.762 to 0.130 ms (5.86×), and a 1080p project round trip from 5.654 to 1.875 ms (3.02×). |

### Same-machine macOS comparisons

| Reference | Measured result |
| --- | --- |
| CleanShot X 5.0.4, M3 | CleanShot X uses 36.86× the logical and 36.88× the allocated bundle space. Its settled physical footprint is 18.11× the WinShot X result in the saved baseline and 23.55× in the simultaneous live run. |
| Shottr 1.10.0, M4 | Shottr uses 3.90× the logical bundle space, 61.03× the logical main executable size, and 5.17× the 30-second idle physical footprint. |
| Apple Screenshot, M4 | WinShot X captures and saves a PNG 3.49× faster at 1080p and 3.97× faster for an 800 × 600 region, using the live Apple command medians. |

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
  text, blur, numbered steps, crop; undo/redo; exports at source resolution.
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
