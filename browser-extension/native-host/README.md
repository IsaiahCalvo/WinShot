# WinShot X Native Messaging Host (`com.kalvoe.winshotx`)

WinShot X Capture works out of the box without Native Messaging by copying PNGs to the clipboard and launching `winshot://load-clipboard?then=edit` (or `pin` / `overlay`) and `winshot://capture-window`.

Installing the optional Native Messaging host upgrades desktop handoff with direct ACK/error reporting, zero-clipboard image transfer, and explicit window-capture confirmation on both Windows and macOS.

## Host Manifest Templates

- Windows: [`com.kalvoe.winshotx.win.json`](com.kalvoe.winshotx.win.json)
- macOS: [`com.kalvoe.winshotx.mac.json`](com.kalvoe.winshotx.mac.json)

Replace `<WINSHOT_EXTENSION_ID>` with the loaded extension ID (and `<USER>` on Windows).

## Registration Paths

### Windows (HKCU — no admin required)
Register the manifest path under:
- Chrome: `HKCU\Software\Google\Chrome\NativeMessagingHosts\com.kalvoe.winshotx`
- Edge: `HKCU\Software\Microsoft\Edge\NativeMessagingHosts\com.kalvoe.winshotx`
- Brave: `HKCU\Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\com.kalvoe.winshotx`

Set the key's `(Default)` string value to the full path of `com.kalvoe.winshotx.win.json`.

### macOS (per-user — no sudo required)
Copy `com.kalvoe.winshotx.mac.json` as `com.kalvoe.winshotx.json` into:
- Chrome: `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.kalvoe.winshotx.json`
- Edge: `~/Library/Application Support/Microsoft Edge/NativeMessagingHosts/com.kalvoe.winshotx.json`
- Brave: `~/Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts/com.kalvoe.winshotx.json`
- Arc: `~/Library/Application Support/Arc/User Data/NativeMessagingHosts/com.kalvoe.winshotx.json`

## Wire Protocol (Chrome Native Messaging stdio)

Standard Chrome Native Messaging framing: 32-bit unsigned little-endian length prefix followed by UTF-8 JSON.

### Requests (Extension -> Host)
- Ping:
  ```json
  { "protocolVersion": 2, "source": "winshot-x-extension", "command": "ping" }
  ```
- Capture browser window:
  ```json
  { "protocolVersion": 2, "source": "winshot-x-extension", "command": "capture-window", "tabId": 123 }
  ```
- Image handoff:
  ```json
  {
    "protocolVersion": 2,
    "source": "winshot-x-extension",
    "command": "handoff-image",
    "then": "edit",
    "title": "Page title",
    "sourceUrl": "https://example.com",
    "fileName": "capture-001",
    "mimeType": "image/png",
    "imageBase64": "<base64-png>"
  }
  ```

### Responses (Host -> Extension)
- Success:
  ```json
  { "ok": true, "version": "2.0.0", "platform": "win32", "message": "Opened in WinShot X." }
  ```
- Application error (extension surfaces this directly without protocol fallback):
  ```json
  { "ok": false, "code": "window-not-found", "error": "Could not locate browser window." }
  ```
