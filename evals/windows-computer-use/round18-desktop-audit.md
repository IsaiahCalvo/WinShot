# Round 18 Windows desktop audit

The final full Dell XPS run passes 79 cases, fails one, and blocks one. Twelve verified features raise the Windows total from 241 to 253 of 380. The desktop harness uses real Windows input, synthetic fixtures, and isolated profiles under `apps/windows-native/out/`. Shipped comparison images are unavailable in this checkout.

## Product changes

- WinShot X draws its own notification card. Windows recorded the old tray notifications on this Dell without showing them.
- Timed captures show a click-through countdown that is gone before the capture. A delayed region capture selects first, then counts down.
- Window capture brings the picked window to the front before reading the screen. A window set to stay on top still covers it.
- The selector returns focus to the app it interrupted.
- Exit deletes the temporary files the app made for dragging and sharing.
- "Pin last capture" can have a shortcut, and the Shortcuts cards no longer overlap.

## Verified features

| Feature | Desktop evidence |
| --- | --- |
| PIN-002 | The pin moves inside the work area, stays inside it at maximum zoom, stays visible at minimum opacity, and copies unchanged source pixels. |
| OCR-001 | The copied text matches the target and the notification card is visible on screen. |
| OCR-009 | Blank, denied and missing-language targets each show their own message and leave the clipboard alone. Denial comes from a temporary input desktop. The missing language is `mi-NZ`. |
| CAP-002 | With another window overlapping it, the picked window's output has its exact size and its own pixels. |
| CAP-008 | The countdown starts at 3, passes a click through, and is absent from the output. |
| CAP-009 | A change made inside the selected region during the countdown appears in the result. |
| CAP-010 | The highlight moves from one overlapping window to the other. |
| CAP-014 | At the right display edge the loupe flips left and 180 magnified cells match the screen. |
| CAP-021 | After both Escape and a capture, focus returns to the other app and typing reaches it. |
| SET-010 | Settings and history land in the per-user roots and the process holds no network endpoints. The run redirects those roots; the default roots are `%APPDATA%` and `%LOCALAPPDATA%` in source. |
| OS-002 | A held shortcut produces a conflict message, the other shortcut works, unbound commands stay in the tray menu, and Restore defaults saves the default keys. |
| OS-021 | Exit releases the shortcut and windows, deletes the drag temporary, and keeps saved captures. |

## Open checks

- CLR-001. Windows reports one display.
- QAC-015 and HIS-009. The Windows Share sheet still does not appear on 26H2 build 26300.10253.

## Dell XPS 14 DA14260 measurements

Each row uses 20 new processes. Idle and encode CPU use one core as the denominator.

| Build | Round | EXE bytes | Launch median / p95 (ms) | Idle private / working set (bytes) | Idle CPU | Encode fps | Encode CPU | Dropped frames |
| --- | ---: | ---: | --- | --- | ---: | ---: | ---: | ---: |
| Standalone | 17 | 1,383,424 | 213.1742 / 660.6832 | 6,557,696 / 20,160,512 | 0% | 58.546 | 20.583% | 0 |
| Standalone | 18 | 1,519,104 | 190.6180 / 205.2668 | 6,623,232 / 20,262,912 | 0% | 75.082 | 18.575% | 0 |
| Rust-linked | 17 | 2,095,104 | 261.1342 / 690.1250 | 6,590,464 / 20,197,376 | 0% | 38.606 | 14.578% | 0 |
| Rust-linked | 18 | 2,226,688 | 185.5786 / 209.3359 | 6,606,848 / 20,320,256 | 0% | 78.895 | 28.764% | 0 |

Most of the executable growth is already in the starting commit, whose Rust-linked build is 2,221,056 bytes. This round adds 5,632 bytes to it.

The Round 17 encode dip does not reproduce. Runs of the same recorder code in this round range from about 57 to 86 fps, and most of the time goes to sample allocation, so the figure depends on machine load.

Both builds compile with zero warnings. Standalone self-tests pass 214 of 214 and Rust-linked self-tests pass 265 of 265. One earlier standalone run failed one clipboard check, and another failed one check when old self-test files were left in the output folder; both benchmark runs with a fresh output folder pass. The Rust release workspace passes 129 tests and 86 fixture cases validate.
