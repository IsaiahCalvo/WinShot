# WinShot feature inventory

Source review of the Windows checkout on December 17, 2026, on `test-combined` at `b78da5e` with local changes. This covers the desktop app and identifies the companion browser extension. The installed build and hardware behavior require separate checks. WinShot saves and processes captures locally. The source has no account, cloud-sharing plan, or paid feature switch.

## Capture and review

| Entry | Default shortcut | What you can do |
| --- | --- | --- |
| Region | Ctrl+Shift+1 | Drag an area, use window snapping, freeze the desktop, inspect the loupe and crosshair, and adjust the selection before capture when enabled. The selector has multi-region support. |
| Window | Ctrl+Shift+8 | Pick a window. A separate tray action captures it with the desktop background and configurable padding. |
| Fullscreen and display | Ctrl+Shift+2 for fullscreen | Capture all monitors or choose a single display from the tray. |
| Previous region | Ctrl+Shift+6 | Repeat the last saved region. |
| All-in-one | Ctrl+Shift+7 | Start from one selector and pick a screenshot, text or recording route. You can restore the last selection. |
| Self-timer | Unbound | Capture the full desktop or a selected region after a delay. The default delay is three seconds. |
| Scrolling | Ctrl+Shift+5 | Select a viewport and stitch vertical scrolling into one image. The tray also offers upward and horizontal capture. |
| OCR | Ctrl+Shift+4 | Select a region and copy text using local Windows OCR. This path also decodes QR codes. Language, joined lines and link detection have preferences. Image text selection is also available in the editor. |
| Measure | Ctrl+Shift+9 | Inspect distances and edges in screen pixels. |
| Screen color picker | Alt+C | Sample a live pixel with a crosshair or magnified pixel grid, copy HEX, RGB or HSL, and revisit up to eight recent colors. You can rebind this shortcut when another tool owns it. |
| Record screen or display | Ctrl+Shift+3 for the screen picker | Record MP4 or GIF. Choose the capture area or display. MP4 supports mic, system audio and webcam. Recording options include countdown, cursor, click and keystroke overlays, dimming, controls and timer. The HUD offers pause/resume and stop, and startup can recover interrupted recordings. |
| Open image or clipboard | Unbound | Edit an image from disk or the clipboard. The tray can also restore a recently closed capture and open recent captures or history. |
| Pin | Unbound | Pin from the overlay, editor, last screenshot or file. Adjust size and opacity, lock pins, hide/show all, unlock or close them. |
| History | Ctrl+Shift+0 | Browse and act on local captures and recordings. Default retention is 200 items. You can turn history off or set an age limit. |

MP4 editing provides playback and timeline trimming, with a trim-only path and conversion controls for resolution, quality, frame rate, audio and destination. GIF editing provides playback, trim, centered aspect crop, size, speed, frame rate and loop. These are single-recording editors. The source contains no multi-track editing workspace.

The companion Chromium extension has its own local capture flow for visible tabs, full pages, regions and scrollable elements. It includes batch capture, history, a browser editor, color picking, and image/PDF export. Extension controls and acceptance cases are in [the extension documentation](../browser-extension/README.md).

## Screenshot editor

| Tool group | Available actions |
| --- | --- |
| Lines and shapes | Straight or curved arrows, straight lines, rectangles, ellipses, polygons and polylines. Styles include line patterns, revision-cloud outlines, stroke width, opacity, arrowheads and shape fills. Polylines support curved segments and vertex editing. |
| Text and callouts | Resizable text boxes, font and text styling, captions with an arrow-and-knee callout, floating emoji, and reusable colors. |
| Counters | Numbered step badges with movable pointers, multiple series, start values and renumbering. |
| Ink | Freehand with optional smoothing, highlighter with multiply blending on export, and partial or whole-mark erasing. |
| Effects | Editable pixelation, secure blur, smooth blur and black-out. Redaction can target recognized words. Spotlight dims around an area. Magnifier shows a movable zoomed detail with a separate sampling point. The eyedropper samples image pixels. |
| Image and canvas | Adjustable crop with ratio presets, rotate, flip and image resize. Add a new capture as a layer or use the existing Add Capture expansion preference. The separate backdrop composer provides padding, colors, gradients, wallpapers, framing, shadow and presets. The annotation canvas now expands and shrinks automatically around its artwork and reports the current export dimensions in the footer. |
| Selection | Click, multi-select, left/right directional marquee, lasso, and custom selection handles. Move, nudge, resize, rotate, group, lock, arrange, copy, paste, duplicate or delete marks. Selection quick bars expose styles and actions for the current mark. |
| View and recovery | Undo/redo, cursor-anchored Ctrl+wheel zoom, Space or middle-drag pan, fit page/width/height and manual zoom. You can customize tool shortcuts and pin favorite tools. The editor can save/reopen layered projects, export flattened images, copy, pin and drag out the result. Add-capture layers can also produce a before/after GIF. |

**Editor tool keys** are M for Pan, V for Select, Shift+V for Text Select, P for Pen, H for Highlighter, E for Eraser, Shift+E for Partial Erase, R for Rectangle, O for Ellipse, G for Polygon, K for Polyline, L for Line, A for Arrow, C for Counter, T for Text, Q for Callout, X for Redact, Shift+C for Crop, Shift+M for Magnifier, B for Background and I for Add Image.

**Editor action keys** include Ctrl+Z for Undo, Ctrl+Y or Ctrl+Shift+Z for Redo, Ctrl+0 for actual size, Ctrl+1/2/3 for Fit Page/Width/Height, Ctrl+plus/minus for zoom, Ctrl+C/V/X for copy/paste/cut, Ctrl+D for duplicate, Ctrl+Shift+S for Save As, Delete for marks, Shift+S for snapping and Ctrl+/ for the shortcut sheet.

## Settings and handoff

- **General** controls startup, tray icon, sounds, save location, filename pattern, prompts and what happens after screenshot or recording. A screenshot can copy, save, open in Annotate, pin and surface Quick Access. A recording can surface Quick Access, copy, or open its editor. By default screenshots copy and surface Quick Access while recordings surface Quick Access.
- **Shortcuts** lists actions by workflow, with conflict checks and reset. The tray exposes unbound actions. The editor has its own shortcut sheet and tool bindings.
- **Quick Access** shows capture thumbnails with Copy, Save, Edit and Pin. Its menu adds OCR, Background, Resize, Print, rotate/flip, Save As, Save All and available local share routes. It supports drag-out and settings for placement, active screen, scale, drag dismissal, auto-close action and save behavior. Recording tiles route to playback/edit/export and file actions.
- **Recording** has General, Video and GIF pages. It covers controls, countdown, remember-area, dimming, Do Not Disturb, camera/mic choices and placement, resolution/quality/frame rate, audio/mono, cursor/click/keyboard options, and GIF size, optimization and frame rate.
- **Screenshots** covers formats and source scale, selector freeze/crosshair/magnifier, pre-capture adjustment, cursor, icon hiding, selector memory, timer, screenshot backdrop and shadow, and window background, padding and shadow trimming.
- **Annotate** covers arrow direction, pen smoothing, always-on-top and Add Capture expansion. That preference applies to combining screenshots.
- **Advanced and About** cover history and retention, OCR defaults, notification routing, pin corners/shadow/border, updates and version information. The compatibility settings catalog retains unavailable properties for sRGB conversion, automatic screenshot borders, clipboard format choice, Retina filename suffix, last tool, annotation shadows, color names and dock icon.
- Settings live under `%APPDATA%\WinShot`, and history and logs under `%LOCALAPPDATA%\WinShot`. PNG is the default screenshot format. File save and editor export also expose other image formats through the format chooser.

## UI and UX findings

The workflow review follows ui-ux-craft from capture through handoff, then checks recovery. The editor tool list, settings wiring and capture commands establish the baseline. Current DPI, motion and recording-hardware performance are untested in this review. [Historical editor view](evidence/annotation/20260908/editor-after-primary-shell.png), [historical Quick Access view](evidence/quick-access-overlay/20260731/after-user-layout/hover.png).

| Priority | Finding | What to verify |
| --- | --- | --- |
| High | Before the canvas change, the desk looked available for annotations but the image edge clipped artwork and limited moves and handle drags. The selection handles could still appear outside. This made the edit and the saved result disagree with the drawing intent. | Start an arrow on each side, point into the image, and verify the whole arrow in the editor and output. Delete or undo it and check the canvas returns to the source dimensions. |
| Strength | Quick Access puts Copy, Save, Edit and Pin close to the capture. Configurable placement and action defaults reduce repeated work. The tray puts lower-frequency actions under More ways to capture. | Follow the first-run path and the repeat-capture path in a multi-monitor setup. Check drag-out, dismiss, restore and save feedback. |
| Medium | Annotation tools use grouped rows, a quick bar and a shortcut sheet. The same depth puts polyline, cloud and text-only redaction behind secondary controls. Add Capture expansion and Backdrop are distinct actions with similar canvas outcomes. | Check whether a first-time user can find each action from its task and predict what Copy or Save will contain. |
| Medium | Tray and Settings expose rebinding and shortcut conflicts. Region, window, previous-region and all-in-one commands use overlapping selector capabilities. A newer user can have trouble choosing a route. | Compare starting from the tray with starting from a known shortcut. Verify unbound and conflicting actions stay discoverable. |
| Check | Fit and manual zoom support small and long captures. The editor defines a 980-pixel minimum window width and uses context controls that change by tool. | Recheck the narrow-window layout at 100%, 150% and 200% display scaling, focusing on tool names, the live canvas size and access to Copy and Save. |
| Low | The Fit & Center button tooltip names Ctrl+0. The implemented shortcut sends Ctrl+0 to actual size and Ctrl+1 to Fit & Center. | Compare the tooltip with the shortcut sheet and press both keys with a tall capture. |

## Source and verification entry points

- Desktop commands and workflow in [App.xaml.cs](../src/WinShot/App.xaml.cs), [settings defaults](../src/WinShot/Core/SettingsService.cs), [Settings UI](../src/WinShot/SettingsUi/SettingsWindow.xaml) and [settings availability](../src/WinShot/SettingsUi/SettingsTruthCatalog.cs).
- Editor behavior in [tool definitions](../src/WinShot/Editor/EditorTool.cs), [editor UI](../src/WinShot/Editor/EditorWindow.xaml), [pointer input](../src/WinShot/Editor/EditorWindow.Input.cs) and [editor output](../src/WinShot/Editor/EditorWindow.Edit.cs).
- Canvas behavior and repeatable tests in [page-edge rules](PAGE-EDGE-RULES.md) and [canvas tests](../tests/WinShot.Tests/AnnotationCanvasBoundsTests.cs). The real-window canvas test runs on the hidden desktop with `WINSHOT_CANVAS_EDITOR_TEST=1` and the `AnnotationCanvasBoundsTests` filter.
- Build with `dotnet build src/WinShot/WinShot.csproj -c Release`. Run desktop tests through [tools/run-tests.ps1](../tools/run-tests.ps1) on a hidden desktop. Use `npm run test:extension` for the separate browser suite.
