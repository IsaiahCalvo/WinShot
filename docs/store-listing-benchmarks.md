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

### Hill-Climb Round 5 development benchmarks

| Build | Recorded result |
| --- | --- |
| Dell XPS shared Rust core | 50/102 Rust contract checks, 81/81 Rust tests, 86/86 shared fixtures, and 33/33 Rust-linked Native Windows v7 checks. Clean vertical scroll drops from 5.512 to 2.332 ms (2.36×) in the back-to-back kernel A/B. |
| Mac mini M4 shared Rust core | 79/79 ARM64 Rust tests, 80/80 Swift XCTests, and 86/86 shared fixtures. Against the Round 3 M4 handoff, NEON 4K blur is 6.689 ms (1.76× faster), scroll stitching is 0.130 ms (5.86× faster), and 1080p project save and reload is 1.875 ms (3.02× faster). |
| MacBook Pro M3 RC5 | 80/80 Swift XCTests, 11/380 macOS contract checks, and 42.27 ms median warm 12-line OCR. |

These figures describe development builds. The Store copy above describes the v1.6.2 release. [Benchmark guide](benchmarks.md)

## Mac direct download and Homebrew README blurb

WinShot X for macOS is in development. On the same MacBook Pro M3, CleanShot X 5.0.4 uses 36.86× the logical and 36.88× the allocated space of the WinShot X RC5 bundle (1.99 and 2.00 MiB). WinShot X settles at 11.20 MiB of physical memory. CleanShot X uses 18.11× that amount in the saved baseline and 23.55× in the simultaneous live run.

On the Mac mini M4, Shottr 1.10.0 uses 3.90× the logical bundle size, 61.03× the logical executable size, and 5.17× the physical memory after 30 seconds idle. WinShot X captures and saves a PNG 3.49× faster at 1080p and 3.97× faster for an 800 × 600 region against live Apple `screencapture`, using median times. App feature coverage varies.

Direct download and Homebrew install instructions will follow when a Mac release is available.

[macOS benchmark methods](benchmarks.md#macos) · [Saved scorecard](../evals/SCORECARD.md)
