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
| rust | 102 | 102 | pass |
| windows | 311 | 380 | blocked |
| macos | 350 | 380 | blocked |

## Six-competitor comparison

These ratios describe measured workload or package differences. Release parity requires matched tests.

| Competitor | WinShot X result | Comparison basis |
| --- | --- | --- |
| ShareX | Rust-linked executable 524.10×<br>Reported readiness 29.27× | Rust-linked EXE versus expanded portable package<br>Standalone tray and hotkeys versus ShareX startup log |
| winshotx.com | Rust-linked executable 7.73× | Rust-linked EXE versus expanded portable package |
| Windows Snipping Tool | Rust-linked executable 593.02×<br>Reported readiness 12.22× | Rust-linked EXE versus expanded main package<br>Standalone tray and hotkeys versus responsive Snipping Tool home window |
| Shottr | Fresh 1080p full-display capture 1.70×<br>Direct 800×600 region capture, pooled 2.00× | Kernel Lab handoff ratio. The checked-in Shottr baseline lacks this timing. |
| CleanShot X | No candidate ratio | Matching evidence pending |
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
| ShareX | windows | feature parity | — | - | blocked | reference: feature coverage audit absent or incomplete |
| winshotx.com | windows | size | — | - | blocked | candidate: metric absent; reference value 7995392 |
| winshotx.com | windows | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| winshotx.com | windows | feature parity | — | - | blocked | reference: feature coverage audit absent or incomplete |
| Windows Snipping Tool | windows | size | — | - | blocked | candidate: metric absent; reference value 613022329 |
| Windows Snipping Tool | windows | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Windows Snipping Tool | windows | feature parity | — | - | blocked | reference: feature coverage audit absent or incomplete |
| Shottr | macos | size | — | - | blocked | benchmark environments differ |
| Shottr | macos | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Shottr | macos | feature parity | — | - | blocked | reference: feature coverage audit absent or incomplete |
| CleanShot X | macos | size | 19234399/621427 | 1.00× | pass | 2485708 vs 76937596 bytes |
| CleanShot X | macos | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| CleanShot X | macos | feature parity | — | - | blocked | reference: feature coverage audit absent or incomplete |
| Apple Screenshot | macos | size | — | - | blocked | workload profiles differ |
| Apple Screenshot | macos | startup | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | capture latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | idle ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | active ram | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | cpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | gpu | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | scrolling reliability | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | ocr latency | — | - | blocked | candidate: metric absent; reference: metric absent |
| Apple Screenshot | macos | feature parity | — | - | blocked | reference: feature coverage audit absent or incomplete |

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

| Measurement | Windows | macOS | Rust | WinShot X shared Rust core Round 6 on Apple M4 | WinShot X macOS M4 Kernel Lab Round 4 | WinShot X macOS M4 matched endpoints | WinShot X macOS RC5 | WinShot X Windows desktop v1.7.0 | WinShot X Native Windows v7 | WinShot X Native Windows v8 (Round 7) | WinShot X 2.0.0 Dell verification | WinShot X macOS Settings v2 handoff | WinShot X M4 benchmark handoff |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Version | WinShot X Native Windows Wave 4 | WinShot X macOS Round 12 on Apple M3 | 0.1.0-rust-core-round-7-track-a | WinShot X shared Rust core Round 6 on Apple M4 | WinShot X macOS M4 Kernel Lab Round 4 | WinShot X macOS M4 matched endpoints | WinShot X macOS RC5 | WinShot X Windows desktop v1.7.0 | WinShot X Native Windows v7 | WinShot X Native Windows v8 (Round 7) | WinShot X 2.0.0 Dell verification | WinShot X macOS Settings v2 handoff | WinShot X M4 benchmark handoff |
| Machine | Dell XPS 14 DA14260 | MacBook Pro | Dell XPS 14 DA14260, Windows x64 MSVC, Intel Core Ultra X7 358H (16 logical processors), Balanced power plan, Rust 1.98.1 | Mac mini M4 | Mac mini M4 | Mac mini M4 | macOS | Windows x64 | Dell XPS 14 DA14260 | Dell XPS 14 DA14260 | Dell XPS 14 DA14260 | MacBook Pro | Mac mini M4 |
| Expanded ZIP / logical app bundle | - | 2.371 MiB | - | - | - | 1.995 MiB | - | 151.529 MiB | - | - | - | - | - |
| Allocated app bundle | - | 2.379 MiB | - | - | - | - | - | - | - | - | - | - | - |
| Executable | 0.427 MiB | - | - | - | - | 0.105 MiB | - | - | - | - | - | - | - |
| Idle private RAM | 6.301 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set | 17.906 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle physical footprint | - | 11.220 MiB | - | - | - | 11.454 MiB | - | - | - | - | - | - | - |
| Idle CPU | - | 0% of one core | - | - | - | 0% of one core | - | - | - | - | - | 0.00002% | - |
| Reported readiness | 86.32 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Offline 1080p OCR median | - | - | - | - | - | 43.66 ms | - | - | - | - | - | - | - |
| Offline 1080p OCR p95 | - | - | - | - | - | 46.98 ms | - | - | - | - | - | - | - |
| OCR lines recognized | - | - | - | - | - | 12 lines | - | - | - | - | - | - | - |
| 4K60 H.264 hardware encode frames | - | 240 frames | - | - | - | 240 frames | - | - | - | - | - | - | - |
| 4K60 H.264 dropped frames | - | - | - | - | - | 0 frames | - | - | - | - | - | - | - |
| 4K60 H.264 burst throughput | - | - | - | - | - | 60.93 fps | - | - | - | - | - | - | - |
| 4K60 H.264 burst CPU | - | - | - | - | - | 1.28% of one core | - | - | - | - | - | - | - |
| 4K60 H.264 paced throughput | - | - | - | - | - | 59.25 fps | - | - | - | - | - | - | - |
| 4K60 H.264 paced CPU | - | - | - | - | - | 1.44% of one core | - | - | - | - | - | - | - |
| 1080p full-display PNG median | - | - | - | - | - | 21.17 ms | - | - | - | - | - | - | - |
| 1080p full-display PNG p95 | - | - | - | - | - | 22.11 ms | - | - | - | - | - | - | - |
| 800×600 region PNG median | - | - | - | - | - | 13.12 ms | - | - | - | - | - | - | - |
| 800×600 region PNG p95 | - | - | - | - | - | 14.02 ms | - | - | - | - | - | - | - |
| Warm .winshot editor on screen | - | 110.58 ms | - | - | - | - | - | - | - | - | - | - | - |
| 12-line OCR latency | - | 34.85 ms | - | - | - | - | - | - | - | - | - | - | - |
| 4K H.264 encode throughput | - | 56.8864 fps | - | - | - | - | - | - | - | - | - | - | - |
| 4K H.264 encode CPU | - | 1.76606% of one core | - | - | - | - | - | - | - | - | - | - | - |
| 4K H.264 encode dropped frames | - | 0 frames | - | - | - | - | - | - | - | - | - | - | - |
| XCTests passed | - | 261 tests | - | 121 tests | - | - | 80 tests | - | - | - | - | 152 tests | - |
| XCTests total | - | 275 tests | - | 121 tests | - | - | 80 tests | - | - | - | - | 152 tests | - |
| Rust-linked executable | 0.986 MiB | - | - | - | - | - | - | - | 1.319 MiB | 1.309 MiB | 1.375 MiB | - | - |
| Rust-linked readiness | 115.10 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Rust-linked readiness p95 | 138.74 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| 4K60 H.264 and AAC throughput including finalize | 82.309 fps | - | - | - | - | - | - | - | - | 65.968 fps | - | - | - |
| Rust-linked 4K60 H.264 and AAC throughput including finalize | 53.601 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| Fresh 1080p full-display capture | - | - | - | - | 9.99 ms | - | - | - | - | - | - | - | - |
| Direct 800×600 region capture, pooled | - | - | - | - | 8.80 ms | - | - | - | - | - | - | - | - |
| Direct 800×600 region capture, fastest batch | - | - | - | - | 8.50 ms | - | - | - | - | - | - | - | - |
| Apple lossless png capture and save | - | - | - | - | - | - | - | - | - | - | - | - | 96.90 ms |
| Apple lossless png size | - | - | - | - | - | - | - | - | - | - | - | - | 733 KB |
| Arm64 dylib size | - | - | - | 654.281 KiB | - | - | - | - | - | - | - | - | - |
| Blur 4k | - | - | 14.34 ms | 5.86 ms | - | - | - | - | - | - | - | - | - |
| Blur 4k in place | - | - | 9.48 ms | 6.43 ms | - | - | - | - | - | - | - | - | - |
| Clone 4k | - | - | 4.92 ms | 0.68 ms | - | - | - | - | - | - | - | - | - |
| Compiler warnings | - | 0 warnings | - | - | - | - | - | - | - | - | - | - | - |
| Direct region 800x600 trials | - | - | - | - | 350 trials | - | - | - | - | - | - | - | - |
| Dmg size | - | - | - | - | - | - | 0.997000 MiB | - | - | - | - | - | - |
| Entry to hotkeys ready | - | - | - | - | - | - | - | - | 6.79 ms | 5.30 ms | - | - | - |
| Entry to hotkeys ready round8 | 3.96 ms | - | - | - | - | - | - | - | - | 3.96 ms | - | - | - |
| Entry to inputs ready | - | - | - | - | - | - | - | - | 6.96 ms | 5.39 ms | - | - | - |
| Entry to inputs ready linked round10 | 4.42 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready linked round11 | 3.94 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready linked round12 | 2.53 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready linked round9 | 5.85 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready round7 | 5.63 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready round8 | 4.03 ms | - | - | - | - | - | - | - | - | 4.03 ms | - | - | - |
| Entry to inputs ready rust linked round7 | 5.39 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready rust linked track a round7 | 3.18 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready standalone round10 | 4.42 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready standalone round11 | 2.69 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready standalone round12 | 2.31 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready standalone round9 | 6.45 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Entry to inputs ready track a round7 | 3.17 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes linked round15 | 1.917 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes linked round16 | 1.975 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes linked round17 | 1.998 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes linked round18 | 2.124 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes linked round19 | 2.138 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes linked round20 | 2.093 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes linked round20b | 2.143 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes standalone round15 | 1.235 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes standalone round16 | 1.297 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes standalone round17 | 1.319 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes standalone round18 | 1.449 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes standalone round19 | 1.464 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes standalone round20 | 1.416 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Exe bytes standalone round20b | 1.465 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size linked round10 | 1.609 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size linked round11 | 1.670 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size linked round12 | 1.805 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size linked round13 | 1.884 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size linked round14 | 1.901 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size linked round9 | 1.557 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size round7 | 0.660 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size rust linked round7 | 1.309 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size rust linked round8 | 1.437 MiB | - | - | - | - | - | - | - | - | 1.437 MiB | - | - | - |
| Executable size rust linked track a round7 | 1.366 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size standalone | - | - | - | - | - | - | - | - | - | - | 0.724 MiB | - | - |
| Executable size standalone round10 | 0.925 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size standalone round11 | 0.985 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size standalone round12 | 1.124 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size standalone round13 | 1.202 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size standalone round14 | 1.220 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size standalone round9 | 0.873 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Executable size track a round7 | 0.718 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Expanded msix size | - | - | - | - | - | - | - | 147.531 MiB | - | - | - | - | - |
| Fresh full 1080p p95 | - | - | - | - | 12.69 ms | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu | 16.076% of one core | - | - | - | - | - | - | - | - | 24.051% of one core | - | - | - |
| H264 aac 4k cpu linked round10 | 5.653% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu linked round11 | 20.168% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu linked round12 | 9.428% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu linked round13 | 32.102% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu linked round14 | 22.641% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu linked round20 | 30.088% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu linked round20b | 24.736% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu linked round9 | 17.36% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu round7 | 31.125% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu round8 | 16.703% of one core | - | - | - | - | - | - | - | - | 16.703% of one core | - | - | - |
| H264 aac 4k cpu rust linked | 20.938% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu rust linked round7 | 24.051% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu rust linked track a round7 | 10.234% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu standalone round10 | 15.664% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu standalone round11 | 21.123% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu standalone round12 | 26.187% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu standalone round13 | 21.379% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu standalone round14 | 14.398% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu standalone round20 | 21.902% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu standalone round20b | 24.631% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu standalone round9 | 26.782% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k cpu track a round7 | 19.607% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round10 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round11 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round12 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round13 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round14 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round15 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round16 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round17 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round18 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round19 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round20 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round20b | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames linked round9 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames round8 | 0 frames | - | - | - | - | - | - | - | - | 0 frames | - | - | - |
| H264 aac 4k dropped frames standalone round10 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round11 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round12 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round13 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round14 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round15 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round16 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round17 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round18 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round19 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round20 | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k dropped frames standalone round20b | 0 frames | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round10 | 72.353 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round11 | 73.758 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round12 | 90.508 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round13 | 85.015 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round14 | 48.3 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round15 | 77.316 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round16 | 75.041 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round17 | 38.606 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round18 | 78.895 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round19 | 76.74 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round20 | 64.188 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round20b | 79.154 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps linked round9 | 78.424 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps round7 | 72.436 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps round8 | 75.46 fps | - | - | - | - | - | - | - | - | 75.46 fps | - | - | - |
| H264 aac 4k fps rust linked round7 | 65.968 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps rust linked track a round7 | 65.495 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round10 | 75.185 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round11 | 95.428 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round12 | 91.417 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round13 | 60.812 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round14 | 42.53 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round15 | 74.029 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round16 | 76.046 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round17 | 58.546 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round18 | 75.082 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round19 | 69.469 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round20 | 80.1 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round20b | 75.668 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps standalone round9 | 79.108 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 aac 4k fps track a round7 | 75.292 fps | - | - | - | - | - | - | - | - | - | - | - | - |
| H264 compositor drops | - | - | - | - | 0 frames | - | - | - | - | - | - | - | - |
| H264 compositor footprint | - | - | - | - | 92.810000 MiB | - | - | - | - | - | - | - | - |
| H264 compositor frames | - | - | - | - | 300 frames | - | - | - | - | - | - | - | - |
| H264 encoder footprint | - | - | - | - | 17.140000 MiB | - | - | - | - | - | - | - | - |
| Idle cpu first 60s | - | 0.000088% of one core | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round10 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round11 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round12 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round13 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round14 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round15 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round16 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round17 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round18 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round19 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round20 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round20b | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu linked round9 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu rust linked | - | - | - | - | - | - | - | - | - | 0% of one core | - | - | - |
| Idle cpu rust linked round8 | 0% of one core | - | - | - | - | - | - | - | - | 0% of one core | - | - | - |
| Idle cpu standalone round10 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round11 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round12 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round13 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round14 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round15 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round16 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round17 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round18 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round19 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round20 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round20b | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle cpu standalone round9 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle footprint 60s | - | - | - | - | - | 11.454 MiB | - | - | - | - | - | - | - |
| Idle private bytes linked round15 | 6.262 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes linked round16 | 6.266 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes linked round17 | 6.285 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes linked round18 | 6.301 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes linked round19 | 6.273 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes linked round20 | 6.270 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes linked round20b | 6.281 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes standalone round15 | 6.270 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes standalone round16 | 6.246 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes standalone round17 | 6.254 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes standalone round18 | 6.316 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes standalone round19 | 6.289 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes standalone round20 | 6.270 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private bytes standalone round20b | 6.301 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private linked round10 | 6.156 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private linked round11 | 6.117 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private linked round12 | 6.152 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private linked round13 | 6.273 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private linked round14 | 6.281 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private linked round9 | 6.156 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private round7 | 6.309 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private rust linked | 6.348 MiB | - | - | - | - | - | - | - | 6.312 MiB | 6.328 MiB | - | - | - |
| Idle private rust linked round7 | 6.328 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private rust linked round8 | 6.148 MiB | - | - | - | - | - | - | - | - | 6.148 MiB | - | - | - |
| Idle private rust linked track a round7 | 6.137 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private standalone round10 | 6.176 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private standalone round11 | 6.141 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private standalone round12 | 6.145 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private standalone round13 | 6.223 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private standalone round14 | 6.254 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private standalone round9 | 6.238 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle private track a round7 | 6.156 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle ram | - | - | - | - | - | - | 11.563000 MiB | - | - | - | - | 11.130000 MiB | - |
| Idle working set bytes linked round20 | 19.316 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set bytes linked round20b | 19.352 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set bytes standalone round20 | 19.359 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set bytes standalone round20b | 19.406 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set linked round10 | 18.848 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set linked round11 | 18.812 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set linked round12 | 18.852 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set linked round13 | 19.250 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set linked round14 | 19.223 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set linked round9 | 18.867 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set round7 | 18.000 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set rust linked | 19.137 MiB | - | - | - | - | - | - | - | - | 17.898 MiB | - | - | - |
| Idle working set rust linked round7 | 17.898 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set rust linked round8 | 18.816 MiB | - | - | - | - | - | - | - | - | 18.816 MiB | - | - | - |
| Idle working set rust linked track a round7 | 18.848 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set standalone round10 | 18.867 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set standalone round11 | 18.844 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set standalone round12 | 18.855 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set standalone round13 | 19.199 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set standalone round14 | 19.223 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set standalone round9 | 18.871 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Idle working set track a round7 | 18.832 MiB | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready | 65.90 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready p95 | 74.79 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready p95 round7 | 106.06 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready p95 rust linked | 104.37 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready p95 rust linked round7 | 115.83 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready p95 rust linked track a round7 | 68.38 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready p95 track a round7 | 74.22 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready round7 | 99.95 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready rust linked | 87.98 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready rust linked round7 | 103.18 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready rust linked track a round7 | 56.23 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Inputs ready track a round7 | 56.48 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch ready median linked round20 | 184.27 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch ready median linked round20b | 188.56 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch ready median standalone round20 | 182.25 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch ready median standalone round20b | 186.29 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch ready p95 linked round20 | 195.11 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch ready p95 linked round20b | 206.54 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch ready p95 standalone round20 | 235.55 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch ready p95 standalone round20b | 196.47 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready | - | - | - | - | - | - | - | - | 172.42 ms | 103.18 ms | - | - | - |
| Launch to inputs ready linked round10 | 78.17 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready linked round11 | 64.01 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready linked round12 | 43.54 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready linked round13 | 144.39 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready linked round14 | 130.50 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready linked round9 | 120.15 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 | - | - | - | - | - | - | - | - | 397.96 ms | 115.83 ms | - | - | - |
| Launch to inputs ready p95 linked round10 | 86.71 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 linked round11 | 82.99 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 linked round12 | 48.47 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 linked round13 | 250.22 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 linked round14 | 249.29 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 linked round9 | 212.40 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 round8 | 80.10 ms | - | - | - | - | - | - | - | - | 80.10 ms | - | - | - |
| Launch to inputs ready p95 standalone round10 | 90.31 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 standalone round11 | 56.35 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 standalone round12 | 40.83 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 standalone round13 | 121.76 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 standalone round14 | 292.38 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready p95 standalone round9 | 122.72 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready round8 | 66.12 ms | - | - | - | - | - | - | - | - | 66.12 ms | - | - | - |
| Launch to inputs ready standalone round10 | 76.72 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready standalone round11 | 47.93 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready standalone round12 | 37.24 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready standalone round13 | 109.17 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready standalone round14 | 160.25 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Launch to inputs ready standalone round9 | 112.00 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Lossless png capture and save | - | - | - | - | - | - | - | - | - | - | - | - | 21.30 ms |
| Lossless png size | - | - | - | - | - | - | - | - | - | - | - | - | 565 KB |
| Lossless png size reduction | - | - | - | - | - | - | - | - | - | - | - | - | 23% |
| Lossless png speedup high | - | - | - | - | - | - | - | - | - | - | - | - | 5.3 ? |
| Lossless png speedup low | - | - | - | - | - | - | - | - | - | - | - | - | 4.5 ? |
| Metal crop 400x400 | - | - | - | - | 0.23 ms | - | - | - | - | - | - | - | - |
| Metal crop 400x400 p95 | - | - | - | - | 0.47 ms | - | - | - | - | - | - | - | - |
| Msix size | - | - | - | - | - | - | - | 63.333 MiB | - | - | - | - | - |
| Native idle cpu | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Native idle cpu round7 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Native idle cpu rust linked | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Native idle cpu rust linked round7 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Native idle cpu rust linked track a round7 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Native idle cpu track a round7 | 0% of one core | - | - | - | - | - | - | - | - | - | - | - | - |
| Native tray idle private | - | - | - | - | - | - | - | 5.758 MiB | - | - | - | - | - |
| Native tray ready | - | - | - | - | - | - | - | 152.21 ms | - | - | - | - | - |
| Ocr 12 line exact runs | - | 20 trials | - | - | - | - | - | - | - | - | - | - | - |
| 12-line OCR latency p95 | - | 40.01 ms | - | - | - | - | - | - | - | - | - | - | - |
| Ocr exact lines | - | - | - | - | 12 lines | - | - | - | - | - | - | - | - |
| Ocr exact runs | - | - | - | - | - | 20 trials | - | - | - | - | - | - | - |
| Ocr qr 1080p | - | - | - | - | 16.72 ms | - | - | - | - | - | - | - | - |
| Ocr qr 1080p p95 | - | - | - | - | 17.54 ms | - | - | - | - | - | - | - | - |
| Peak idle cpu | - | - | - | - | - | - | 0.000065% | - | - | - | - | - | - |
| Post editor memory | - | - | - | - | - | - | - | - | - | - | - | - | 12.140000 MiB |
| Project 1080p | - | - | 3.65 ms | - | - | - | - | - | - | - | - | - | - |
| Project 1080p reload | - | - | 3.15 ms | 0.67 ms | - | - | - | - | - | - | - | - | - |
| Project 1080p save | - | - | 0.01 ms | 0.01 ms | - | - | - | - | - | - | - | - | - |
| Project 8x7 | - | - | 0.02 ms | 0.01 ms | - | - | - | - | - | - | - | - | - |
| Project save reload | - | - | - | 0.68 ms | - | - | - | - | - | - | - | - | - |
| Qr 424x424 | - | - | 0.42 ms | - | - | - | - | - | - | - | - | - | - |
| Qr decode | - | - | - | 0.14 ms | - | - | - | - | - | - | - | - | - |
| Qr rotations passed | - | - | - | - | 4 rotations | - | - | - | - | - | - | - | - |
| Reported readiness p95 | 94.41 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Ready p95 round7 | 165.60 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Ready p95 rust linked round7 | 177.10 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Ready p95 rust linked track a round7 | 136.16 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Ready p95 track a round7 | 135.51 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Ready round7 | 160.45 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Ready rust linked round7 | 163.92 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Ready rust linked track a round7 | 106.90 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Ready track a round7 | 109.20 ms | - | - | - | - | - | - | - | - | - | - | - | - |
| Rust check warnings | - | - | 0 warnings | 0 warnings | - | - | - | - | - | - | 0 warnings | - | - |
| Rust release tests passed | - | 127 tests | 119 tests | 117 tests | - | - | 57 tests | - | - | - | 119 tests | - | - |
| Rust release tests total | - | 127 tests | - | 117 tests | - | - | 57 tests | - | - | - | 119 tests | - | - |
| Scroll 960x720 | - | - | 1.30 ms | - | - | - | - | - | - | - | - | - | - |
| Scroll stitch | - | - | - | 0.11 ms | - | - | - | - | - | - | - | - | - |
| Seeded mosaic 4k | - | - | 6.75 ms | 1.38 ms | - | - | - | - | - | - | - | - | - |
| Seeded mosaic 4k in place | - | - | 2.48 ms | 0.81 ms | - | - | - | - | - | - | - | - | - |
| Self test passed | 20 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round10 | 193 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round11 | 223 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round12 | 253 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round13 | 254 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round14 | 257 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round15 | 258 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round16 | 261 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round17 | 261 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round18 | 265 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round19 | 265 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round20 | 265 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round20b | 268 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed linked round9 | 163 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed round7 | 61 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed rust linked | 21 checks | - | - | - | - | - | - | - | 33 checks | 106 checks | 117 checks | - | - |
| Self test passed rust linked round7 | 106 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed rust linked round8 | 147 checks | - | - | - | - | - | - | - | - | 147 checks | - | - | - |
| Self test passed rust linked track a round7 | 124 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone | - | - | - | - | - | - | - | - | - | - | 71 checks | - | - |
| Self test passed standalone round10 | 142 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round11 | 172 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round12 | 202 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round13 | 203 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round14 | 206 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round15 | 207 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round16 | 210 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round17 | 210 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round18 | 214 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round19 | 214 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round20 | 214 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round20b | 217 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed standalone round9 | 112 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test passed track a round7 | 78 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total | 20 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round10 | 193 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round11 | 223 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round12 | 253 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round13 | 254 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round14 | 257 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round15 | 258 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round16 | 261 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round17 | 261 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round18 | 265 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round19 | 265 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round20 | 265 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round20b | 268 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total linked round9 | 163 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total round7 | 61 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total rust linked | 21 checks | - | - | - | - | - | - | - | 33 checks | 106 checks | 117 checks | - | - |
| Self test total rust linked round7 | 106 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total rust linked round8 | 147 checks | - | - | - | - | - | - | - | - | 147 checks | - | - | - |
| Self test total rust linked track a round7 | 124 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone | - | - | - | - | - | - | - | - | - | - | 71 checks | - | - |
| Self test total standalone round10 | 142 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round11 | 172 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round12 | 202 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round13 | 203 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round14 | 206 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round15 | 207 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round16 | 210 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round17 | 210 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round18 | 214 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round19 | 214 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round20 | 214 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round20b | 217 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total standalone round9 | 112 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Self test total track a round7 | 78 checks | - | - | - | - | - | - | - | - | - | - | - | - |
| Shared fixtures passed | - | 86 cases | 86 fixtures | 86 cases | - | - | 86 fixtures | - | - | - | 86 fixtures | - | - |
| Shared fixtures total | - | 86 cases | 86 fixtures | 86 cases | - | - | 86 fixtures | - | - | - | 86 fixtures | - | - |
| Shottr post editor memory | - | - | - | - | - | - | - | - | - | - | - | - | 243.000000 MiB |
| Shottr post editor memory ratio | - | - | - | - | - | - | - | - | - | - | - | - | 20.02 ? |
| Signed bundle size | - | - | - | - | - | - | 2.043000 MiB | - | - | - | - | - | - |
| Warm editor draw | - | 5.00 ms | - | - | - | - | 8.16 ms | - | - | - | - | - | - |
| Webp 4k | - | - | 2.76 ms | 0.62 ms | - | - | - | - | - | - | - | - | - |
| Windows release tests failed | - | - | - | - | - | - | - | 0 tests | - | - | - | - | - |
| Windows release tests passed | - | - | - | - | - | - | - | 4,029 tests | - | - | - | - | - |
| Windows release tests skipped | - | - | - | - | - | - | - | 2 tests | - | - | - | - | - |
| Winshot ffi.dll | - | - | 0.554 MiB | - | - | - | - | - | - | - | - | - | - |
| Winshot ffi.dll.lib | - | - | 0.008 MiB | - | - | - | - | - | - | - | - | - | - |
| Winshot ffi.lib | - | - | 4.506 MiB | - | - | - | - | - | - | - | - | - | - |
| Zip size | - | - | - | - | - | - | - | 64.388 MiB | - | - | - | - | - |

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
| ShareX | WinShot X Windows desktop v1.7.0 | Expanded ZIP / logical app bundle | 151.529 MiB | 516.674 MiB | - | - | workload profiles or machines differ |
| ShareX | candidate | Idle private RAM | 6.301 MiB | 107.561 MiB | - | - | workload profiles or machines differ |
| ShareX | candidate | Idle working set | 17.906 MiB | 224.025 MiB | - | - | workload profiles or machines differ |
| ShareX | candidate | Reported readiness | 86.32 ms | 2,526.72 ms | - | - | workload profiles or machines differ |
| ShareX | candidate | Reported readiness p95 | 94.41 ms | 4,544.76 ms | - | - | workload profiles or machines differ |
| ShareX | candidate | Rust-linked executable | 0.986 MiB | 516.674 MiB | 524.10× | - | Rust-linked EXE versus expanded portable package |
| ShareX | candidate | Reported readiness | 86.32 ms | 2,526.72 ms | 29.27× | - | Standalone tray and hotkeys versus ShareX startup log |
| winshotx.com | published Windows | Expanded ZIP / logical app bundle | 151.771 MiB | 7.625 MiB | 0.05× | 199.04× | below 10× |
| winshotx.com | published Windows | Portable ZIP | 66.657 MiB | 3.641 MiB | 0.05× | 183.09× | below 10× |
| winshotx.com | published Windows | Setup download | 49.516 MiB | 2.928 MiB | 0.06× | 169.14× | below 10× |
| winshotx.com | WinShot X Windows desktop v1.7.0 | Expanded ZIP / logical app bundle | 151.529 MiB | 7.625 MiB | - | - | workload profiles or machines differ |
| winshotx.com | candidate | Rust-linked executable | 0.986 MiB | 7.625 MiB | 7.73× | - | Rust-linked EXE versus expanded portable package |
| Windows Snipping Tool | published Windows | Reported readiness | 87.34 ms | 1,054.56 ms | - | - | workload profiles or machines differ |
| Windows Snipping Tool | published Windows | Reported readiness p95 | 193.47 ms | 1,997.97 ms | - | - | workload profiles or machines differ |
| Windows Snipping Tool | candidate | Reported readiness | 86.32 ms | 1,054.56 ms | - | - | workload profiles or machines differ |
| Windows Snipping Tool | candidate | Reported readiness p95 | 94.41 ms | 1,997.97 ms | - | - | workload profiles or machines differ |
| Windows Snipping Tool | candidate | Rust-linked executable | 0.986 MiB | 584.624 MiB | 593.02× | - | Rust-linked EXE versus expanded main package |
| Windows Snipping Tool | candidate | Reported readiness | 86.32 ms | 1,054.56 ms | 12.22× | - | Standalone tray and hotkeys versus responsive Snipping Tool home window |
| Shottr | native macOS probe | Executable | 0.158 MiB | 5.672 MiB | - | - | workload profiles or machines differ |
| Shottr | native macOS probe | Expanded ZIP / logical app bundle | 0.161 MiB | 6.930 MiB | 43.17× | - | probe bundle has prototype feature scope |
| Shottr | native macOS probe | Idle physical footprint | 10.579 MiB | 58.954 MiB | - | - | workload profiles or machines differ |
| Shottr | WinShot X macOS M4 Kernel Lab Round 4 | Fresh 1080p full-display capture | 9.99 ms | - | 1.70× | - | Kernel Lab handoff ratio. The checked-in Shottr baseline lacks this timing. |
| Shottr | WinShot X macOS M4 Kernel Lab Round 4 | Direct 800×600 region capture, pooled | 8.80 ms | - | 2.00× | - | Kernel Lab handoff ratio. The checked-in Shottr baseline lacks this timing. |
| Shottr | WinShot X macOS M4 matched endpoints | Executable | 0.105 MiB | 5.672 MiB | 54.12× | 1.00× | 10× met |
| Shottr | WinShot X macOS M4 matched endpoints | Expanded ZIP / logical app bundle | 1.995 MiB | 6.930 MiB | 3.47× | 2.88× | below 10× |
| Shottr | WinShot X macOS M4 matched endpoints | Idle CPU | 0% of one core | 0.00018% of one core | - | - | workload profiles or machines differ |
| Shottr | WinShot X macOS M4 matched endpoints | Idle physical footprint | 11.454 MiB | 58.954 MiB | 5.15× | 1.94× | below 10× |
| Shottr | candidate | Expanded ZIP / logical app bundle | 2.371 MiB | 6.930 MiB | - | - | workload profiles or machines differ |
| Shottr | candidate | Idle CPU | 0% of one core | 0.00018% of one core | - | - | workload profiles or machines differ |
| Shottr | candidate | Idle physical footprint | 11.220 MiB | 58.954 MiB | - | - | workload profiles or machines differ |
| Shottr | WinShot X macOS Settings v2 handoff | Idle CPU | 0.00002% | 0.00018% of one core | - | - | workload profiles or machines differ |
| CleanShot X | native macOS probe | Expanded ZIP / logical app bundle | 0.161 MiB | 73.373 MiB | - | - | workload profiles or machines differ |
| CleanShot X | native macOS probe | Idle physical footprint | 10.579 MiB | 202.892 MiB | - | - | workload profiles or machines differ |
| CleanShot X | WinShot X macOS M4 matched endpoints | Expanded ZIP / logical app bundle | 1.995 MiB | 73.373 MiB | - | - | workload profiles or machines differ |
| CleanShot X | WinShot X macOS M4 matched endpoints | Idle CPU | 0% of one core | 0.033% of one core | - | - | workload profiles or machines differ |
| CleanShot X | WinShot X macOS M4 matched endpoints | Idle physical footprint | 11.454 MiB | 202.892 MiB | - | - | workload profiles or machines differ |
| CleanShot X | candidate | Allocated app bundle | 2.379 MiB | 73.758 MiB | 31.00× | 1.00× | 10× met |
| CleanShot X | candidate | Expanded ZIP / logical app bundle | 2.371 MiB | 73.373 MiB | 30.95× | 1.00× | 10× met |
| CleanShot X | candidate | Idle CPU | 0% of one core | 0.033% of one core | - | - | workload profiles or machines differ |
| CleanShot X | candidate | Idle physical footprint | 11.220 MiB | 202.892 MiB | 18.08× | 1.00× | 10× met |
| CleanShot X | WinShot X macOS Settings v2 handoff | Idle CPU | 0.00002% | 0.033% of one core | - | - | workload profiles or machines differ |
| Apple Screenshot | WinShot X macOS M4 Kernel Lab Round 4 | Fresh 1080p full-display capture | 9.99 ms | 155.63 ms | 15.58× | - | Fresh capture versus a timed PNG file workflow |
| Apple Screenshot | WinShot X macOS M4 Kernel Lab Round 4 | Direct 800×600 region capture, pooled | 8.80 ms | 84.80 ms | 9.64× | - | Pooled region capture versus a timed PNG file workflow |
| Apple Screenshot | WinShot X macOS M4 Kernel Lab Round 4 | Direct 800×600 region capture, fastest batch | 8.50 ms | 84.80 ms | 9.98× | - | Fastest region batch versus median PNG file workflow |
| Apple Screenshot | WinShot X macOS M4 matched endpoints | 1080p full-display PNG median | 21.17 ms | 157.58 ms | 7.45× | 1.34× | below 10× |
| Apple Screenshot | WinShot X macOS M4 matched endpoints | 1080p full-display PNG p95 | 22.11 ms | 168.27 ms | 7.61× | 1.31× | below 10× |
| Apple Screenshot | WinShot X macOS M4 matched endpoints | 800×600 region PNG median | 13.12 ms | 82.87 ms | 6.31× | 1.58× | below 10× |
| Apple Screenshot | WinShot X macOS M4 matched endpoints | 800×600 region PNG p95 | 14.02 ms | 93.40 ms | 6.66× | 1.50× | below 10× |
