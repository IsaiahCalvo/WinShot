# WinShot X benchmarks

The released Windows v1.6.2 portable build used 5.72 MiB of private memory at idle and expanded to 151.77 MiB. ShareX expanded to 516.67 MiB in the same package test. The `winshotx.com` ZIP expanded to 7.63 MiB.

Native Windows, native macOS and the shared Rust core are in active development. The [scorecard](../evals/SCORECARD.md) records development results and currently shows release qualification as blocked. The tables below identify which measurements you can compare directly and which test different work.

## Windows

The Windows runs used a Dell XPS 14 DA14260 with an Intel Core Ultra X7 358H and 16 logical processors. The portable run reports Windows 11 Pro x64 build 26300. The Native Wave 3 and Snipping Tool runs report Windows 26H2 build 26300.10253 and Intel Arc B390 graphics. The Snipping Tool baseline records driver 32.0.101.8860.

| Measurement | WinShot X v1.6.2 portable | WinShot X Native Wave 3, development | Windows Snipping Tool 11.2610.26.0 | ShareX 22.5.0 portable | `winshotx.com` 0.6.4 portable |
| --- | ---: | ---: | ---: | ---: | ---: |
| ZIP download | 66.66 MiB | — | — | 221.81 MiB | 3.64 MiB |
| Expanded ZIP contents | 151.77 MiB | — | — | 516.67 MiB | 7.63 MiB |
| Expanded main app package | — | — | 584.62 MiB | — | — |
| Single executable | — | 0.426 MiB standalone / 1.109 MiB Rust-linked | — | — | — |
| Reported ready time, median / p95 | 87.34 / 193.47 ms | 77.50 / 90.36 ms standalone, 94.40 / 120.07 ms Rust-linked | 1,054.56 / 1,997.97 ms | 2,526.72 / 4,544.76 ms | — |
| Private memory at idle | 5.72 MiB | 6.312 MiB standalone / 6.305 MiB Rust-linked | 79.21 MiB with home open | 107.56 MiB | — |
| Working set at idle | 15.86 MiB | 17.94 MiB standalone / 17.89 MiB Rust-linked | 153.65 MiB with home open | 224.03 MiB | — |
| Live rectangle overlay, median / p95 | — | — | 884.97 / 1,584.64 ms | — | — |

— means the evidence has no value for that row.

- **Package size.** Expanded ZIP sizes count file bytes and exclude generated settings and shared system components. WinShot's portable files total 70.6% fewer bytes than ShareX's. Snipping Tool's main package excludes 151.83 MiB of shared frameworks and 0.11 MiB of resource splits. The benchmark also counted 147.59 MiB of expanded file entries in the separate v1.6.2 MSIX release asset. The native column measures one EXE for each build. These figures describe payloads, with disk allocation and installation overhead outside the test.
- **Launch.** The v1.6.2 host signals after settings, window, pipe and hotkey setup. Visible tray presentation and managed capture worker startup fall outside that timer. ShareX readiness uses the first observed startup log entry after its hotkey and routing setup. Native Wave 3 signals when the hidden tray and hotkeys are ready. Snipping Tool ends when its home window is visible and responds to Windows messages. The portable and Snipping Tool series each use 12 trials, and the native tray uses 20. The p95 is the 95th percentile. These endpoints cannot establish how long you wait for the same capture action.
- **Memory.** The portable run samples each owned app process group in settled tray mode. Native Wave 3 samples the tray after a ten-second settle. Snipping Tool keeps its home window open. Private memory and working set are separate counters, and the working set includes shared pages. The v1.6.2 runtime sample comes from the portable ZIP. The Store install needs a separate runtime test.
- **Capture.** Windows denied desktop reads in the hidden portable session. WinShot showed a fallback selector, and ShareX stopped before opening its selector. The live Snipping Tool overlay timer and hidden native composition timer cover different work. The `winshotx.com` results cover package sizes only.

[Portable measurements and method](../evals/competitors/windows-competitors.json) · [Snipping Tool measurements](../evals/competitors/windows-snipping-tool.json) · [Wave 3 comparison inputs](../evals/candidates/windows-native-wave3.json) · [Wave 3 raw benchmark](../apps/windows-native/native-baseline-v3.json)

### Windows Waves 1–3 and the released app

| Area | What the saved evidence supports |
| --- | --- |
| Store idle memory | The v1.6.2 portable tray measured 5.72 MiB of private memory. The proposed 95.4-to-5.76 MiB Store comparison needs before-and-after runs on the installed Store package. |
| 4K webcam recording | Native Wave 3 encoded a synthetic 4K60-target H.264/AAC workload at 82.24 fps standalone and 79.14 fps with Rust, including MP4 finalization. The proposed 75× CPU reduction needs a matched live webcam recording test. |
| All-in-One selector | The standalone native benchmark recorded a 0.47 ms hidden DirectComposition commit. The proposed 25.5× faster open needs matching hotkey-to-visible-selector trials. |
| Scrolling memory | The shared core stitched the timed 960 × 720 fixture in 3.27 ms. The proposed 63% memory reduction needs matched peak-memory runs of the same scrolling workload. |

## macOS

The app measurements come from an Apple M3 MacBook Pro. The saved Wave 4 handoff identifies commit `8ff64f8` and leaves the macOS version unspecified. The CleanShot X run records macOS 27.2.1 and 16 GiB of memory. The capture lab used an Apple M4 Mac mini with an unspecified macOS version. The Apple Screenshot and Shottr baselines used a Mac mini M4 on macOS 26.3. The Shottr baseline records 16 GiB of memory.

| Measurement | WinShot X Wave 4 app, M3 | WinShot X Round 4 capture lab, M4 | Apple Screenshot, macOS 26.3 | CleanShot X 5.0.4 | Shottr 1.10.0 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Allocated app bundle | 0.88 MiB | — | — | 73.76 MiB | — |
| Logical app bundle | — | — | 1.52 MiB for `Screenshot.app` | 73.37 MiB | 6.93 MiB |
| Idle physical memory footprint | 12.06 MiB | — | 18.74 MiB with Screenshot UI open | 202.89 MiB | 58.95 MiB |
| Fresh 1080p capture, median / p95 | — | 9.99 / 12.69 ms | — | — | — |
| 1080p capture to PNG, median / p95 | — | — | 155.63 / 171.26 ms | — | — |
| Direct 800 × 600 capture, pooled | — | 8.80 ms across 350 trials | — | — | — |
| 800 × 600 capture to PNG, median / p95 | — | — | 84.80 / 115.77 ms | — | — |

- **Size and idle memory.** Allocated size counts filesystem space, and logical size sums file lengths. The Wave 4 prototype and CleanShot X cover different features. Apple lists `Screenshot.app`, `screencapture`, `screencaptureui.app` and Preview as separate components. The recorded idle states also differ. CleanShot X settled for 60 seconds, Shottr for 30 seconds, and Apple's Screenshot UI stayed open. The Wave 4 handoff does not specify a settle time.
- **Capture.** The Apple command starts a process and writes a PNG. The WinShot lab measures the capture step. The 8.50 ms fastest lab batch uses a different summary than the 8.80 ms pooled result. The checked-in Shottr baseline has no matching capture times, so the ratios relayed in the lab handoff remain unverified here.
- **Prototype checks.** The M3 Wave 4 report records 42/42 Xcode tests, a 35.70 ms median for the 12-line OCR fixture and 56.74 fps in a 240-frame 4K H.264 encoder test. Those results cover the recorded suite and encoder workload.

[Wave 4 app results](../evals/candidates/macos-wave4.json) · [M4 lab results](../evals/candidates/macos-m4-kernels-r4.json) · [Apple Screenshot results](../evals/competitors/macos-apple-screenshot.json) · [CleanShot X results](../evals/competitors/macos-cleanshot.json) · [Shottr results](../evals/competitors/macos-shottr.json)

## Shared Rust core

Round 2 ran on the Dell XPS with Rust 1.98.1 and the Windows x64 MSVC target. Times are the median of three run medians on the same rig. Each row covers a test input or a single build output.

| Test | Result | Scope |
| --- | ---: | --- |
| Release `winshot_ffi.dll` | 493.5 KiB | Stripped DLL, separate from the import library and app |
| Shared fixtures | 86/86 passed | Named cases in the shared fixture suite |
| QR decode | 0.71 ms | 424 × 424 version 7 QR test image |
| Lossless WebP encode | 2.94 ms | 4K screenshot-like fixture |
| Scroll stitch | 3.27 ms | 960 × 720 frames with a 360-pixel shift, begin through finish |
| In-place mosaic | 3.30 ms | Seeded 4K mosaic, with the input copy prepared before timing |

[Rust core results](../evals/candidates/rust-core.json) · [Shared fixture and scorecard guide](../evals/README.md)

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

The v1.6.2 desktop release can contact GitHub to check for updates. The capture tests measure app behavior and resource use, with network traffic and telemetry outside the test scope. Native Wave 3 adds a CMYK option to its prototype picker. The Rust-linked prototype also exercises the opaque-blackout PNG fixture. To share a redacted image from v1.6.2, export it as a flattened image and keep the editable `.winshot` project private.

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

The repository includes the macOS result records and the shared Rust sources. The Wave 4 app and M4 capture-lab runners are absent from this checkout, so you can regenerate their scorecard rows from JSON. Rerunning the live Mac measurements requires the original runners and rigs.
