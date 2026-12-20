# WinShot X scorecard

**Decision** blocked

| Gate | Status |
| --- | --- |
| conformance | blocked |
| scrolling quality | blocked |
| no regression | not-requested |
| tenfold | blocked |

| Platform | Passed | Required | Status |
| --- | ---: | ---: | --- |
| rust | 29 | 102 | blocked |
| windows | 0 | 380 | blocked |
| macos | 0 | 380 | blocked |

## Six-competitor comparison

These ratios describe measured workload or package differences. Release parity requires matched tests.

| Competitor | WinShot X result | Comparison basis |
| --- | --- | --- |
| ShareX | Rust-linked executable 465.94×<br>Reported readiness 32.60× | Rust-linked EXE versus expanded portable package<br>Standalone tray and hotkeys versus ShareX startup log |
| winshotx.com | Rust-linked executable 6.88× | Rust-linked EXE versus expanded portable package |
| Windows Snipping Tool | Rust-linked executable 527.22×<br>Reported readiness 13.61× | Rust-linked EXE versus expanded main package<br>Standalone tray and hotkeys versus responsive Snipping Tool home window |
| Shottr | Fresh 1080p full-display capture 1.70×<br>Direct 800×600 region capture, pooled 2.00× | Kernel Lab handoff ratio. The checked-in Shottr baseline lacks this timing. |
| CleanShot X | Allocated app bundle 83.55× | Allocated app bundles with different feature coverage |
| Apple Screenshot | Fresh 1080p full-display capture 15.58×<br>Direct 800×600 region capture, pooled 9.64×<br>Direct 800×600 region capture, fastest batch 9.98× | Fresh capture versus a timed PNG file workflow<br>Pooled region capture versus a timed PNG file workflow<br>Fastest region batch versus median PNG file workflow |


| Reference | Platform | Metric | Exact ratio | Remaining factor | Status | Details |
| --- | --- | --- | ---: | ---: | --- | --- |
| ShareX | windows | size | — | - | blocked | candidate: metric absent; reference value 541772399 |
| ShareX | windows | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| ShareX | windows | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| ShareX | windows | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| ShareX | windows | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| ShareX | windows | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| ShareX | windows | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| ShareX | windows | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| ShareX | windows | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| ShareX | windows | feature parity | — | - | blocked | candidate: feature coverage audit absent or incomplete; reference: feature coverage audit absent or incomplete |
| winshotx.com | windows | size | — | - | blocked | candidate: metric absent; reference value 7995392 |
| winshotx.com | windows | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | feature parity | — | - | blocked | candidate: feature coverage audit absent or incomplete; reference: feature coverage audit absent or incomplete |
| Windows Snipping Tool | windows | size | — | - | blocked | candidate: metric absent; reference value 613022329 |
| Windows Snipping Tool | windows | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | feature parity | — | - | blocked | candidate: feature coverage audit absent or incomplete; reference: feature coverage audit absent or incomplete |
| Shottr | macos | size | — | - | blocked | candidate: metric absent; reference value 7266713 |
| Shottr | macos | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | feature parity | — | - | blocked | candidate: feature coverage audit absent or incomplete; reference: feature coverage audit absent or incomplete |
| CleanShot X | macos | size | — | - | blocked | candidate: metric absent; reference value 76937596 |
| CleanShot X | macos | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | feature parity | — | - | blocked | candidate: feature coverage audit absent or incomplete; reference: feature coverage audit absent or incomplete |
| Apple Screenshot | macos | size | — | - | blocked | candidate: metric absent; reference value 1589625 |
| Apple Screenshot | macos | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | feature parity | — | - | blocked | candidate: feature coverage audit absent or incomplete; reference: feature coverage audit absent or incomplete |

## Published Windows portable packages

The released build comparison uses expanded x64 archive bytes.

| Release | Reference | Candidate bytes | Reference bytes | Exact ratio | 10× |
| --- | --- | ---: | ---: | ---: | --- |
| v1.6.2 | ShareX v22.5.0 | 159143609 | 541772399 | 541772399/159143609 | fail |
| v1.6.2 | winshotx.com v0.6.4 | 159143609 | 7995392 | 7995392/159143609 | fail |

Scrolling ratios use observed failure rates. Feature parity ratios use verified coverage percentages.
The 10× gate applies to the decision when the run uses `--require-10x`.


## Live baseline measurements

| Measurement | WinShot X | ShareX | winshotx.com | Windows Snipping Tool | Shottr | CleanShot X | Apple Screenshot | WinShot X native probe |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Version | v1.6.2 | v22.5.0 | v0.6.4 | 11.2610.26.0 | 1.10.0 | 5.0.4 | Built in to macOS 26.3 | initial native Apple Silicon probe |
| Machine | Dell XPS 14 DA14260 | Dell XPS 14 DA14260 | Dell XPS 14 DA14260 | Dell XPS 14 DA14260 | Mac mini M4 | MacBook Pro | Mac mini M4 | Mac mini M4 |
| Portable ZIP | 66.657 MiB | 221.808 MiB | 3.641 MiB | - | - | - | - | - |
| Setup download | 49.516 MiB | 160.421 MiB | 2.928 MiB | - | - | - | - | - |
| DMG download | - | - | - | - | 2.467 MiB | - | - | - |
| Expanded ZIP / logical app bundle | 151.771 MiB | 516.674 MiB | 7.625 MiB | - | 6.930 MiB | 73.373 MiB | - | 0.161 MiB |
| Allocated app bundle | - | - | - | - | - | 73.758 MiB | - | - |
| Executable | - | - | - | - | 5.672 MiB | - | - | 0.158 MiB |
| Idle private RAM | 5.723 MiB | 107.561 MiB | - | - | - | - | - | - |
| Idle working set | 15.859 MiB | 224.025 MiB | - | - | - | - | - | - |
| Idle physical footprint | - | - | - | - | 58.954 MiB | 202.892 MiB | - | 10.579 MiB |
| Idle CPU | 0% of machine | 0% of machine | - | - | 0.00018% of one core | 0.033% of one core | - | - |
| Reported readiness | 87.34 ms | 2,526.72 ms | - | 1,054.56 ms | - | - | - | - |
| Process registration | 7.11 ms | 8.46 ms | - | - | - | - | - | - |
| 1080p PNG editor peak footprint | - | - | - | - | 117.240000 MiB | - | - | - |
| Lifetime peak physical footprint | - | - | - | - | - | 1,044.096 MiB | - | - |
| Launch request to PID | - | - | - | - | 79.77 ms | - | - | - |
| LaunchServices check-in | - | - | - | - | 25.40 ms | - | - | - |
| Warm 1080p capture median | - | - | - | - | - | - | - | 44.80 ms |
| Warm 1080p capture p95 | - | - | - | - | - | - | - | 859.86 ms |
| Offline 1080p OCR median | - | - | - | - | - | - | - | 168.75 ms |
| Offline 1080p OCR p95 | - | - | - | - | - | - | - | 178.77 ms |
| OCR lines recognized | - | - | - | - | - | - | - | 12 lines |
| 4K60 H.264 hardware encode frames | - | - | - | - | - | - | - | 300 frames |
| 4K60 H.264 dropped frames | - | - | - | - | - | - | - | 0 frames |
| 4K60 H.264 burst throughput | - | - | - | - | - | - | - | 60.66 fps |
| 4K60 H.264 burst CPU | - | - | - | - | - | - | - | 1.56% of one core |
| 4K60 H.264 paced throughput | - | - | - | - | - | - | - | 59.4 fps |
| 4K60 H.264 paced CPU | - | - | - | - | - | - | - | 1.87% of one core |
| Main package expanded size | - | - | - | 584.624 MiB | - | - | - | - |
| Shared frameworks expanded size | - | - | - | 151.825 MiB | - | - | - | - |
| Resource splits expanded size | - | - | - | 0.113 MiB | - | - | - | - |
| Open home private RAM | - | - | - | 79.209 MiB | - | - | - | - |
| Open home working set | - | - | - | 153.648 MiB | - | - | - | - |
| Open home shared GPU memory | - | - | - | 27.941 MiB | - | - | - | - |
| Live rectangle overlay readiness | - | - | - | 884.97 ms | - | - | - | - |
| Screenshot.app logical size | - | - | - | - | - | - | 1.516 MiB | - |
| screencapture logical size | - | - | - | - | - | - | 1.546 MiB | - |
| screencaptureui.app logical size | - | - | - | - | - | - | 2.925 MiB | - |
| Preview.app logical size | - | - | - | - | - | - | 12.219 MiB | - |
| 1080p full-display PNG median | - | - | - | - | - | - | 155.63 ms | - |
| 1080p full-display PNG p95 | - | - | - | - | - | - | 171.26 ms | - |
| 800×600 region PNG median | - | - | - | - | - | - | 84.80 ms | - |
| 800×600 region PNG p95 | - | - | - | - | - | - | 115.77 ms | - |
| Clipboard capture median | - | - | - | - | - | - | 143.82 ms | - |
| Clipboard capture p95 | - | - | - | - | - | - | 187.41 ms | - |
| Full 1080p png cpu time | - | - | - | - | - | - | 70.00 ms | - |
| Full 1080p png first run | - | - | - | - | - | - | 208.95 ms | - |
| Full 1080p png footprint | - | - | - | - | - | - | 6.391 MiB | - |
| Full 1080p png peak rss | - | - | - | - | - | - | 23.672 MiB | - |
| Idle CPU p95 | 0% of machine | 0.097524% of machine | - | - | - | - | - | - |
| Idle private RAM p95 | 5.734 MiB | 112.879 MiB | - | - | - | - | - | - |
| Idle working set p95 | 15.879 MiB | 228.367 MiB | - | - | - | - | - | - |
| Process registration p95 | 42.78 ms | 10.34 ms | - | - | - | - | - | - |
| Reported readiness p95 | 193.47 ms | 4,544.76 ms | - | 1,997.97 ms | - | - | - | - |
| Recording 1080p cpu | - | - | - | - | - | - | 1.859368% of one core | - |
| Recording 1080p fps | - | - | - | - | - | - | 24.78 fps | - |
| Recording 1080p peak footprint | - | - | - | - | - | - | 8.735 MiB | - |
| Recording 1080p peak rss | - | - | - | - | - | - | 23.141 MiB | - |
| Live rectangle overlay readiness p95 | - | - | - | 1,584.64 ms | - | - | - | - |
| Screenshot ui first process | - | - | - | - | - | - | 148.74 ms | - |
| Screenshot ui idle footprint | - | - | - | - | - | - | 18.735 MiB | - |
| Screenshot ui idle rss | - | - | - | - | - | - | 45.203 MiB | - |

The Windows app and overlay measurements each use 12 timing trials. Snipping Tool uses a live desktop and measures window readiness. Its shared frameworks and resource splits have separate size rows.
The rival Windows build has package measurements only. Shottr lacks MP4/GIF screen recording and a video/GIF editor.
The native macOS probe tests selected components. Its output includes 12/12 OCR lines and 300/300 encoded frames.

## Candidate measurements

| Measurement | Windows | macOS | Rust | WinShot X macOS M4 Kernel Lab Round 4 |
| --- | ---: | ---: | ---: | ---: |
| Version | WinShot X Windows Native Wave 3 (MT/Size standalone and Rust-linked) | WinShot X macOS Wave 4 (8ff64f8) | 0.1.0-rust-core-round-2 | WinShot X macOS M4 Kernel Lab Round 4 |
| Machine | XPS 14 DA14260 | MacBook Pro | Dell XPS, Windows x64 MSVC, Intel Core Ultra X7 358H (16 logical processors), Rust 1.98.1 | Mac mini M4 |
| Allocated app bundle | - | 0.882813 MiB | - | - |
| Executable | 0.426 MiB | - | - | - |
| Idle private RAM | 6.312 MiB | - | - | - |
| Idle working set | 17.941 MiB | - | - | - |
| Idle physical footprint | - | 12.063255 MiB | - | - |
| Idle CPU | - | 0.00011273% | - | - |
| Reported readiness | 77.50 ms | - | - | - |
| First .winshot editor on screen | - | 123.57 ms | - | - |
| Warm .winshot editor on screen | - | 14.04 ms | - | - |
| 12-line OCR latency | - | 35.70 ms | - | - |
| 12-line OCR accuracy | - | 100% | - | - |
| 4K H.264 encode throughput | - | 56.74 fps | - | - |
| 4K H.264 encode CPU | - | 1.555% | - | - |
| 4K H.264 encode dropped frames | - | 0 frames | - | - |
| XCTests passed | - | 42 tests | - | - |
| XCTests total | - | 42 tests | - | - |
| Rust-linked executable | 1.109 MiB | - | - | - |
| Rust-linked readiness | 94.40 ms | - | - | - |
| Rust-linked readiness p95 | 120.07 ms | - | - | - |
| DXGI first frame after reopening duplication | 0.96 ms | - | - | - |
| Hidden DirectComposition commit | 0.47 ms | - | - | - |
| Direct2D render and pixel fence per frame | 1.32 ms | - | - | - |
| 4K60 H.264 and AAC throughput including finalize | 82.239 fps | - | - | - |
| Rust-linked 4K60 H.264 and AAC throughput including finalize | 79.141 fps | - | - | - |
| Fresh 1080p full-display capture | - | - | - | 9.99 ms |
| Direct 800×600 region capture, pooled | - | - | - | 8.80 ms |
| Direct 800×600 region capture, fastest batch | - | - | - | 8.50 ms |
| Blur 4k | - | - | 21.15 ms | - |
| Blur 4k in place | - | - | 13.74 ms | - |
| Clone 4k | - | - | 6.59 ms | - |
| D2d render fence rust linked | 1.26 ms | - | - | - |
| Dcomp hidden commit rust linked | 0.38 ms | - | - | - |
| Direct region 800x600 trials | - | - | - | 350 trials |
| Dxgi reopen first frame rust linked | 0.98 ms | - | - | - |
| Fresh full 1080p p95 | - | - | - | 12.69 ms |
| H264 4k encode frames | - | 240 frames | - | - |
| H264 aac 4k audio packets | 94 packets | - | - | - |
| H264 aac 4k audio packets rust linked | 94 packets | - | - | - |
| H264 aac 4k cpu | 18.204% of one core | - | - | - |
| H264 aac 4k cpu rust linked | 15.457% of one core | - | - | - |
| H264 aac 4k frames | 120 frames | - | - | - |
| H264 aac 4k frames rust linked | 120 frames | - | - | - |
| H264 aac 4k video packets | 120 packets | - | - | - |
| H264 aac 4k video packets rust linked | 120 packets | - | - | - |
| H264 compositor drops | - | - | - | 0 frames |
| H264 compositor footprint | - | - | - | 92.810000 MiB |
| H264 compositor frames | - | - | - | 300 frames |
| H264 encoder footprint | - | - | - | 17.140000 MiB |
| Headless checks passed | 20 checks | - | - | - |
| Headless checks passed rust linked | 21 checks | - | - | - |
| Headless checks total | 20 checks | - | - | - |
| Headless checks total rust linked | 21 checks | - | - | - |
| Idle cpu second 60s | - | 0% | - | - |
| Idle private rust linked | 6.305 MiB | - | - | - |
| Idle working set rust linked | 17.895 MiB | - | - | - |
| Idle working set trimmed | 0.000000 MiB | - | - | - |
| Idle working set trimmed rust linked | 0.000000 MiB | - | - | - |
| Menu ready | - | 136.86 ms | - | - |
| Metal crop 400x400 | - | - | - | 0.23 ms |
| Metal crop 400x400 p95 | - | - | - | 0.47 ms |
| Native idle cpu | 0% of one core | - | - | - |
| Native idle cpu rust linked | 0% of one core | - | - | - |
| Ocr exact lines | - | - | - | 12 lines |
| Ocr qr 1080p | - | - | - | 16.72 ms |
| Ocr qr 1080p p95 | - | - | - | 17.54 ms |
| Ocr runs | - | 20 runs | - | - |
| Project 1080p | - | - | 13.82 ms | - |
| Project 1080p reload | - | - | 10.58 ms | - |
| Project 1080p save | - | - | 1.94 ms | - |
| Project 8x7 | - | - | 0.04 ms | - |
| Qr 424x424 | - | - | 0.71 ms | - |
| Qr rotations passed | - | - | - | 4 rotations |
| Reported readiness p95 | 90.36 ms | - | - | - |
| Rust check warnings | - | - | 0 warnings | - |
| Rust release tests passed | - | - | 41 tests | - |
| Scroll 960x720 | - | - | 3.27 ms | - |
| Seeded mosaic 4k | - | - | 10.21 ms | - |
| Seeded mosaic 4k in place | - | - | 3.30 ms | - |
| Shared fixtures passed | - | - | 86 fixtures | - |
| Shared fixtures total | - | - | 86 fixtures | - |
| Webp 4k | - | - | 2.94 ms | - |
| Winshot ffi.dll | - | - | 0.482 MiB | - |
| Winshot ffi.dll.lib | - | - | 0.007 MiB | - |
| Winshot ffi.lib | - | - | 4.345 MiB | - |

## Live peer comparisons

Remaining factor shows how much further WinShot X must improve to reach 10×. Where 10× is met it shows 1.00×.

| Reference | WinShot X build | Measurement | WinShot X | Reference value | Ratio | Remaining factor | Details |
| --- | --- | --- | ---: | ---: | ---: | ---: | --- |
| ShareX | published Windows | Expanded ZIP / logical app bundle | 151.771 MiB | 516.674 MiB | 3.40× | 2.94× | below 10× |
| ShareX | published Windows | Idle CPU | 0% of machine | 0% of machine | - | - | comparison includes an observed zero |
| ShareX | published Windows | Idle CPU p95 | 0% of machine | 0.097524% of machine | - | - | comparison includes an observed zero |
| ShareX | published Windows | Idle private RAM | 5.723 MiB | 107.561 MiB | 18.80× | 1.00× | 10× met |
| ShareX | published Windows | Idle private RAM p95 | 5.734 MiB | 112.879 MiB | 19.68× | 1.00× | 10× met |
| ShareX | published Windows | Idle working set | 15.859 MiB | 224.025 MiB | 14.13× | 1.00× | 10× met |
| ShareX | published Windows | Idle working set p95 | 15.879 MiB | 228.367 MiB | 14.38× | 1.00× | 10× met |
| ShareX | published Windows | Portable ZIP | 66.657 MiB | 221.808 MiB | 3.33× | 3.01× | below 10× |
| ShareX | published Windows | Process registration | 7.11 ms | 8.46 ms | 1.19× | 8.41× | below 10× |
| ShareX | published Windows | Process registration p95 | 42.78 ms | 10.34 ms | 0.24× | 41.38× | below 10× |
| ShareX | published Windows | Reported readiness | 87.34 ms | 2,526.72 ms | 28.93× | - | the apps use different readiness signals |
| ShareX | published Windows | Reported readiness p95 | 193.47 ms | 4,544.76 ms | 23.49× | - | the apps use different readiness signals |
| ShareX | published Windows | Setup download | 49.516 MiB | 160.421 MiB | 3.24× | 3.09× | below 10× |
| ShareX | candidate | Idle private RAM | 6.312 MiB | 107.561 MiB | - | - | workload profiles or machines differ |
| ShareX | candidate | Idle working set | 17.941 MiB | 224.025 MiB | - | - | workload profiles or machines differ |
| ShareX | candidate | Reported readiness | 77.50 ms | 2,526.72 ms | - | - | workload profiles or machines differ |
| ShareX | candidate | Reported readiness p95 | 90.36 ms | 4,544.76 ms | - | - | workload profiles or machines differ |
| ShareX | candidate | Rust-linked executable | 1.109 MiB | 516.674 MiB | 465.94× | - | Rust-linked EXE versus expanded portable package |
| ShareX | candidate | Reported readiness | 77.50 ms | 2,526.72 ms | 32.60× | - | Standalone tray and hotkeys versus ShareX startup log |
| winshotx.com | published Windows | Expanded ZIP / logical app bundle | 151.771 MiB | 7.625 MiB | 0.05× | 199.04× | below 10× |
| winshotx.com | published Windows | Portable ZIP | 66.657 MiB | 3.641 MiB | 0.05× | 183.09× | below 10× |
| winshotx.com | published Windows | Setup download | 49.516 MiB | 2.928 MiB | 0.06× | 169.14× | below 10× |
| winshotx.com | candidate | Rust-linked executable | 1.109 MiB | 7.625 MiB | 6.88× | - | Rust-linked EXE versus expanded portable package |
| Windows Snipping Tool | published Windows | Reported readiness | 87.34 ms | 1,054.56 ms | - | - | workload profiles or machines differ |
| Windows Snipping Tool | published Windows | Reported readiness p95 | 193.47 ms | 1,997.97 ms | - | - | workload profiles or machines differ |
| Windows Snipping Tool | candidate | Reported readiness | 77.50 ms | 1,054.56 ms | - | - | workload profiles or machines differ |
| Windows Snipping Tool | candidate | Reported readiness p95 | 90.36 ms | 1,997.97 ms | - | - | workload profiles or machines differ |
| Windows Snipping Tool | candidate | Rust-linked executable | 1.109 MiB | 584.624 MiB | 527.22× | - | Rust-linked EXE versus expanded main package |
| Windows Snipping Tool | candidate | Reported readiness | 77.50 ms | 1,054.56 ms | 13.61× | - | Standalone tray and hotkeys versus responsive Snipping Tool home window |
| Shottr | native macOS probe | Executable | 0.158 MiB | 5.672 MiB | - | - | workload profiles or machines differ |
| Shottr | native macOS probe | Expanded ZIP / logical app bundle | 0.161 MiB | 6.930 MiB | 43.17× | - | probe bundle has prototype feature scope |
| Shottr | native macOS probe | Idle physical footprint | 10.579 MiB | 58.954 MiB | - | - | workload profiles or machines differ |
| Shottr | WinShot X macOS M4 Kernel Lab Round 4 | Fresh 1080p full-display capture | 9.99 ms | - | 1.70× | - | Kernel Lab handoff ratio. The checked-in Shottr baseline lacks this timing. |
| Shottr | WinShot X macOS M4 Kernel Lab Round 4 | Direct 800×600 region capture, pooled | 8.80 ms | - | 2.00× | - | Kernel Lab handoff ratio. The checked-in Shottr baseline lacks this timing. |
| Shottr | candidate | Idle CPU | 0.00011273% | 0.00018% of one core | - | - | workload profiles or machines differ |
| Shottr | candidate | Idle physical footprint | 12.063255 MiB | 58.954 MiB | - | - | workload profiles or machines differ |
| CleanShot X | native macOS probe | Expanded ZIP / logical app bundle | 0.161 MiB | 73.373 MiB | 457.06× | - | probe bundle has prototype feature scope |
| CleanShot X | native macOS probe | Idle physical footprint | 10.579 MiB | 202.892 MiB | - | - | workload profiles or machines differ |
| CleanShot X | candidate | Allocated app bundle | 0.882813 MiB | 73.758 MiB | - | - | workload profiles or machines differ |
| CleanShot X | candidate | Idle CPU | 0.00011273% | 0.033% of one core | - | - | workload profiles or machines differ |
| CleanShot X | candidate | Idle physical footprint | 12.063255 MiB | 202.892 MiB | - | - | workload profiles or machines differ |
| CleanShot X | candidate | Allocated app bundle | 0.882813 MiB | 73.758 MiB | 83.55× | - | Allocated app bundles with different feature coverage |
| Apple Screenshot | WinShot X macOS M4 Kernel Lab Round 4 | Fresh 1080p full-display capture | 9.99 ms | 155.63 ms | 15.58× | - | Fresh capture versus a timed PNG file workflow |
| Apple Screenshot | WinShot X macOS M4 Kernel Lab Round 4 | Direct 800×600 region capture, pooled | 8.80 ms | 84.80 ms | 9.64× | - | Pooled region capture versus a timed PNG file workflow |
| Apple Screenshot | WinShot X macOS M4 Kernel Lab Round 4 | Direct 800×600 region capture, fastest batch | 8.50 ms | 84.80 ms | 9.98× | - | Fastest region batch versus median PNG file workflow |
