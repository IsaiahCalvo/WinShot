# WinShot

A CleanShot X-style screenshot and screen-recording tool for Windows 11. Personal
daily-driver: everything local, no cloud.

## Download

[![Download WinShot X from the Microsoft Store](https://img.shields.io/badge/Download_WinShot_X-Microsoft_Store-0067B8?style=for-the-badge&logo=windows)](https://apps.microsoft.com/detail/9PK17F2DXD2F)

Choose [WinShot X on the Microsoft Store](https://apps.microsoft.com/detail/9PK17F2DXD2F) for automatic updates and **Edit with WinShot** directly in the Windows 11 right-click menu. The Store signs and installs the app, so you skip the unsigned installer's SmartScreen warning.

### Unsigned GitHub releases and source

[Download WinShot-Setup.exe](https://github.com/IsaiahCalvo/WinShot/releases/latest/download/WinShot-Setup.exe), get the ZIP from [GitHub Releases](https://github.com/IsaiahCalvo/WinShot/releases/latest), or [build from source](#build--run). These builds are unsigned, so Windows SmartScreen may warn you when you run them. For the top-level Windows 11 right-click command, use the Store-signed build.

## Why WinShot X (Verified Benchmarks)

WinShot X is free and MIT-licensed. The released Windows v1.6.2 portable build used **5.72 MiB of private memory** at idle on the test Dell. The native Windows and macOS builds with a shared Rust core are in development.

| Compared with | WinShot X | What we measured |
| --- | --- | --- |
| ShareX 22.5.0 | 151.77 vs 516.67 MiB | Expanded Windows portable ZIPs. WinShot v1.6.2 was 70.6% smaller. |
| Windows Snipping Tool | 5.72 vs 79.21 MiB | Private memory for the v1.6.2 portable tray and the open Snipping Tool home window, two different idle states. |
| `winshotx.com` 0.6.4 | 151.77 vs 7.63 MiB | Expanded Windows portable ZIPs. The v0.6.4 ZIP expanded to the smaller footprint. |
| CleanShot X 5.0.4 | 1.47 MiB reported for the signed Rust-linked Mac build | CleanShot X measured 73.76 MiB of allocated bundle space. The WinShot run leaves the size-counting method unspecified. |
| Shottr 1.10.0 | 9.99 ms in the M4 capture lab | WinShot prototype full-display capture. The saved Shottr baseline has no matching capture time. |
| Apple Screenshot | 9.99 vs 155.63 ms | 1080p on a Mac mini M4. The WinShot prototype timed capture. Apple’s command also wrote a PNG file. |

| Development build | Measured result |
| --- | --- |
| Native Windows Wave 4 | The standalone build reached hotkeys and command pipe in 65.9 ms and encoded synthetic 4K60 at 82.3 fps. The rebuilt Rust-linked variant passed 21/21 headless checks. |
| Shared Rust core, Dell XPS | 7.97 ms in-place 4K blur and 2.23 ms in-place 4K mosaic. |
| Shared Rust core, Apple M4 | 0.246 ms QR decode, 0.715 ms 4K mosaic and 0.773 ms 4K WebP encode. |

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
