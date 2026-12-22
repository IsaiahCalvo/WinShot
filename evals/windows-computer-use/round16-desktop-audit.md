# Round 16 Windows desktop audit

The Dell XPS run uses the Windows native builds and isolated profiles under `apps/windows-native/out/round16`. The desktop harness drives the app with Windows input and captures the live windows. The saved reports keep each case result and its evidence path. The shipped comparison images are unavailable in this checkout, so the run uses live screenshots and fixture assertions.

The final desktop run passes 61 cases, fails 1 case, and blocks 0. Windows Share accounts for the failure. Ten newly verified checks raise the Windows total to 231 of 380, with 119 of 350 desktop checks still open.

## History and pins

| Check | Desktop evidence |
| --- | --- |
| HIS-004 | Grid reflows at a narrower width. List mode draws thumbnails and source icons. Arrow keys move focus across the populated library. |
| HIS-005 | The library starts with 96 items. The harness reaches the view and preview controls in 367 ms while thumbnails load. Search reaches the last file. |
| HIS-006 | The preview follows the selected record. The live media case checks the GIF frame, still image, and source marker in the video frame. |
| HIS-007 | The live test restores, copies, edits, and pins a selected PNG. The media case checks that an animated entry disables invalid actions. |
| HIS-008 | A PNG rotates clockwise on disk. Renaming it to an existing name adds a suffix, preserves the existing file, and updates the History index. |
| HIS-009 | History uses the Windows print dialog and shares through the same Windows API as Quick Access. The Share sheet remains unverified. |
| HIS-010 | The shell case checks Explorer selection and the default viewer. The item case opens the registered-app chooser. |
| HIS-011 | Shift and Ctrl input select the expected files. Confirmed deletion removes exactly three records and leaves the other 93. The harness restores its recycled files after checking. |
| HIS-012 | The harness captures the empty library and no-match states. Saved off-screen bounds reopen inside the work area. |
| HIS-013 | The tray shows recent filenames, thumbnails, and actions. A missing file appears disabled. Restore opens the selected capture. Videos use cached Windows thumbnails and fall back to a file icon when the cache is empty. |
| PIN-001 | The overlay, editor, last capture, and file picker each create a pin with the expected pixels above an ordinary window. |
| PIN-002 | The self-test checks a smaller work area. The live run checks dragging, zoom, opacity, and unchanged source pixels on the connected display. Moving a pin onto a smaller physical display remains unverified. |

## Windows Share

Quick Access gives Windows the chosen file through the share request callback. The harness looks for a separate or hosted system surface, verifies the filename, takes a screenshot, and dismisses the surface when it appears. [Microsoft Windows Share integration](https://learn.microsoft.com/en-us/windows/apps/develop/windows-integration/integrate-sharesheet-send)

Windows 11 26H2 build 26300.10253 returns success through Windows' documented Share API. A separate foreground Win32 probe gets the same result in both COM apartment modes and receives no data request. Invoking the file's native Share command from a separate Win32 test window returns an invalid window handle error. The Dell run leaves QAC-015 and HIS-009 open.

## Dell XPS 14 DA14260 measurements

Each launch sample uses a fresh process and measures time until the tray and hotkeys are ready. Idle CPU measures one core. Encode throughput includes finalization. The output contains 120 H.264 video packets at 3840 x 2160 and 60 fps, plus AAC audio.

| Build | EXE bytes | Fresh launches | Launch median / p95 (ms) | Idle private / working set (bytes) | Idle CPU | Encode fps | Encode CPU | Dropped frames |
| --- | ---: | ---: | --- | --- | ---: | ---: | ---: | ---: |
| Standalone | 1,359,872 | 20 | 134.8892 / 151.5428 | 6,549,504 / 20,160,512 | 0% | 76.046 | 17.823% | 0 |
| Rust-linked | 2,070,528 | 20 | 116.6264 / 128.6509 | 6,569,984 / 20,176,896 | 0% | 75.041 | 15.633% | 0 |

The standalone executable grows by 65,024 bytes and the Rust-linked executable grows by 60,928 bytes compared with Round 15. Standalone encode throughput increases by 2.017 fps. Rust-linked encode throughput drops by 2.275 fps.

Both builds compile with zero warnings. Standalone self-tests pass 210 of 210. Rust-linked self-tests pass 261 of 261 on the verified build. The earlier Rust-linked benchmark run records one access-denied failure in the existing selector fixture. The Rust workspace passes 129 tests, and the shared fixture check validates 86 cases.

## Tracker and parity

The accepted features are HIS-004, HIS-005, HIS-006, HIS-007, HIS-008, HIS-010, HIS-011, HIS-012, HIS-013, and PIN-001.

Replaying the tracker against the Round 15 Windows candidate gives 24 gains, zero regressions, and zero missing measurements. The repository's older checkpoint replay reports zero regressions and remains blocked by 14 missing or unmatched installed-app and packaging measurements.

All 14 tracker unit tests pass against the input candidate. After the Round 16 update, 13 pass and one fails because it expects exactly 221 Windows features. The updated candidate has 231 verified features. Updating that shared assertion belongs with the combined scorecard update.
