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
| macOS RC5 | 2.043 MiB signed app, 0.997 MiB DMG, 11.563 MiB idle memory, 0.000065% peak idle CPU and 8.16 ms warm editor draw. The RC5 handoff reports 80 Swift tests, 57 Rust tests and 86 shared fixtures passing. |
| Shared Rust core, Round 4 | The merged Windows checkout passes 59 Rust tests and all 86 shared fixtures with zero compiler warnings. |

### Earlier peer benchmarks

| Compared with | WinShot X | What we measured |
| --- | --- | --- |
| ShareX 22.5.0 | 151.77 vs 516.67 MiB | Expanded Windows portable ZIPs. WinShot v1.6.2 was 70.6% smaller. |
| Windows Snipping Tool | 5.72 vs 79.21 MiB | Private memory for the v1.6.2 portable tray and the open Snipping Tool home window, two different idle states. |
| `winshotx.com` 0.6.4 | 151.77 vs 7.63 MiB | Expanded Windows portable ZIPs. The v0.6.4 ZIP expanded to the smaller footprint. |
| CleanShot X 5.0.4 | 1.47 MiB reported for the signed Rust-linked Mac build | CleanShot X measured 73.76 MiB of allocated bundle space. The WinShot run leaves the size-counting method unspecified. |
| Shottr 1.10.0 | 9.99 ms in the M4 capture lab | WinShot prototype full-display capture. The saved Shottr baseline has no matching capture time. |
| Apple Screenshot | 9.99 vs 155.63 ms | 1080p on a Mac mini M4. The WinShot prototype timed capture. Apple’s command also wrote a PNG file. |

[Benchmarks, test methods and reproduction commands](docs/benchmarks.md) · [Saved results and release qualification status](evals/SCORECARD.md)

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
