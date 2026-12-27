# WinShot X Capture browser extension (v2.0.0)

WinShot X Capture is a local-first Manifest V3 extension unified with **WinShot X 2.0.0**
for Windows and macOS. It captures real browser pixels at full HiDPI/DPR scale, stores
large captures as tiles, validates coverage and overlap confidence, provides a standalone
Survey-styled annotation editor and color picker, and exports PNG, JPEG, WebP, or
searchable PDF locally without a cloud service.

## Build and test

```powershell
npm install
npm run build:extension
npm run test:extension
```

The unpacked package is generated at `browser-extension/dist/winshot-capture` (shipping
`manifest.json`, `LICENSE`, `THIRD_PARTY_NOTICES.md`, `src/`, and `icons/` — without
development `docs/` or `README.md`). Automated extension tests use Puppeteer's supported
Chrome-for-Testing extension API and a fresh temporary profile. Branded Chrome and Edge
run isolated fixture smoke tests.

## Permissions

Declared in `manifest.json`:

- **Required permissions:** `activeTab`, `alarms`, `contextMenus`, `downloads`,
  `scripting`, `storage`, `tabs`, `webNavigation`
- **Host permissions:** `<all_urls>` (for all-tab batches and permitted cross-origin
  frame capture)
- **Optional permissions:** `nativeMessaging` (enables direct `com.kalvoe.winshotx`
  desktop bridge with ACK/error status; not required for zero-setup `winshot://` handoff)

WinShot X does not use debugger access or transmit captured pixels to any external service.

## Desktop integration (Windows & macOS)

- **Native Messaging (`com.kalvoe.winshotx`):** Optional host manifests and registration
  docs live in `browser-extension/native-host/`. When installed and permitted, the
  extension sends captures and browser-window capture commands directly with explicit
  ACK/error feedback.
- **Zero-setup fallback:** When Native Messaging is not installed or permitted, **Open in
  WinShot X** and **Pin in WinShot X** copy the composited PNG to the clipboard and invoke
  `winshot://load-clipboard?then=edit` (or `then=pin` / `then=overlay`). **Browser window**
  falls back cleanly to `winshot://capture-window`.
- **Auto-open desktop:** Enable **Auto-open captures in WinShot X desktop** in Settings
  (`src/options.html`) or popup quick settings.

## Keyboard shortcuts (Windows & macOS)

Shortcuts in the popup are populated dynamically from `chrome.commands.getAll()` and
formatted for the current OS via `chrome.runtime.getPlatformInfo()`:

| Action | Windows / Linux default | macOS default |
| --- | --- | --- |
| Entire page | `Alt+Shift+1` | `⌃⇧1` (`MacCtrl+Shift+1`) |
| Visible viewport | `Alt+Shift+3` | `⌃⇧3` (`MacCtrl+Shift+3`) |
| Drag a selection | `Alt+Shift+4` | `⌃⇧4` (`MacCtrl+Shift+4`) |
| Repeat last / Stop | `Ctrl+Shift+S` | `⌃⇧S` (`MacCtrl+Shift+S`, avoids `⌘⇧S` Save As) |

In element and region pickers, both `Ctrl` and `⌘` (`metaKey`) work for exact-node
selection, hover highlight, and square-aspect lock so macOS users never trigger context
menus.

## Standalone Editor, Color Picker, History & Settings

- **Editor (`src/editor.html`):** Survey-styled quick annotation layer (Select, Arrow,
  Line, Rectangle, Ellipse, Text, Counter, Redact with Blur/Pixelate/Blackout, Crop),
  8-handle white corner circles + 28×8 edge pill grips, 20 px white/blue rotate handle with
  stem, live editable 60×28 degree pill, zero-jump Preset↔Spectrum color picker, Undo/Redo,
  Canvas Fill (`Auto`, `Transparent`, `White`, `Black`, `Custom`), Zoom Rail & live pixel
  readout, inline Copy checkmark feedback (`Ctrl/Cmd+C`), Copy text / QR scan, and desktop
  handoff.
- **Color Picker (`src/color.html`):** Eyedropper with one-click copy rows for HEX, RGB,
  HSL, and CMYK, live WCAG 2.1 + APCA contrast against white, black, and custom background
  (with Set Background & Swap), and persisted recent swatches.
- **History (`src/history.html`):** Thumbnail cards with inline Copy, Open in WinShot X,
  Save PNG, and Delete actions plus filtering, pagination, and retention pruning.
- **Options (`src/options.html`):** WinShot X-styled settings page for desktop handoff,
  capture safety limits, scroll settle timeout, filename templates, JPEG/WebP quality,
  default Canvas Fill, and PDF export defaults.
