# WinShot X benchmarks

## Current builds

The [scorecard](../evals/SCORECARD.md) includes these build measurements. Release qualification remains blocked on the full feature and scrolling checks.

| Build | Package size | Idle memory | Timing | Tests |
| --- | --- | --- | --- | --- |
| Windows desktop v1.7.0 | 64.388 MiB portable ZIP, 151.529 MiB expanded. 63.333 MiB MSIX, 147.531 MiB expanded. | 5.758 MiB private memory, native tray | 152.21 ms median launch to native tray readiness | 4,029 passed, 0 failed, 2 skipped. All 8 MSIX handoff checks passed. |
| Native Windows v7, Rust-linked | 1.319 MiB x64 EXE | 6.3125 MiB private memory after 10 s | 6.79 ms median from app entry to hotkeys, 6.96 ms to hotkeys and command pipe. From process launch, hotkeys and pipe take 172.42 ms median and 397.96 ms p95. | 33/33 headless checks |
| macOS RC5, M3 | 1.99 MiB logical and 2.00 MiB allocated | 11.20 MiB settled physical footprint | 9.99 ms from warm editor receipt to draw, 42.27 ms median warm 12-line OCR | 80/80 Swift tests, 57/57 Rust tests, 86/86 shared fixtures, 11/380 macOS contract checks |
| Shared Rust core, Round 5 | 567.5 KiB stripped Windows DLL and 654.375 KiB ARM64 dylib | | See the same-machine results below | 81/81 Rust tests on Dell and 79/79 on M4, 86/86 shared fixtures on each, 50/102 Rust contract checks |

- **Windows desktop v1.7.0.** The local package verification measured five starts using the executables extracted from the candidate MSIX on an isolated hidden desktop. It also measured the managed tray directly at 537.19 ms median readiness and 95.035 MiB private memory. The two skipped tests require a live Windows input desktop. Store certification and installed Explorer activation remain pending. [Package results](../evals/candidates/windows-desktop-v1.7.0.json)
- **Native Windows v7.** The Dell XPS hidden-tray run samples 20 launches. The 65 ms median launch-to-input target remains unmet. The run times hotkey registration and pipe readiness. Visible capture feedback needs its own measurement. [Candidate results](../evals/candidates/windows-native-v7.json) · [Raw baseline](../apps/windows-native/native-baseline-v7.json)
- **macOS RC5.** The matched M3 run uses commit `d12507ff`. The separate RC5 handoff reports 2.043 MiB for the signed bundle and 0.997 MiB for the DMG, with the signed bundle counting method unspecified. [M3 matched results](../evals/candidates/macos-rust-linked.json) · [Earlier RC5 handoff](../evals/candidates/macos-rc5.json)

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

The RC5 build at `d12507ff` and CleanShot X use the same Apple M3 MacBook Pro with 16 GiB and macOS 27.2.1 (26B131). Logical size counts regular-file bytes. Allocated size counts filesystem space. The apps cover different features.

| Matched measurement | WinShot X | CleanShot X | CleanShot X / WinShot X |
| --- | ---: | ---: | ---: |
| Logical app bundle | 2,087,069 bytes (1.99 MiB) | 76,937,596 bytes | 36.86× |
| Allocated app bundle | 2,097,152 bytes (2.00 MiB) | 77,340,672 bytes | 36.88× |
| Settled 60 s physical footprint, checked-in peer baseline | 11,748,120 bytes (11.20 MiB) | 212,747,752 bytes | 18.11× |
| Settled 60 s physical footprint, simultaneous run | 11,748,120 bytes | 276,612,680 bytes | 23.55× |

- The first 60 s idle CPU averaged 0.000148% of one core for WinShot X and 0.000938% for CleanShot X in the live run, a 6.32× ratio. The settled 60 s run recorded 0 CPU ns for WinShot X and 0.000588% for CleanShot X. The observed zero leaves a CPU ratio unavailable.
- The warm editor took 9.99 ms from receipt to draw and 101.40 ms from request to visible. Warm 12-line Vision OCR took 42.27 ms median and 49.42 ms p95, with exact results in all 20 trials.
- The H.264 hardware test fed 240 generated 4K frames with 60 FPS timestamps. It encoded all 240 with no drops, 1.47% CPU, and 56.89 fps including drain.
- The M3 run passed 80/80 Swift XCTests with live scrolling enabled, 57/57 Rust tests, and 86/86 shared fixtures with zero compiler warnings. Deterministic tests cover 11/380 macOS contract checks.

[M3 matched results](../evals/candidates/macos-rust-linked.json) · [Checked-in CleanShot X results](../evals/competitors/macos-cleanshot.json)

### Mac mini M4, Shottr 1.10.0, and Apple Screenshot

The WinShot X app run uses base `5b6c3b5e` on the Apple M4 Mac mini with 16 GiB and macOS 26.3 (25D125). The Shottr figures use the saved results from the same rig. The Apple comparison retimes the command on that rig. Both workflows save a PNG. WinShot X writes it atomically and the Apple timing includes command startup.

| Matched measurement | WinShot X | Reference | Reference / WinShot X |
| --- | ---: | ---: | ---: |
| Logical app bundle, Shottr | 1,863,549 bytes (1.78 MiB) | 7,266,713 bytes | 3.90× |
| Logical main executable, Shottr | 97,456 bytes | 5,947,776 bytes | 61.03× |
| 30 s idle physical footprint, Shottr | 11,960,968 bytes (11.41 MiB) | 61,817,744 bytes | 5.17× |
| 1920 × 1080 capture + PNG, live Apple median / p95 | 36.34 / 39.08 ms | 126.86 / 133.65 ms | 3.49× at the median |
| 800 × 600 capture + PNG, live Apple median / p95 | 19.14 / 21.15 ms | 75.90 / 79.00 ms | 3.97× at the median |

- WinShot X ran 50 trials for each capture size. Live Apple `screencapture` ran 30 per size. The earlier Apple medians were 155.63 ms for the full display and 84.80 ms for the region, yielding 4.28× and 4.43× against those recorded runs. The earlier Kernel Lab timed capture alone. Shottr has no saved matched capture timings.
- At 60 s WinShot X used 11,977,352 bytes of physical memory. Idle CPU averaged 0.000033% of one core in the second 30 s. Offline 12-line Vision OCR took 43.66 ms median and 46.98 ms p95, with all lines exact in 20/20 runs.
- The 4K H.264 hardware test encoded 240/240 generated frames with no drops. Burst throughput was 60.93 fps at 1.28% CPU. Paced throughput was 59.25 fps at 1.44% CPU.

[M4 matched results](../evals/candidates/macos-m4-matched.json) · [M4 capture-only lab](../evals/candidates/macos-m4-kernels-r4.json) · [Apple Screenshot results](../evals/competitors/macos-apple-screenshot.json) · [Shottr results](../evals/competitors/macos-shottr.json)

## Shared Rust core

### Dell XPS Round 5

The back-to-back A/B restores the base `05dcdaea` blur and scroll files in the reference variant and keeps the rest of Round 5 in both builds. Each reported time is the median of three prebuilt runs. The machine showed background CPU activity.

| Workload | Base kernels | Round 5 kernels |
| --- | ---: | ---: |
| 4K blur in place | 17.629 ms | 16.625 ms |
| 4K blur including clone | 33.263 ms | 28.233 ms |
| Clean 960 × 720 vertical scroll stitch | 5.512 ms | 2.332 ms (2.36× faster) |

Rust contract coverage rises from 29/102 to 50/102. The release suite passes 81/81 Rust tests with zero warnings and 86/86 shared fixtures. The Rust-linked Native Windows v7 run passes 33/33 headless checks.

The stripped DLL is 581,120 bytes, up 7,168 bytes from the Round 4 DLL. The static library is 4,734,422 bytes and the DLL import library is 8,888 bytes. The separate Round 5 microbench run, which had higher background activity in one batch, also reports higher medians than the archived Round 4 run. The tracker accepts the first Rust checkpoint with zero regressions against its accepted history.

### Apple M4 Round 5

The Rust run uses base `05dcdaea` plus the Round 5 patch on the Mac mini M4 with Rust 1.100.1 and Swift 6.3.3. Each Round 5 timing is the median of three run medians. The Round 3 comparisons use the earlier M4 handoff, which leaves its OS build and source revision unspecified.

| Workload | M4 Round 3 | M4 Round 5 |
| --- | ---: | ---: |
| 4K blur including clone, NEON in Round 5 | 11.787 ms | 6.689 ms (1.76× faster) |
| Clean 960 × 720 scroll stitch | 0.762 ms | 0.130 ms (5.86× faster) |
| 1080p project save and reload | 5.654 ms | 1.875 ms (3.02× faster) |
| 1080p project save | 1.754 ms | 1.105 ms |
| 1080p project reload | | 0.764 ms |
| 4K lossless WebP | 0.773 ms | 0.764 ms |
| 4K seeded mosaic including clone | 0.715 ms | 1.613 ms |

The pre-NEON M4 medians were 10.126 ms for 4K blur including clone, 9.687 ms for in-place blur, and 0.839 ms for scroll. Round 5 measures 6.689, 7.031 and 0.130 ms respectively, for 1.51×, 1.38× and 6.45× speedups against those baselines. Dell and Mac timings come from separate runs.

The ARM64 dylib is 670,080 bytes. The run passes 79/79 Rust tests, 86/86 shared fixtures, and 80/80 Swift XCTests with live scrolling enabled, with zero compiler warnings. Two Windows GDI+ tests apply only on Windows. NEON blur matches the scalar result and ImageIO JPEG encode/decode passes.

[Dell Round 5 results](../evals/candidates/rust-core.json) · [M4 Round 5 results](../evals/candidates/m4-rust-core.json) · [Shared fixtures and scorecard guide](../evals/README.md)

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
