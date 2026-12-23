# Round 20 & Round 20B Windows desktop audit

Windows passed **311 of 380 contracts**, up 38 from Round 19 (14 in Round 20 and 24 in Round 20B). All 287 prior entries are unchanged. Scrolling passes all 15 contracts, and the Round 20B recording controls, countdown, pause/resume, GIF palette/timing, scaling/resolution cap, remembered area, file collision, cursor hide-on-typing, click highlight, and keystroke overlay contracts now pass on the Rust-linked Windows build.

The full desktop run passed **103 cases**, failed one (`quick-access-each-menu-command`, Windows Share broker) and blocked one (`color-sample-each-connected-display`, single connected display). All 99 prior passes and all four new Round 20B cases passed in a single unbroken 105-case run. The [current report](windows-e2e-results.json) and [Round 20 report](round20-windows-e2e-results.json) are identical. The [Windows candidate](../candidates/windows-native-wave4.json) records the individual case links and both benchmark profiles.

## Live checks

The Windows runner used SendInput on the Dell XPS 14 DA14260 (1920 × 1200 at 120 DPI / 125% scaling), with a synthetic fixture, a fresh isolated profile, the fresh 4K60 self-test video fixture, and the Rust-linked build. It ran with `-NoComparisons` because the reference images are absent in this checkout. Settings cases save through the visible dialog, restart WinShot, reopen Settings and verify persistence. The [Round 20 cases](round20-cases.ps1), [Round 20B cases](round20b-cases.ps1), [media verifier](verify_recording.py), and [desktop results](round20-windows-e2e-results.json) identify the assertions and local evidence.

| Contracts | Observed behavior |
| --- | --- |
| SCR-008, SCR-010 | The selected 360 × 300 child pane received the wheel events. Its parent received zero. At 30 and 135 px per tick, the largest calibrated steps were four ticks and one tick respectively. Both stopped at a 540 px displacement after three unchanged frames. A small overlapping window paused the operation before any scroll. |
| SCR-009, SCR-011 | Start, progress, cancellation without output and Finish worked on the floating panel. A jump beyond overlap paused tracking. Manual scrolling back to 120 px resumed stitching. After another gap, Keep partial exported only the 420 accepted rows. |
| SCR-014 | The file-only run left the clipboard unchanged and opened no card or editor. The combined route produced a PNG, clipboard image, Quick Access card and editor. The harness checked three pixels on every row of the 840-row file and clipboard images. |
| CAP-011 | In window selection, Tab selected the UI Automation bounds of a 231 × 77 button. Enter captured those dimensions. Pointing outside the button fell back to the whole fixture. |
| CAP-020, CFG-025, OS-015 | The desktop icon list hid during capture and returned to its previous visibility after save, Escape and unsuccessful OCR. An already-hidden list stayed hidden. With the setting off, visibility did not change. The runner verified restoration in a final cleanup block. |
| OS-017, CFG-047, CFG-048 | The same region capture exercised Default, Classic, Subtle, Silent and disabled audio. The host records the actual resource only after PlaySoundW succeeds. The observed IDs were 201, 202, 203, 0 and 0. A fresh recording process reported no shutter during system audio capture and 203 after H.264 and AAC finalization. These checks measure API playback and ordering. They do not measure speaker output. |
| CFG-049 | The shell returned empty icon bounds after hiding the tray icon and nonempty bounds after restoring it. A second launch opened Settings in both states. |
| HIS-009 | The system Print dialog opened for a History selection. When Windows Share did not request data, the explicit Blip fallback opened a new Blip window with the exact selected file on its command line. The test closed the window without choosing a recipient. |
| REC-001, REC-007, REC-013, REC-014, REC-015, REC-016, CFG-026, CFG-032, CFG-082 | `recording-countdown-pause-and-stop` exercised 2 s countdown cancellation without leftover output, 2 s and 1 s countdown timing within ±300 ms, HUD Tab+Space focus activation and timer freeze across a 1.65 s pause, 660 Hz active vs 1320 Hz paused system audio isolation, HUD Stop and tray menu Stop when `ShowRecordingControls=0`, and zero unexpected pixels in decoded 640 × 360 H.264/AAC and silent H.264 frames. Native self-test `REC-016` (`TestRecordingHud`) also verified high-DPI (120 DPI) focus ring pixels for all four live controls and countdown rendering. |
| REC-005 | `recording-gif-palette-and-timing` recorded the changing blue-to-gold fixture as an optimized 480 × 270 palette-mode (`P`) GIF at 6 fps (`160`/`170` ms frame delays within 10 ms of exact cadence), 7–25 colors per frame (`<= 32`), and zero unexpected pixels. |
| REC-018, REC-019, REC-023, CFG-084, CFG-085, CFG-088 | `recording-size-area-and-collision` verified native 640 × 360 @ 30 fps vs 1x HiDPI-scaled 512 × 288 @ 60 fps at 120 DPI, remembered recording area restoration across host restart, safe recovery from an off-screen `LastRecordingRegion`, clearing saved geometry when `RememberLastSelection=0`, 720p max-resolution capping of a 1440 × 810 source to 1280 × 720 (preserved 16:9 aspect) vs original 1440 × 810, and collision auto-numbering to `r20b-collision (2).mp4` while preserving both the existing recording and an unrelated partial file. Native self-test `REC-023` (`TestRecordingCollision`) verified failed temporary cleanup. |
| REC-010, REC-011, REC-012, CFG-027, CFG-028, CFG-029, CFG-030, CFG-031 | `recording-overlays-and-cursor` decoded three takes against a solid SeaGreen fixture to verify cyan cursor visibility and suppression during typing when `HideCursorWhenTyping=1` vs staying visible when `0`, cyan click highlight rings at `(180, 180)` only when `RecordClicks=1`, command-only suppression of plain typing (`A`, `B`) while rendering `F2` at top-left (`KeystrokePosition=0`) vs rendering the typing indicator at lower-right (`KeystrokePosition=5`) when `KeystrokesCommandOnly=0`, and full suppression when all overlays are off. Every setting persisted across host restart and Settings reopen. |

## Windows Share

QAC-015 remains open. Both Quick Access and History offered the selected file to the Windows broker. A standalone probe with a foreground HWND reproduced the problem in STA and MTA. Windows reported Share support and returned S_OK from ShowShareUIForWindow, but no DataRequested callback arrived. Explorer's own Share toolbar command also failed to present a sheet. The cause of the missing sheet remains unresolved.

The app now revokes an unanswered request after five seconds and offers Blip when its Windows app execution alias is installed. The runner checks the filename, the new process command line and the visible window. Quick Access still requires the Windows sheet for a passing result. The harness excludes Explorer folder windows because their Share button and selected filename can otherwise satisfy the accessibility query.

## Measurement method

Windows 11 26H2 build 26300.10253, Intel Arc B390, 16 logical processors. The benchmark launches 20 hidden tray processes per build under isolated `WINSHOT_X_ROAMING_ROOT` and `WINSHOT_X_LOCAL_ROOT` directories. Idle memory follows a 10-second settle, with CPU measured over three seconds against one logical processor. The hardware encoder processes 120 frames at 3840 × 2160 with AAC. Throughput includes finalization. The drop count compares the 120 expected frames with H.264 packets reported by ffprobe.

| Build | Self-tests | EXE bytes | Median / p95 launch (ms) | Idle private / working set (bytes) | Idle CPU | 4K60 fps | Encode CPU | Drops |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MT-Size (Round 20B) | 217/217 | 1,536,512 | 186.2919 / 196.4734 | 6,606,848 / 20,348,928 | 0% | 75.668 | 24.631% | 0 |
| MT-Size-Rust (Round 20B) | 268/268 | 2,247,168 | 188.5562 / 206.5357 | 6,586,368 / 20,291,584 | 0% | 79.154 | 24.736% | 0 |

Both builds compiled without warnings. The Rust release workspace passed 129 tests without warnings. All 86 fixture cases in 66 files matched.

Relative to Round 20, standalone and linked binaries grew by 52,224 and 52,736 bytes for the new recording session controls, countdown/pause HUD, resolution/HiDPI scaling, keystroke/cursor overlays, and self-tests. Standalone median launch rose 4.0405 ms while p95 fell 39.0815 ms; linked median launch rose 4.2886 ms and p95 rose 11.4235 ms. Linked 4K60 throughput improved by +14.966 fps while encode CPU fell 5.352 percentage points (standalone changed by −4.432 fps and +2.729 percentage points). Both builds maintained 0% idle CPU and 0 dropped 4K60 frames.

## Open checks

Windows reported one display, so cross-monitor color sampling remains blocked. `QAC-015` (Windows Share sheet from Quick Access) remains open due to the host OS broker not firing `DataRequested`. Microphone/webcam device-specific recording (`REC-006`, `REC-008`, `REC-009`, `REC-020`, `REC-021`, `REC-022`), dimming/DND (`REC-017`, `CFG-086`, `CFG-087`), display recording (`REC-002`), startup/update/protocol/Explorer/sleep/hotplug contracts remain open for subsequent rounds. The isolated scorecard run with `--out-dir` parsed 311 Windows passes and 69 missing contracts without input errors.
