# Round 15 Windows desktop audit

The baseline passes 211 of 350 desktop checks. The contract also defines 30 browser checks, which this Windows desktop run excludes. Use the candidate report for the final pass count.


This round verifies 10 additional desktop checks. 129 desktop checks remain open.
A partial implementation or an untested behavior stays open. Each row records the implementation or evidence gap checked in this round.

## Capture

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| CAP-001 | Region capture | Verified in the Round 15 candidate report. |
| CAP-002 | Window capture | Visible-window selection exists. An overlapping-window fixture has to prove that the chosen window supplies the pixels. |
| CAP-003 | Fullscreen capture | Desktop composition exists. An arranged-display capture with offsets and gaps needs verification. |
| CAP-004 | Display capture | Secondary-display selection and display-only pixels lack live evidence. |
| CAP-006 | All-in-one capture | The selector has routing controls. All three destinations and saved-selection reuse need one full live exercise. |
| CAP-007 | Window capture with desktop background | Wallpaper treatment and all three padding presets lack a verified window-capture route. |
| CAP-008 | Fullscreen self-timer | The countdown exists. Pass-through input and clean fullscreen output need verification. |
| CAP-009 | Region self-timer | The region timer exists. A frame change during the countdown needs an exact output comparison. |
| CAP-010 | Window snapping | Window snapping exists. Switching eligible targets through overlaps needs verification. |
| CAP-011 | UI element snapping | Accessible-child selection and fallback to the containing window need verification. |
| CAP-012 | Frozen selector | Verified in the Round 15 candidate report. |
| CAP-013 | Selector crosshair modes | The selector has three modes. The matching behavior across the three DPI levels needs live evidence. |
| CAP-014 | Selector loupe | The magnifier renders source pixels. Edge placement and pixel sampling need comparison on the live selector. |
| CAP-018 | Multi-region capture | The selector tracks one rectangle. Disjoint selection and delivery are missing. |
| CAP-020 | Desktop icon hiding | Scoped icon hiding exists. Success, cancellation and failure restoration need live desktop checks. |
| CAP-021 | Selector input and focus | Selection input works in the live fixtures. Foreground restoration to another application needs explicit evidence. |
| CAP-025 | Window shadow trimming | Rounded-window shadow-only removal lacks an end-to-end pixel comparison. |
| CAP-026 | Fresh capture and backend fallback | Retry paths exist. Fresh pixels after sleep, display changes and forced failure need separate tests. |
| CAP-027 | Selector aspect ratio and size bar | The selector has a readout and the recorder has ratio presets. Selector-side dimension entry and ratio behavior need a complete implementation. |
| CAP-028 | Selector guide and readout | The selector has cutout and size labels. Contrast and edge placement need live proof. |

## Desktop scrolling

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| SCR-008 | Scroll viewport and target pane | Manual frame capture exists. Nested-pane targeting needs a live fixture. |
| SCR-009 | Scrolling controls and status | A floating panel exists. Start, stop, cancel and recoverable failure need live evidence. |
| SCR-010 | Automatic scroll calibration | Automatic calibration across fast and slow panes lacks a verified runtime path. |
| SCR-011 | Manual scroll and recovery | Manual frame capture exists. Lost tracking, continuation and partial output lack live evidence. |
| SCR-014 | Scrolling post-capture routing | Quick Access receives stitched output. The other screenshot routing choices need full coverage. |

## Text and QR

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| OCR-001 | Local region OCR | Local Windows OCR exists. Controlled region text, clipboard and configured feedback lack one live test. |
| OCR-007 | QR precedence and link action | Rust QR recognition and link UI exist. QR precedence, fallback and explicit link activation need an end-to-end test. |
| OCR-008 | Image text selection | Word, span and select-all interactions need cursor and keyboard verification. |
| OCR-009 | OCR empty and unavailable results | No-text feedback exists. Denied and missing-language states need separate feedback and clipboard tests. |

## Color

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| CLR-001 | Live screen eyedropper | The picker samples a frozen frame. Sampling a changing desktop and other displays remains open. |
| CLR-002 | Screen color grid and preview | A magnified grid and color swatch exist. Exact neighbors, loupe center and mode switching lack live evidence. |
| CLR-008 | Color copy and recent colors | Verified in the Round 15 candidate report. |

## Recording

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| REC-001 | Record selected area | The live output opens as video. Exact encoded pixels from a moving fixture in the selected crop need comparison. |
| REC-002 | Record display | Correct display source through monitor changes needs implementation or live evidence. |
| REC-005 | Record GIF | GIF recording options exist. Output timing and palette under live recording need a verified fixture. |
| REC-006 | Microphone selector | A microphone input exists. Explicit device selection and device-loss fallback lack verification. |
| REC-007 | System audio | System audio can be requested. A known desktop tone with on and off comparisons is missing. |
| REC-008 | Mic plus system audio and mono | Two identifiable inputs and mono downmix lack end-to-end evidence. |
| REC-009 | Webcam selector and compositing | Webcam compositing exists. Camera selection, fullscreen and placement and resize need proof. |
| REC-010 | Cursor capture and hide on typing | Cursor inclusion exists. Suppression during typing lacks an encoded-output check. |
| REC-011 | Click highlight | Click overlays exist. Encoded pulse position and the off comparison need proof. |
| REC-012 | Keystroke overlay | Shortcut overlays exist. Placement and ordinary-typing exclusion need controlled encoded frames. |
| REC-013 | Recording countdown | The recording countdown needs start-transition and clean encoded-frame evidence. |
| REC-014 | Pause and resume | A complete pause and resume workflow across capture, audio and elapsed time remains open. |
| REC-015 | Stop and finish | The live test stops from the HUD and opens the video. Tray stop, one output and restored state need full coverage. |
| REC-016 | Recording control bar and timer | The HUD and controls exist. Mode, focus, pause, stop and timer need a full high-DPI exercise. |
| REC-017 | Dimming and Do Not Disturb | Excluded-area dimming and restoration of Do Not Disturb remain open. |
| REC-018 | Remember recording area | Recording-specific saved bounds and display-churn recovery need a full test. |
| REC-019 | Native FPS, quality and resolution | Native FPS and quality options exist. Metadata coverage for DPI and both maximum resolutions is incomplete. |
| REC-020 | Camera-on and hardware fallback | Windows Graphics Capture fallback exists. Camera-on and unavailable camera or GPU paths need hardware evidence. |
| REC-021 | Recording resource denial | Distinct permission-denied states and recovery need screen, camera and microphone checks. |
| REC-022 | Interrupted recording recovery | Valid and invalid partial recording recovery after force termination remains open. |
| REC-023 | Finalizer file collisions and cleanup | Destination collision and cleanup after failed finalization need a complete fixture. |

## Video editing

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| VID-002 | Video thumbnails and time labels | A preview and time range exist. A thumbnail timeline and narrow-layout comparison need coverage. |
| VID-005 | Converted video export | Trim and convert exists. Selected codec and quality need export UI and file metadata proof. |
| VID-006 | Video export audio | Audio can be retained. Removal, channel and quality choices need full export coverage. |
| VID-008 | Video export cancellation and destination | A save picker exists. Cancellation and existing-destination protection need end-to-end proof. |
| VID-009 | Video open and reveal output | Completed-export open, reveal and missing-file recovery need a live test. |

## GIF editing

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| GIF-009 | GIF export and cancellation | GIF output exists. Collision and cancel checks need to prove that the source and prior files survive. |

## Quick Access

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| QAC-004 | Quick Access annotate | Image and video editor routes have live coverage. The GIF route and returned changes for the selected card need full proof. |
| QAC-015 | Quick Access native share and Blip | The storage payload passes its self-test. No Windows Share window appeared in the live run. No Blip path is verified. |
| QAC-017 | Quick Access drag-out | Verified in the Round 15 candidate report. |

## Pins

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| PIN-001 | Pin creation and topmost placement | Topmost image pins exist. Overlay, editor, last capture and file entry points need complete verification. |
| PIN-002 | Pin drag, resize and opacity | Live tests verify movement, zoom, opacity and unchanged source pixels on one display. A pin wider than a second display’s work area can still extend beyond that display when moved there. |
| PIN-005 | Pin appearance | Verified in the Round 15 candidate report. |

## History

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| HIS-004 | History grid and adaptive layout | The thumbnail grid reflows. List mode and large-data focus and source indicators need full evidence. |
| HIS-005 | History incremental load | History is capped at 20 items and decodes its thumbnails before showing the window. Incremental load remains open. |
| HIS-006 | History quick preview | Thumbnails exist. A selection-following quick preview for still and media files remains open. |
| HIS-007 | History restore, copy, edit and pin | Open-to-edit, image copy and bulk pin exist. Restore and the per-file validity rules lack full proof. |
| HIS-008 | History rotate and rename | Per-record rotate and collision-safe rename with index updates remain open. |
| HIS-009 | History print and share | Per-record print and native sharing remain open. |
| HIS-010 | History open, Open With and reveal | Opening the editor exists. The default app, registered chooser and Explorer reveal are missing from the History grid. |
| HIS-011 | History multi-select and delete | Bulk selection and delete exist. Range and additive behavior and preservation of other items need proof. |
| HIS-012 | History empty states and window placement | Empty rendering exists. Restoring usable window bounds after a display change needs proof. |
| HIS-013 | Recent tray captures | Recent History item previews and actions in the tray need implementation or evidence. |

## System integration

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| OS-001 | Tray/menu-bar launcher | Tray launch and menu work. Idle, recording and update status plus deferred editor startup need combined evidence. |
| OS-002 | Global hotkeys and conflicts | Live hotkeys work. OS conflicts, clearing and resetting need full runtime verification. |
| OS-003 | Start at login | The Settings path applies startup registration. Current-user registration and a real next login need verification. |
| OS-004 | Single-instance activation | Forwarding exists. Second launch, files and URL commands need exact-once proof together. |
| OS-005 | Native host worker startup | The tray defers the capture backend. Cold startup with action ordering and preservation needs verification. |
| OS-006 | Native host settings reload and teardown | Hotkey registration and shutdown exist. Configuration reload and worker teardown need a live end-to-end check. |
| OS-007 | File-manager Edit with WinShot | Native file editing exists. Explorer context installation and single supported-file filtering remain open. |
| OS-009 | URL scheme registration | The native command parser handles URLs. Installed-channel registration remains open. |
| OS-012 | URL action dispatch | URL routing exists. All documented CLI and URL entries need executable coverage. |
| OS-013 | Capture privacy permissions | Permission handling needs rejection, revocation and restoration checks for screen and inputs. |
| OS-015 | System desktop visibility toggle | Desktop icon handling exists during capture. An independent visibility command and restore behavior need verification. |
| OS-016 | Capture and recording notifications | Notification route selection including denial fallback needs live verification. |
| OS-017 | Capture sound | Sound options exist. Enabled and disabled output and capture audio exclusion need proof. |
| OS-018 | First-run welcome and version | About shows version and license. One-time welcome and notices need verification. |
| OS-019 | Update detection and channel handoff | Stable per-platform release lookup and correct update handoff remain open. |
| OS-020 | Package installs, upgrade and uninstall | Native packaging, upgrade setting retention and uninstall registration cleanup remain open. |
| OS-021 | App exit and temporary files | Process exit exists. Owned temp cleanup and preservation of completed files need verified teardown. |

## Settings and save behavior

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| SET-002 | Settings runtime truth | The full control inventory lacks per-setting runtime evidence. |
| SET-003 | Hidden compatibility settings | Verified in the Round 15 candidate report. |
| SET-004 | Settings navigation and high DPI | The eight top tabs pass at the current display scale. Narrow, high-DPI, focus and accessibility checks remain. |
| SET-007 | Destination folder and prompting | Export location selection works. Prompt, unwritable folder and cancellation need complete runtime evidence. |
| SET-010 | Local data and privacy | Isolated per-user paths work in the harness. An audit of defaults, logs and local-only workflows needs completion. |

## Individual settings controls

| Check | Behavior | Round 15 assessment |
| --- | --- | --- |
| CFG-019 | Record Audio | Verification requires the saved setting after reopen and known microphone tone in the recording with each setting. |
| CFG-020 | Launch At Startup | Verification requires the saved setting after reopen and per-user startup entry and the next login. |
| CFG-025 | Hide Desktop Icons During Capture | Verification requires the saved setting after reopen and icon visibility during capture and restore on every exit path. |
| CFG-026 | Record System Audio | Verification requires the saved setting after reopen and known desktop tone in encoded audio with each setting. |
| CFG-027 | Show Click Highlights | Verification requires the saved setting after reopen and pulse positions and disabled encoded frames. |
| CFG-028 | Show Keystrokes | Verification requires the saved setting after reopen and enabled and disabled encoded shortcut overlays. |
| CFG-029 | Keystrokes Command Only | Verification requires the saved setting after reopen and ordinary typing exclusion with command-only enabled. |
| CFG-030 | Keystroke Position | Verification requires the saved setting after reopen and multiple distinct overlay positions in encoded frames. |
| CFG-031 | Hide Cursor When Typing | Verification requires the saved setting after reopen and cursor suppression during real typing. |
| CFG-032 | Recording Countdown Seconds | Verification requires the saved setting after reopen and both countdown delays and clean encoded frames. |
| CFG-034 | Webcam Overlay Position | Verification requires the saved setting after reopen and all camera corners, fullscreen and off in encoded frames. |
| CFG-035 | Webcam Overlay Size Percent | Verification requires the saved setting after reopen and two measured camera overlay sizes. |
| CFG-036 | Recording Microphone Device | Verification requires the saved setting after reopen and specific microphone input identified in the output. |
| CFG-037 | Recording Webcam Device | Verification requires the saved setting after reopen and specific webcam feed identified in the output. |
| CFG-046 | Check For Updates On Startup | Verification requires the saved setting after reopen and the startup update request with the setting on and off. |
| CFG-047 | Play Sounds | Verification requires the saved setting after reopen and capture sound playback and silence. |
| CFG-048 | Shutter Sound | Verification requires the saved setting after reopen and the chosen sound sample in the capture path. |
| CFG-049 | Show Tray Icon | Verification requires the saved setting after reopen and icon visibility and an alternate route to reopen Settings. |
| CFG-050 | Ask For Name After Capture | Verification requires the saved setting after reopen and prompt accept, cancel and generated names. |
| CFG-051 | Notify Style OCR | Verification requires the saved setting after reopen and each OCR notification style. |
| CFG-052 | Notify Style Copy | Verification requires the saved setting after reopen and each copy notification style. |
| CFG-053 | Notify Style Save | Verification requires the saved setting after reopen and each save notification style. |
| CFG-054 | Screenshot Background | Verification requires the saved setting after reopen and saved screenshot margins for each background choice. |
| CFG-055 | Screenshot Background Color | Verification requires the saved setting after reopen and two background colors in saved pixels. |
| CFG-056 | Screenshot Background Shadow | Verification requires the saved setting after reopen and the background shadow on and off in saved pixels. |
| CFG-057 | Trim Window Shadow | Verification requires the saved setting after reopen and rounded-window corner shadow pixels with trimming on and off. |
| CFG-058 | Freeze Screen | Verification requires the saved setting after reopen and the live selector with freezing on and off. |
| CFG-063 | Window Capture Background | Verification requires the saved setting after reopen and wallpaper used around captured windows with the choice on and off. |
| CFG-064 | Window Capture Padding | Verification requires the saved setting after reopen and all padding margins in actual output. |
| CFG-077 | Overlay Move To Active Screen | Verification requires the saved setting after reopen and active and fixed card placement on multiple displays. |
| CFG-080 | Overlay Close After Dragging | Verified in the Round 15 candidate report. |
| CFG-082 | Show Recording Controls | Verification requires the saved setting after reopen and record controls on and off with stop still available. |
| CFG-084 | Scale HiDPI Video | Verification requires the saved setting after reopen and native and 1x dimensions from the same high-DPI capture. |
| CFG-085 | Remember Last Selection | Verification requires the saved setting after reopen and recording bounds remembered or discarded across restarts. |
| CFG-086 | Dim Screen While Recording | Verification requires the saved setting after reopen and outside-area dimming and clean encoded pixels. |
| CFG-087 | Do Not Disturb While Recording | Verification requires the saved setting after reopen and restored notification state after stopping or failing a recording. |
| CFG-088 | Recording Max Resolution | Verification requires the saved setting after reopen and both output resolution limits and preserved aspect. |
| CFG-089 | Record Audio Mono | Verification requires the saved setting after reopen and mono output and stereo downmix from a known source. |
| CFG-093 | Pinned Rounded Corners | Verified in the Round 15 candidate report. |
| CFG-094 | Pinned Shadow | Verified in the Round 15 candidate report. |
| CFG-095 | Pinned Border | Verified in the Round 15 candidate report. |
| CFG-098 | Hotkey Pin Last | Verification requires the saved setting after reopen and last-pin shortcut after bind, unbind and restart with conflict feedback. |
