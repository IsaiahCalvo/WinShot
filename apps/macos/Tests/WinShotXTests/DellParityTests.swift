import AppKit
import Carbon
import WinShotCoreBridge
import WinShotStartup
import XCTest
@testable import WinShotX

final class DellParityTests: XCTestCase {
    @MainActor
    func testFirstEditorFrameIsFittedAtBothSourceSizesAndRefitsOnResize() throws {
        _ = NSApplication.shared
        for (width, height) in [(3840, 2160), (320, 200)] {
            let window = AnnotationEditor.makeWindow(prepared: true)
            defer { window.close() }
            let editor = AnnotationEditor(project: Project(source: try solid(width, height)), window: window,
                                          pin: { _ in }, report: { XCTFail($0.localizedDescription) })
            XCTAssertFalse(window.isVisible)
            XCTAssertTrue(editor.hasToolbar)
            XCTAssertTrue(editor.canvas.snaps)
            let clip = window.scroller.contentView
            func checkFit() {
                let viewport = clip.bounds
                let expected = min(2, (viewport.width - 40) / CGFloat(width), viewport.height / CGFloat(height + 32))
                XCTAssertEqual(editor.canvas.zoomScale, expected, accuracy: 0.00001)
                XCTAssertEqual(editor.zoomReadout?.stringValue, "\(Int((expected * 100).rounded()))%")
                let image = editor.canvas.displayRect(CGRect(x: 0, y: 0, width: width, height: height))
                XCTAssertEqual(image.midX, viewport.midX, accuracy: 1)
                XCTAssertEqual(image.midY, viewport.midY, accuracy: 1)
                XCTAssertGreaterThan(image.minX - viewport.minX, 0)
                XCTAssertGreaterThan(image.minY - viewport.minY, 0)
            }
            checkFit()
            if width == 3840 { XCTAssertLessThan(editor.canvas.zoomScale, 1) }
            else { XCTAssertEqual(editor.canvas.zoomScale, 2) }
            let zoomBeforeDraw = editor.canvas.zoomScale
            _ = try VisualProof.bitmap(XCTUnwrap(window.contentView))
            XCTAssertEqual(editor.canvas.zoomScale, zoomBeforeDraw)
            window.setContentSize(CGSize(width: 1000, height: 540))
            window.contentView?.layoutSubtreeIfNeeded()
            checkFit()
            editor.canvas.fitZoom(mode: .fitWidth)
            window.setContentSize(CGSize(width: 1040, height: 605))
            XCTAssertEqual(editor.canvas.zoomMode, .fitWidth)
            XCTAssertEqual(editor.canvas.zoomScale, min(2, (clip.bounds.width - 40) / CGFloat(width)), accuracy: 0.00001)
            editor.canvas.fitZoom(mode: .fitHeight)
            window.setContentSize(CGSize(width: 1070, height: 680))
            XCTAssertEqual(editor.canvas.zoomMode, .fitHeight)
            XCTAssertEqual(editor.canvas.zoomScale, min(2, clip.bounds.height / CGFloat(height + 32)), accuracy: 0.00001)
            editor.canvas.setZoomPercent(113)
            window.setContentSize(CGSize(width: 1140, height: 695))
            XCTAssertEqual(editor.canvas.zoomMode, .manual)
            XCTAssertEqual(editor.canvas.zoomScale, 1.13, accuracy: 0.00001)
        }
    }

    @MainActor
    func testSelectorWindowWashPillExactBlueAndAdjustmentControls() throws {
        _ = NSApplication.shared
        let size = CGRect(x: 0, y: 0, width: 840, height: 502)
        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try solid(840, 502))
        let hover = SelectorView(frame: size, display: display, color: false, measure: false,
                                 windows: [], windowOnly: true) { _ in }
        let top = (NSScreen.screens.first?.frame.maxY ?? 0) - screen.frame.maxY
        hover.showProofWindow(CaptureWindow(id: 1, frame: CGRect(x: screen.frame.minX + 240, y: top + 90,
                                                                 width: 360, height: 280), appName: "Preview"))
        let bitmap = try XCTUnwrap(Images.decode(VisualProof.bitmap(hover)))
        let edge = try pixel(bitmap, 240, 180)
        XCTAssertEqual(edge.hex, "#0A84FF")
        let wash = try pixel(bitmap, 300, 180)
        let original = try XCTUnwrap(ScreenColor.sample(display.image, x: 300, y: 180))
        XCTAssertLessThan(wash.red, original.red)
        XCTAssertEqual(Double(wash.blue), Double(original.blue) + (255 - Double(original.blue)) * 40 / 255, accuracy: 1)
        XCTAssertLessThan(try pixel(bitmap, 420, 220).red, wash.red)

        var preferences = SelectorPreferences.standard
        preferences.adjustSelection = true
        var accepted: Selection?
        let adjust = SelectorView(frame: size, display: display, color: false, measure: false,
                                   windows: [], windowOnly: false, preferences: preferences) { accepted = $0 }
        adjust.showProofSelection()
        let buttons = descendants(adjust).compactMap { $0 as? ChromeButton }
        XCTAssertEqual(Set(buttons.map(\.title)), Set(["Pad edges", "Cancel", "Done"]))
        buttons.first { $0.title == "Pad edges" }?.performClick(nil)
        buttons.first { $0.title == "Done" }?.performClick(nil)
        guard case .region(let region, let image, _) = accepted else { return XCTFail("Missing adjusted capture") }
        XCTAssertEqual(region.pixels.size, CGSize(width: 356, height: 236))
        XCTAssertEqual(image.width, 356)
        XCTAssertEqual(image.height, 236)
        buttons.first { $0.title == "Cancel" }?.performClick(nil)
        guard case .cancelled = accepted else { return XCTFail("Cancel delivered a selection") }

        let all = SelectorView(frame: size, display: display, color: false, measure: false,
                               windows: [], windowOnly: false, allInOne: true) { _ in }
        all.showProofSelection()
        XCTAssertFalse(descendants(all).contains { $0 is NSPopUpButton })
        XCTAssertTrue(descendants(all).contains { ($0 as? ChromeButton)?.accessibilityLabel() == "Aspect ratio" })
    }

    @MainActor
    func testLoupeAndCommandGuideDrawAtRetinaScale() throws {
        _ = NSApplication.shared
        let size = CGRect(x: 0, y: 0, width: 500, height: 420)
        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try solid(500, 420))
        let window = NSWindow(contentRect: size, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func render(magnifier: Bool, flags: NSEvent.ModifierFlags) throws -> CGImage {
            let view = SelectorView(frame: size, display: display, color: false, measure: false,
                                    windows: [], windowOnly: false,
                                    preferences: SelectorPreferences(crosshair: .command, showMagnifier: magnifier)) { _ in }
            window.contentView = view
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: view.convert(CGPoint(x: 90, y: 78), to: nil),
                modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0))
            view.mouseMoved(with: event)
            return try XCTUnwrap(Images.decode(VisualProof.bitmap(view)))
        }
        let bare = try render(magnifier: false, flags: [.control])
        let guide = try render(magnifier: false, flags: [.command])
        XCTAssertEqual(try pixel(bare, 84, 78), try pixel(guide, 84, 78))
        XCTAssertGreaterThan(try pixel(guide, 78, 78).red, try pixel(bare, 78, 78).red + 70)
        // With the magnifier off nothing but a drag's size is labelled, so the corner stays clear.
        XCTAssertEqual(try pixel(bare, 109, 110), try pixel(bare, 80, 110))
        XCTAssertEqual(try pixel(guide, 109, 110), try pixel(bare, 109, 110))
        let loupe = try render(magnifier: true, flags: [])
        XCTAssertEqual([loupe.width, loupe.height], [1000, 840])
        let cell = try pixel(loupe, 170, 190)
        XCTAssertGreaterThan(cell.blue, 220)
        XCTAssertLessThan(cell.red, 45)
        let background = try pixel(loupe, 110, 180)
        XCTAssertGreaterThan(try pixel(loupe, 123, 142).red, background.red)
        XCTAssertLessThan(try pixel(loupe, 174, 147).red, try pixel(loupe, 178, 147).red)
        let swatch = try pixel(loupe, 129, 291)
        XCTAssertGreaterThan(swatch.red, 130)
        XCTAssertLessThan(try pixel(loupe, 118, 268).red, background.red)
    }

    func testWindowsSnapshotMapsDellChordsAndSharedPreferences() throws {
        let data = Data(#"""
        {
          "SaveFolder":"D:\\Captures", "ImageFormat":"webp", "SettingsSchemaVersion":6,
          "HotkeyCaptureRegion":"Alt+S", "HotkeyCaptureWindow":"Alt+W", "HotkeyCaptureFullscreen":"Alt+F",
          "HotkeyRecord":"Alt+R", "HotkeyOcr":"Alt+Q", "HotkeyAllInOne":"Alt+A", "HotkeyPickColor":"Alt+C",
          "HotkeyScrolling":"Ctrl+Shift+S", "HotkeyCapturePrevious":"Ctrl+Shift+6", "HotkeyMeasure":"Ctrl+Shift+9",
          "HotkeyHistory":"Ctrl+Shift+0", "HotkeySelfTimer":"Win+F12", "HotkeyLoadClipboard":"Ctrl+OemComma",
          "HotkeyPinToggleVisibility":"Win+Alt+P", "HotkeyPinCloseAll":"", "HotkeyPinLast":"Ctrl+Shift+D8",
          "FileNameTemplate":"WinShot {date} at {time}", "NextCounter":12, "DownscaleHiDpi":true, "AskForNameAfterCapture":true,
          "ScreenshotShowOverlay":false, "ScreenshotCopy":false, "ScreenshotSave":true, "ScreenshotOpenAnnotate":true,
          "ScreenshotPin":true, "ScreenshotBackground":"color", "ScreenshotBackgroundColor":"#012345", "ScreenshotBackgroundShadow":false,
          "CursorOnScreenshots":true, "TrimWindowShadow":false, "WindowCaptureBackground":"none", "WindowCapturePadding":"max",
          "OverlayPosition":"bottom-left", "OverlayAutoClose":false, "OverlayAutoCloseSeconds":45, "OverlayAutoCloseAction":"save-close",
          "OverlayMoveToActiveScreen":false, "OverlaySizePercent":80, "OverlayCloseAfterDragging":false, "OverlaySaveButtonBehavior":"ask",
          "FreezeScreen":false, "CrosshairMode":"command", "ShowCrosshair":true, "ShowMagnifier":false,
          "AdjustSelectionBeforeCapturing":true, "AllInOneRememberLast":false, "SelectorHintSessions":5,
          "PlaySounds":true, "ShutterSound":"classic", "AlwaysOnTop":true, "EditorSnapping":false, "EditorPinDock":"Right",
          "EditorZoomMode":"FitWidth", "SmoothPencil":false, "InverseArrowDirection":true, "AutoExpandCanvas":true,
          "PinnedRoundedCorners":false, "PinnedShadow":false, "PinnedBorder":true, "OcrJoinLines":true, "OcrDetectLinks":false,
          "OcrLanguage":"auto", "NotifyStyleOcr":"system", "HistoryEnabled":false, "HistoryRetentionDays":14, "HistoryLimit":52,
          "RecordingShowOverlay":true, "RecordingOpenEditor":false, "RecordingCopy":true, "RecordingFps":30,
          "RecordAudio":true, "RecordSystemAudio":true, "CaptureCursor":false, "ShowClickHighlights":true, "ShowKeystrokes":true,
          "KeystrokesCommandOnly":true, "KeystrokePosition":"top-right", "HideCursorWhenTyping":true, "RecordAudioMono":true,
          "WebcamOverlayPosition":"fullscreen", "WebcamOverlayCorner":"bottom-left", "WebcamOverlaySizePercent":28,
          "RecordingCountdownSeconds":3, "RecordingMaxResolution":"1080p", "ScaleHiDpiVideo":true, "DimScreenWhileRecording":false,
          "ShowRecordingControls":false, "ShowRecordingTimer":true, "RememberLastSelection":true, "LastRecordingRegion":"1,2,3,4",
          "GifFps":12, "GifSize":"auto", "OptimizeGifs":true
        }
        """#.utf8)
        let folder = URL(fileURLWithPath: "/Pictures/Keep")
        let parsed = try Settings.importingWindowsSnapshot(data: data, preservingSaveFolder: folder)
        let value = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(parsed))
        XCTAssertEqual(value.saveFolder, folder)
        let letters: [(Command, UInt32, String)] = [
            (.region, 1, "s"), (.window, 13, "w"), (.fullscreen, 3, "f"), (.record, 15, "r"),
            (.ocr, 12, "q"), (.allInOne, 0, "a"), (.color, 8, "c")
        ]
        for (command, key, label) in letters {
            XCTAssertEqual(value.shortcuts[command], Shortcut(key: key, modifiers: UInt32(optionKey)))
            XCTAssertEqual(value.shortcuts[command]?.menuKeyEquivalent, label)
        }
        for (command, key, label): (Command, UInt32, String) in [(.scrolling, 1, "s"), (.previous, 22, "6"), (.measure, 25, "9"), (.history, 29, "0")] {
            XCTAssertEqual(value.shortcuts[command], Shortcut(key: key, modifiers: UInt32(controlKey | shiftKey)))
            XCTAssertEqual(value.shortcuts[command]?.menuKeyEquivalent, label)
        }
        XCTAssertEqual(value.shortcuts[.timer]?.keyLabel, "F12")
        XCTAssertEqual(value.shortcuts[.timer]?.modifiers, UInt32(cmdKey))
        XCTAssertEqual(value.shortcuts[.clipboard]?.menuKeyEquivalent, ",")
        XCTAssertEqual(value.shortcuts[.togglePins]?.modifiers, UInt32(cmdKey | optionKey))
        XCTAssertNil(value.shortcuts[.closePins])
        XCTAssertEqual(value.shortcuts[.pin]?.menuKeyEquivalent, "8")
        XCTAssertEqual(value.after, [.save, .edit, .pin])
        XCTAssertEqual(value.recordingAfter, [.thumbnail, .copy])
        XCTAssertEqual(value.imageExportFormat, .webp)
        XCTAssertEqual(value.filenameTemplate, CaptureFilename.defaultTemplate)
        XCTAssertEqual(value.filenameCounter, 12)
        XCTAssertEqual(value.screenshotBackground, .solid)
        XCTAssertEqual(value.screenshotBackgroundColor, "#012345")
        XCTAssertEqual(value.windowWallpaper, false)
        XCTAssertEqual(value.windowPadding, 96)
        XCTAssertEqual(value.trimWindowShadow, false)
        XCTAssertEqual(value.quickAccess?.placement, .bottomLeft)
        XCTAssertEqual(value.quickAccess?.timeout, 0)
        XCTAssertEqual(value.quickAccess?.timeoutAction, .save)
        XCTAssertEqual(value.quickAccess?.sizePercent, 80)
        XCTAssertEqual(value.quickAccess?.followPointerDisplay, false)
        XCTAssertEqual(value.quickAccess?.closeAfterDrag, false)
        XCTAssertEqual(value.quickAccess?.promptOnSave, true)
        XCTAssertEqual(value.selector?.crosshair, .command)
        XCTAssertEqual(value.selector?.hintSessions, 5)
        XCTAssertEqual(value.selector?.freezeScreen, false)
        XCTAssertEqual(value.selector?.adjustSelection, true)
        XCTAssertEqual(value.selector?.rememberAllInOne, false)
        XCTAssertEqual(value.playSounds, true)
        XCTAssertEqual(value.shutterSound, .classic)
        XCTAssertEqual(value.editorAlwaysOnTop, true)
        XCTAssertEqual(value.editorSnapping, false)
        XCTAssertEqual(value.editorDockLeft, false)
        XCTAssertEqual(value.editorZoomMode, .fitWidth)
        XCTAssertEqual(value.smoothPencil, false)
        XCTAssertEqual(value.inverseArrow, true)
        XCTAssertEqual(value.expandForAddedCapture, true)
        XCTAssertEqual(value.pinRoundedCorners, false)
        XCTAssertEqual(value.pinShadow, false)
        XCTAssertEqual(value.pinBorder, true)
        XCTAssertEqual(value.ocrJoinLines, true)
        XCTAssertEqual(value.ocrDetectLinks, false)
        XCTAssertEqual(value.ocrLanguage, "auto")
        XCTAssertEqual(value.notifyOCR, .system)
        XCTAssertFalse(value.keepHistory)
        XCTAssertEqual(value.historyLimit, 52)
        XCTAssertEqual(value.historyRetentionDays, 14)
        XCTAssertEqual(value.recording?.fps, 30)
        XCTAssertEqual(value.recording?.quality, .compact)
        XCTAssertEqual(value.recording?.systemAudio, true)
        XCTAssertEqual(value.recording?.microphone, true)
        XCTAssertEqual(value.recording?.microphoneMono, true)
        XCTAssertEqual(value.recording?.cameraFullscreen, true)
        XCTAssertEqual(value.recording?.cameraCorner, .bottomLeft)
        XCTAssertEqual(value.recording?.cameraSize, 28)
        XCTAssertEqual(value.recording?.keystrokePosition, .topRight)
        XCTAssertEqual(value.recording?.commandOnly, true)
        XCTAssertEqual(value.recordingCountdown, 3)
        XCTAssertEqual(value.showRecordingControls, false)
        XCTAssertEqual(value.showRecordingTimer, true)
        XCTAssertEqual(value.rememberRecordingSelection, true)
        XCTAssertEqual(value.gifFPS, 12)
        XCTAssertEqual(value.gifWidth, 0)
        XCTAssertEqual(value.optimizeGIFs, true)
        let remainder = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(value.windowsSnapshotRemainder)) as? [String: Any])
        XCTAssertEqual(remainder["LastRecordingRegion"] as? String, "1,2,3,4")
        XCTAssertNil(remainder["SaveFolder"])
        XCTAssertEqual(try JSONDecoder().decode(CrosshairMode.self, from: Data(#""With Control""#.utf8)), .modifier)
    }

    @MainActor
    func testBundledShutterSamplesAreRealWaveFiles() throws {
        for sound in [ShutterSound.default, .classic, .subtle] {
            let url = try XCTUnwrap(sound.resourceURL)
            XCTAssertEqual(url.pathExtension, "wav")
            let data = try Data(contentsOf: url)
            XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
            XCTAssertEqual(String(decoding: data.dropFirst(8).prefix(4), as: UTF8.self), "WAVE")
            XCTAssertGreaterThan(try XCTUnwrap(NSSound(contentsOf: url, byReference: false)).duration, 0)
        }
        XCTAssertNil(ShutterSound.silent.resourceURL)
    }

    private func solid(_ width: Int, _ height: Int) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        context.setFillColor(CGColor(red: 0.7, green: 0.5, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> ScreenColor {
        try XCTUnwrap(ScreenColor.sample(image, x: x * 2, y: y * 2))
    }

    @MainActor
    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants($0) }
    }
}
