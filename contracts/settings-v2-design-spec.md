# WinShot X Settings v2

Use the same tab order, card order, labels and interactions on macOS and Windows. Map file pickers, login items, permissions and key names to the host OS. Show the Windows name for the same action where it differs from the Mac name.

## Window

- Default content size 760 × 740 logical pixels. Minimum size 736 × 560.
- Use a fixed row of eight icon buttons. The labels in order are **General**, **Shortcuts**, **Quick Access**, **Recording**, **Screenshots**, **Annotate**, **Advanced**, **About**. Use the WinShot glyphs Gear, Keyboard, TaskView, Video, Camera, Pen, Sliders and Info.
- Center each 17 px glyph over an 11 px semibold label. Use a 49 px button height, 3 px gap, and 9 px corner radius. Use #25384F for the selected tab. Keep the active tab visible and expose it to assistive technology.
- Put the page title at the top of the scroll area. Use 25 px semibold text, 24 px side insets, 18 px top inset and 13 px between cards.
- Use #1C1C1E for the background, #262628 for cards, #38383B for fields and keycaps, #F2F2F4 for text, 70% white for secondary text and 12% white for dividers. Use #0A84FF for switches and #0A73E0 for filled action buttons and selected corners.
- Give cards 14 px corners, a 1 px border and 16 px horizontal and 13 px vertical padding. Use 13 px semibold group labels and 12–13 px controls. Put the label on the left and the switch, select box or field on the right. Use blue pill switches with a visible focus state and readable labels.
- Keep **Restore defaults** at bottom left and **Done** at bottom right. Confirm a reset and apply it to the current page only. Disable reset on Advanced and About. Switches, selections and shortcut changes save at once. Commit free-form fields when leaving the page or closing the window.

## Tabs

### General

1. **App behavior** has Start WinShot at login, Check for updates on startup, Play a capture sound, Shutter sound, Show the menu bar icon (Windows uses the tray), Export location with Browse, and Hide desktop icons while capturing.
2. Below App behavior, put **After capture** on the left, with independent Screenshot and Recording columns. Show Quick Access, copy, save, annotate, pin, and open recording editor in that order. Show a dash in cells where the action does not apply.
3. In the 248 px right column, stack **Pinned images** and **Text capture**. Pinned images has Round pin corners, Show pin shadow, and Show pin border. Text capture has Join recognized lines and Detect links in recognized text.

### Shortcuts

Show registration status followed by one row per shortcut-capable command. Put the keycap and Clear button at the right. Click the keycap to record. Show the modifiers in host key order with spaces, such as **⌃ ⇧ 4** on Mac. Use **Unbound** for cleared shortcuts. Escape cancels. Check existing WinShot assignments and OS registration before saving, and keep the old binding on failure. Provide **Reset Shortcuts**.

### Quick Access

1. **Screen placement** has a 220 × 108 desktop preview with four named corner buttons. Highlight the chosen corner and show its name beside the preview. The card starts 16 logical pixels in from both edges of the active screen's work area. New cards stack toward the center from the selected edge. On upgrade, map the old left-side setting to bottom left and the old right-side setting to bottom right.
2. **Card behavior** has Card size (0–100%) and Dismiss after (0–300 seconds). Zero seconds keeps the card open.

### Recording

1. **Video preview** has the same four-corner picker for webcam position and a summary of the resolution limit, FPS, audio inputs and camera state. Changes update the summary as they occur. Use **Up to 1080p** and **Up to 4K** as long-edge limits and offer **30 FPS** and **60 FPS**. Preserve the aspect ratio and avoid upscaling. The webcam starts at bottom right for older settings. GIF output is capped at 30 FPS.
2. **Audio and camera** has System audio, Microphone and Camera.
3. **Pointer and keystrokes** has Show cursor, Show clicks and Show shortcuts.

### Screenshots

1. **Screenshot files** has the file format (PNG or WebP), editable File name template, token buttons and an example. Insert tokens at the caret in an active editor, or append when the field has no caret. **{date}** keeps the existing full UTC stamp, **{time}** uses UTC HH-mm-ss, **{kind}** uses the capture kind or “screenshot”, and **{id}** uses the first eight characters of the capture ID. Preserve the existing sanitization and suffix rules.
2. **Capture timer and history** has Capture timer (1–60 seconds), Keep local history, Maximum history items (1–10,000), and Keep history for days (0–3,650, with 0 for no age limit).

### Annotate

1. **Editor behavior** has Keep new editors above other windows and Draw arrows toward the start of the drag.
2. **Annotation shortcuts** directs users to the editor to change bindings and offers **Restore annotation shortcuts**.

### Advanced

Show host permission shortcuts, with one clear line of copy per permission. On macOS, use **Screen & System Audio Recording**, **Accessibility**, **Camera**, and **Microphone**. Each opens its own pane in System Settings.

### About

Show the actual WinShot asset from `src/WinShot/Assets/winshot.ico` at 84 × 84, version, **MIT · Open source**, and a link to the public source and license. In **Updates**, **Check for updates** queries stable releases for this platform. Show checking, up-to-date, available and error states in the window. Link to the matching release if a new version is available.
