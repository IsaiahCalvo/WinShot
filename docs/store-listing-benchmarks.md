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

### Hill-Climb Round 3 development benchmarks

| Build | Recorded result |
| --- | --- |
| Native Windows Wave 4 standalone | 65.9 ms median to hotkeys and command pipe. The synthetic 4K60 H.264/AAC test reached 82.3 fps including MP4 finalization. |
| Native Windows Wave 4 with Rust | 21/21 headless checks, 88.0 ms median to hotkeys and command pipe, and 53.6 fps in the same encoder workload. |
| Rust-linked macOS on Apple M3 | 1.47 MiB signed app bundle as reported, with an 11.28 MiB settled physical memory footprint and a 7.02 ms warm editor draw. |
| Shared Rust core on the Dell XPS | 7.97 ms in-place 4K blur and 2.23 ms in-place 4K mosaic. |
| Shared Rust core on Apple M4 | 0.246 ms QR decode, 0.715 ms 4K mosaic and 0.773 ms 4K WebP encode. |

The development figures come from prototype runs. The Store listing describes the installed v1.6.2 release. You can find the complete results and test methods in the benchmark guide. [Benchmark guide](benchmarks.md)

## Mac direct download and Homebrew README blurb

```text
WinShot X for macOS is in development. The Rust-linked Apple Silicon prototype measured 1.47 MiB as a signed app bundle in the M3 handoff. The developer build supports editable screenshot projects, local capture, text recognition and recording. On the Mac mini M4, the lab recorded a 9.99 ms median for a fresh 1080p capture. Apple Screenshot's 155.63 ms median includes saving a PNG, so the two timers cover different work. The repository's benchmark guide also records the CleanShot X and Shottr baselines.

Direct download and Homebrew install instructions will follow when a Mac release is available.
```

[macOS benchmarks and methods](benchmarks.md#macos) · [Saved scorecard](../evals/SCORECARD.md)
