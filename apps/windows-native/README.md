# WinShot X Native for Windows

This standalone x64 shell uses Win32, DXGI, D3D11, DirectComposition, Direct2D, DirectWrite, Media Foundation, and Windows OCR. It runs from the build folder and shares neither settings nor commands with the installed WinShot app.

## Build and measure

Run these from the repository root in PowerShell.

```powershell
.\apps\windows-native\build.ps1
.\apps\windows-native\bench-native.ps1
```

The default build uses a statically linked CRT and MSVC size optimization. Add `-CompareRuntimes` for dynamic CRT and speed comparisons. Leave the native shell closed when you benchmark so the probe can register its hotkeys. A successful standalone run writes the same report to `native-baseline-v3.json` and `native-baseline.json`. Pass `-NoPublish` to keep exploratory runs out of those two files. The benchmark saves synthetic video in the build folder and acquires the desktop in memory.

You can supply an existing x64 MSVC Rust static library with `-RustLibrary <path-to-winshot_ffi.lib>`. That build enables scrolling capture, lossless WebP export and QR decoding. It also uses the C ABI for PNG encoding, color conversion and aspect geometry. The linked self-test exercises document save and flatten, scroll stitching, WebP and GIF timing through the ABI. Each build variant has a separate output folder.

Twenty startup samples launch a new process and wait for the hidden tray entry and global hotkeys. Windows caches stay as found. The probe records time and selected modules at main entry, pipe listen, window creation, hotkey registration, shell load, tray add, and ready-signal preparation. Idle measures private commit, working set and all loaded modules after a ten-second settle, followed by a three-second CPU sample. The benchmark then requests a one-time working-set trim and records the immediate result separately. A trim can evict all resident pages from a sleeping process while leaving private commit intact.

The DXGI report separates continuous fresh frames, fresh frames after reopening duplication on a warm GPU device and nonblocking snapshot polling. The hidden DirectComposition timestamp includes commit completion. The 4K60 test renders GPU fixtures before the timed run, then measures BGRA-to-NV12 conversion, H.264 and AAC writing, and asynchronous file finalization through its completion callback. It reports fixture creation, sample allocation, GPU conversion submission, and sink writing separately. Packet counts come from `ffprobe` when it is installed.

## Use the shell

Start `out/MT-Size/WinShotX.Native.exe`. The tray menu lists the capture shortcuts. The default chords begin with Ctrl+Alt+Shift so you can run this build alongside the installed app. You can also pass `--region`, `--window`, `--fullscreen`, `--all-in-one`, `--color`, `--ocr`, `--record`, `--scroll` or `--exit`. For example, `WinShotX.Native.exe winshot://region` dispatches to the running shell through its single-instance pipe. Windows URL association belongs to packaging.

- Drag a region and press Enter. Use the arrow keys to move a selected region by one physical pixel, Ctrl for crosshairs, and Escape to cancel. Window mode selects visible desktop pixels inside the chosen window bounds.
- Use the floating **Quick Access** card to edit, copy, pin or save the capture. In the editor, choose a tool and use **Image** to export a flattened copy. Blackout, blur and pixelate replace pixels in that copy. Use blackout for sensitive text. For text and callouts, drag a box, type and press Enter.
- Click each vertex for a polygon or polyline, then press Enter or right-click. Use **Eraser** to remove a mark or **Partial Eraser** to cut through ink. The **Image Layer** tool imports a bitmap you can move with **Select**. Use **Image → Background** to set padding, aspect ratio, gradient or shadow. Press Ctrl+/ for shortcuts.
- Use **History** from the tray or the editor's **Image** menu to reopen files opened or saved in that process. You can also open files with `WinShotX.Native.exe --edit "C:\path\image.png"` or `winshot://edit?file=C%3A%5Cpath%5Cimage.png`. GIFs, MP4s, MOVs and M4Vs open in the media editor.
- In the media editor, move the frame slider, set the start and end, and export the current frame as PNG or save the range. The MP4 trimmer exports at the width, height and frame rate you enter and can retain mono or stereo 44.1 or 48 kHz audio. The GIF editor offers a fixed output frame rate, play count, and optional ping-pong. It composites transparent pixels against white for export.
- Pick a pixel with **Pick color** and copy its HEX, RGB, HSL or CMYK value individually or together.
- Choose a recording aspect and optional system audio, webcam, click markers or shortcut labels. Click **Start** and choose an MP4 destination. Keyboard labels are off by default and display supported shortcuts and navigation keys during recording. The webcam uses the first available camera that the source reader opens and needs GPU-backed frames. Recording across monitors requires a shared adapter. If DXGI duplication becomes unavailable, the recorder opens a Windows Graphics Capture session for that display.
- With the Rust-linked build, select a region for **Scrolling capture**, choose **Down**, **Up**, **Right** or **Left** and click **Start**. For manual capture, scroll with some overlap and click **Add frame**. You can reverse along the same axis. Click **Finish** to open the stitched capture in Quick Access.

The benchmark covers the paths listed in the report, including a real Windows Graphics Capture monitor frame, a decoded GIF export, and a trimmed, resized MP4 with audio. Visible overlay timing, live webcam and input overlays, and mouse, keyboard, and tray interactions require interactive validation.
