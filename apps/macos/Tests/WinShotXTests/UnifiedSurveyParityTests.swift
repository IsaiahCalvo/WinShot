import AppKit
import CoreImage
import ImageIO
import WinShotStartup
import XCTest
@testable import WinShotX

@MainActor
final class UnifiedSurveyParityTests: XCTestCase {
    private func fixture(_ color: NSColor = .white, width: Int = 460, height: Int = 320) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func proof(_ name: String, of view: NSView) throws {
        guard let path = ProcessInfo.processInfo.environment["WINSHOT_UNIFIED_PROOF_DIR"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let png = try VisualProof.bitmap(view, scale: 2)
        let image = try XCTUnwrap(Images.decode(png))
        XCTAssertEqual(image.width, Int((view.bounds.width * 2).rounded()))
        XCTAssertEqual(image.height, Int((view.bounds.height * 2).rounded()))
        try png.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
    }

    private func event(_ type: NSEvent.EventType, on canvas: EditorCanvas, at point: CGPoint,
                       modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let viewPoint = canvas.displayRect(CGRect(origin: point, size: .zero)).origin
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(viewPoint, to: nil),
                                              modifierFlags: modifiers, timestamp: 0, windowNumber: canvas.window?.windowNumber ?? 0,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func drag(_ canvas: EditorCanvas, from start: CGPoint, to end: CGPoint,
                      modifiers: NSEvent.ModifierFlags = []) throws {
        canvas.mouseDown(with: try event(.leftMouseDown, on: canvas, at: start, modifiers: modifiers))
        canvas.mouseDragged(with: try event(.leftMouseDragged, on: canvas, at: end, modifiers: modifiers))
        canvas.mouseUp(with: try event(.leftMouseUp, on: canvas, at: end, modifiers: modifiers))
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> String? {
        ScreenColor.sample(image, x: x, y: y)?.hex
    }

    func testColorPickerKeepsAllRowFramesAndRememberedOpacity() throws {
        _ = NSApplication.shared
        let suite = "UnifiedSurvey.\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        for count in [0, 16] {
            preferences.set((0..<count).map { String(format: "#%06X", 0x336600 + $0 * 21) },
                            forKey: ChromeColorPicker.savedKey)
            for tabs in [false, true] {
                var color = NSColor.clear
                let picker = ChromeColorPicker(color: NSColor.red.withAlphaComponent(0.46),
                                               showFillBorderTabs: tabs, preferences: preferences) { color = $0 }
                let view = try XCTUnwrap(picker.contentViewController?.view)
                let size = CGSize(width: 284, height: tabs ? 391 : 355)
                XCTAssertEqual(picker.contentSize, size)
                view.frame = CGRect(origin: .zero, size: size)
                view.layoutSubtreeIfNeeded()
                let ids = ["color-picker-header", "color-picker-opacity", "color-picker-footer"]
                func frames() throws -> [CGRect] {
                    try ids.map { id in
                        let row = try XCTUnwrap(descendants(view).first { $0.accessibilityIdentifier() == id })
                        return row.convert(row.bounds, to: view)
                    }
                }
                let presetFrames = try frames()
                XCTAssertEqual(presetFrames.map(\.height), [24, 24, 32])
                XCTAssertEqual(presetFrames.map(\.width), [260, 260, 260])
                if count == 16, !tabs { try proof("ColorPicker-Presets", of: view) }
                let swatches = descendants(view).compactMap { $0 as? ChromeSwatch }
                let opacitySlider = try XCTUnwrap(descendants(view).compactMap { $0 as? NSSlider }.first)
                let saveBtn = try XCTUnwrap(descendants(view).compactMap { $0 as? ChromeButton }.first { $0.title == "Save color" })
                let savedBefore = ChromeColorPicker.saved(in: preferences)
                try XCTUnwrap(swatches.first { $0.title == "Transparent" }).performClick(nil)
                XCTAssertEqual(color.alphaComponent, 0)
                // P1-3: Transparent keeps opacity slider dimmed/disabled at rememberedOpacity (46%), not 0%.
                XCTAssertFalse(opacitySlider.isEnabled)
                XCTAssertEqual(opacitySlider.doubleValue, 46, accuracy: 0.5)
                XCTAssertLessThan(opacitySlider.alphaValue, 0.9)
                // P2: Save color is disabled / no-op when Transparent is selected (never saves #000000).
                XCTAssertFalse(saveBtn.isEnabled)
                saveBtn.performClick(nil)
                XCTAssertEqual(ChromeColorPicker.saved(in: preferences), savedBefore)
                try XCTUnwrap(swatches.first { $0.title == "#FF0000" }).performClick(nil)
                XCTAssertEqual(color.alphaComponent, 0.46, accuracy: 0.001)
                XCTAssertTrue(opacitySlider.isEnabled)
                XCTAssertTrue(saveBtn.isEnabled)
                saveBtn.performClick(nil)
                picker.setMode(spectrum: true)
                view.layoutSubtreeIfNeeded()
                XCTAssertEqual(picker.contentSize, size)
                XCTAssertEqual(try frames(), presetFrames)
                let sv = try XCTUnwrap(descendants(view).compactMap { $0 as? ColorPickerSVView }.first)
                XCTAssertEqual(sv.frame.size, CGSize(width: 236, height: 150))
                XCTAssertFalse(sv.isHiddenOrHasHiddenAncestor)
                XCTAssertTrue(swatches[0].isHiddenOrHasHiddenAncestor)
                if count == 16, !tabs { try proof("ColorPicker-Spectrum", of: view) }
                picker.setMode(spectrum: false)
                view.layoutSubtreeIfNeeded()
                XCTAssertEqual(try frames(), presetFrames)
            }
        }
    }

    func testRotatedResizeKeepsPressOffsetCenterAndSignedFactors() {
        let frame = SelectionFrame(rect: CGRect(x: -50, y: -35, width: 100, height: 70),
                                   pivot: CGPoint(x: 210, y: 120), angle: .pi / 4)
        XCTAssertEqual(frame.handles(zoom: 1).count, 8)
        XCTAssertEqual(frame.gripSize(.top, zoom: 1), CGSize(width: 28, height: 8))
        XCTAssertEqual(frame.gripSize(.topLeft, zoom: 1), CGSize(width: 11, height: 11))
        XCTAssertEqual(ResizeHandle.top.rotated(by: frame.angle), .topRight)
        XCTAssertEqual(ResizeHandle.top.rotated(by: -.pi / 2), .left)
        let start = CGPoint(x: 54, y: 32).applying(frame.toWorld)
        XCTAssertEqual(frame.hit(start, zoom: 1), .bottomRight)
        let resize = SelectionResize(frame: frame, handle: .bottomRight, press: start)
        let unchanged = resize.edit(to: start, symmetric: false, proportional: false, canFlip: true)
        XCTAssertEqual(unchanged.scale, CGSize(width: 1, height: 1))
        let pointer = CGPoint(x: 74, y: 67).applying(frame.toWorld)
        let corner = resize.edit(to: pointer, symmetric: false, proportional: false, canFlip: true)
        XCTAssertEqual(corner.scale.width, 1.2, accuracy: 1e-8)
        XCTAssertEqual(corner.scale.height, 1.5, accuracy: 1e-8)
        let anchor = ResizeHandle.bottomRight.anchor(in: frame.rect).applying(frame.toWorld)
        XCTAssertEqual(anchor.applying(corner.transform).x, anchor.x, accuracy: 1e-8)
        XCTAssertEqual(anchor.applying(corner.transform).y, anchor.y, accuracy: 1e-8)
        let symmetric = resize.edit(to: pointer, symmetric: true, proportional: true, canFlip: true)
        XCTAssertEqual(symmetric.scale.width, 1.7, accuracy: 1e-8)
        XCTAssertEqual(symmetric.scale.height, 1.7, accuracy: 1e-8)
        XCTAssertEqual(symmetric.frame.pivot.x, frame.pivot.x, accuracy: 1e-8)
        XCTAssertEqual(symmetric.frame.pivot.y, frame.pivot.y, accuracy: 1e-8)
        let cross = CGPoint(x: -60, y: 32).applying(frame.toWorld)
        XCTAssertLessThan(resize.edit(to: cross, symmetric: false, proportional: false, canFlip: true).scale.width, 0)
        XCTAssertEqual(resize.edit(to: cross, symmetric: false, proportional: false, canFlip: false).scale.width, 0.1)
        var smaller = frame
        smaller.rect.size = CGSize(width: 46, height: 47)
        XCTAssertEqual(smaller.handles(zoom: 1).count, 4)
        smaller.rect.size = CGSize(width: 14, height: 14)
        XCTAssertEqual(smaller.handles(zoom: 1), [.bottomRight])
        smaller.cloud = true
        XCTAssertEqual(smaller.handles(zoom: 1).count, 8)
        XCTAssertLessThan(smaller.gripPoint(.top, zoom: 1).y, smaller.rect.minY)
    }

    func testGroupRotatesAndResizesInItsTiltedFrame() throws {
        let marks = [
            Mark(fields: ["type": "rectangle", "rect": [100, 115, 120, 75], "fill": "Solid"]),
            Mark(fields: ["type": "arrow", "points": [[250, 170], [330, 200]], "mid": [300, 158]])
        ]
        let canvas = EditorCanvas(project: Project(source: try fixture(), marks: marks))
        canvas.refresh()
        canvas.select(IndexSet([0, 1]))
        let initial = try XCTUnwrap(canvas.selectionFrame)
        let grip = canvas.rotationHandlePoint(for: canvas.selectionBounds)
        func rotated(_ point: CGPoint, by angle: CGFloat, pivot: CGPoint) -> CGPoint {
            point.applying(CGAffineTransform(translationX: pivot.x, y: pivot.y).rotated(by: angle)
                .translatedBy(x: -pivot.x, y: -pivot.y))
        }
        try drag(canvas, from: grip, to: rotated(grip, by: .pi / 6, pivot: initial.pivot), modifiers: .option)
        let tilted = try XCTUnwrap(canvas.selectionFrame)
        XCTAssertEqual(tilted.angle, .pi / 6, accuracy: 0.001)
        XCTAssertEqual(tilted.pivot, initial.pivot)
        let oldArrow = canvas.project.marks[1]
        let resize = ResizeHandle.bottomRight
        let start = tilted.gripPoint(resize, zoom: 1).applying(tilted.toWorld)
        let local = start.applying(tilted.toWorld.inverted())
        let end = CGPoint(x: local.x + 66, y: local.y + 8).applying(tilted.toWorld)
        try drag(canvas, from: start, to: end)
        let grown = try XCTUnwrap(canvas.selectionFrame)
        XCTAssertEqual(grown.angle, tilted.angle, accuracy: 0.001)
        XCTAssertEqual(grown.rect.width - tilted.rect.width, 66, accuracy: 0.01)
        XCTAssertEqual(grown.rect.height - tilted.rect.height, 8, accuracy: 0.01)
        let next = canvas.project.marks[1]
        XCTAssertNotEqual(next.bend, oldArrow.bend)
        let secondGrip = canvas.rotationHandlePoint(for: canvas.selectionBounds)
        try drag(canvas, from: secondGrip, to: rotated(secondGrip, by: .pi / 6, pivot: grown.pivot), modifiers: .option)
        XCTAssertEqual(try XCTUnwrap(canvas.selectionFrame).angle, .pi / 3, accuracy: 0.001)
        XCTAssertEqual(canvas.selectionFrame?.pivot, grown.pivot)
        canvas.undoChange()
        XCTAssertEqual(try XCTUnwrap(canvas.selectionFrame).angle, tilted.angle, accuracy: 0.001)
    }

    func testEditableRotationPillPreviewCommitCancelAndArrows() throws {
        _ = NSApplication.shared
        let source = try fixture(NSColor(srgbRed: 0.94, green: 0.96, blue: 0.99, alpha: 1))
        let mark = Mark(fields: ["type": "rectangle", "rect": [150, 108, 160, 95], "angle": 27,
                                 "color": "#C75012", "fillColor": "#FFD088", "thickness": 3])
        let window = AnnotationEditor.makeWindow()
        let clipboard = NSPasteboard.withUniqueName()
        defer { window.close(); clipboard.releaseGlobally() }
        let editor = AnnotationEditor(project: Project(source: source, marks: [mark]), window: window,
                                      clipboard: clipboard, pin: { _ in }, report: { XCTFail($0.localizedDescription) })
        editor.installToolbar()
        window.makeKeyAndOrderFront(nil)
        let canvas = editor.canvas
        canvas.setZoomPercent(100)
        canvas.select(IndexSet(integer: 0))
        let grip = canvas.rotationHandlePoint(for: canvas.selectionBounds)
        canvas.mouseDown(with: try event(.leftMouseDown, on: canvas, at: grip))
        canvas.mouseUp(with: try event(.leftMouseUp, on: canvas, at: grip))
        let pill = try XCTUnwrap(descendants(canvas).compactMap { $0 as? RotationDegreePill }.first)
        XCTAssertFalse(pill.isHidden)
        XCTAssertEqual(pill.frame.size, CGSize(width: 60, height: 28))
        XCTAssertEqual(pill.field.stringValue, "27")
        let input = try XCTUnwrap(pill.field.currentEditor() as? NSTextView)
        input.string = "42"
        pill.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pill.field))
        XCTAssertEqual(canvas.project.marks[0].number("angle"), 42, accuracy: 0.001)
        XCTAssertFalse(canvas.hasChanges)
        XCTAssertTrue(pill.control(pill.field, textView: input, doCommandBy: #selector(NSResponder.moveUp(_:))))
        XCTAssertEqual(canvas.project.marks[0].number("angle"), 43, accuracy: 0.001)
        // P1-2: Shift+Down steps 45° for single marks (43 - 45 = 358°).
        XCTAssertTrue(pill.control(pill.field, textView: input, doCommandBy: #selector(NSResponder.moveDownAndModifySelection(_:))))
        XCTAssertEqual(canvas.project.marks[0].number("angle"), 358, accuracy: 0.001)
        XCTAssertTrue(pill.control(pill.field, textView: input, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(canvas.project.marks[0].number("angle"), 27, accuracy: 0.001)
        XCTAssertFalse(canvas.hasChanges)
        canvas.showRotationPill(focus: true)
        let again = try XCTUnwrap(pill.field.currentEditor() as? NSTextView)
        again.string = "38"
        pill.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pill.field))
        window.contentView?.layoutSubtreeIfNeeded()
        try proof("Editor-SurveyHandles-Rotated", of: XCTUnwrap(window.contentView))
        XCTAssertTrue(pill.control(pill.field, textView: again, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(canvas.hasChanges)
        canvas.undoChange()
        XCTAssertFalse(canvas.hasChanges)
        XCTAssertEqual(canvas.project.marks[0].number("angle"), 27, accuracy: 0.001)
    }

    func testAppKitCanvasFillRowsCommitOnceAndRenderExportedPixels() async throws {
        _ = NSApplication.shared
        let source = try fixture(.red, width: 160, height: 110)
        let outside = Mark(fields: ["type": "rectangle", "rect": [-40, 40, 20, 30], "color": "#3A8CE8"])
        let clipboard = NSPasteboard.withUniqueName()
        let window = AnnotationEditor.makeWindow()
        defer { window.close(); clipboard.releaseGlobally() }
        let editor = AnnotationEditor(project: Project(source: source, marks: [outside]), window: window,
                                      clipboard: clipboard, pin: { _ in }, report: { XCTFail($0.localizedDescription) })
        editor.installToolbar()
        window.makeKeyAndOrderFront(nil)
        for (mode, expected) in [(CanvasFillMode.auto, "#FF0000"), (.transparent, nil), (.white, "#FFFFFF"),
                                 (.black, "#000000"), (.custom, "#123456")] {
            editor.setCanvasFillMode(mode == .white ? .black : .white)
            editor.showCanvasFillPopover()
            let popover = try XCTUnwrap(editor.canvasFillPopover)
            let view = try XCTUnwrap(popover.contentViewController?.view)
            let field = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTextField }
                .first { $0.accessibilityLabel() == "Custom canvas hex color" })
            let button = try XCTUnwrap(descendants(view).compactMap { $0 as? ChromeButton }.first { $0.title == mode.rawValue })
            let popoverWindow = try XCTUnwrap(view.window)
            XCTAssertTrue(popoverWindow.makeFirstResponder(field))
            field.selectText(nil)
            try XCTUnwrap(field.currentEditor()).string = "#123456"
            button.performClick(nil)
            let closeLimit = ContinuousClock.now + .seconds(2)
            while popover.isShown && ContinuousClock.now < closeLimit {
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertEqual(editor.canvasFillMode, mode)
            XCTAssertFalse(popover.isShown)
            XCTAssertTrue(editor.canvas.hasChanges)
            let image = try Renderer.flattened(editor.canvas.project)
            if let expected {
                XCTAssertEqual(pixel(image, 3, 3), expected)
            } else {
                let corner = try XCTUnwrap(image.cropping(to: CGRect(x: 3, y: 3, width: 1, height: 1)))
                let rep = NSBitmapImageRep(cgImage: corner)
                XCTAssertEqual(rep.colorAt(x: 0, y: 0)?.alphaComponent, 0)
            }
            if [.transparent, .white, .black].contains(mode) {
                try proof("Editor-CanvasFill-\(mode.rawValue)", of: XCTUnwrap(window.contentView))
            }
            editor.canvas.undoChange()
            XCTAssertEqual(editor.canvasFillMode, mode == .white ? .black : .white)
            editor.canvas.redoChange()
            XCTAssertEqual(editor.canvasFillMode, mode)
        }
    }

    func testCopyCheckmarkAndCardHandoffPreserveAnnotationCopy() async throws {
        _ = NSApplication.shared
        let source = try fixture()
        let mark = Mark(fields: ["type": "rectangle", "rect": [60, 80, 110, 75],
                                 "color": "#229944", "fill": "Solid"])
        let clipboard = NSPasteboard.withUniqueName()
        let window = AnnotationEditor.makeWindow()
        let quick = QuickAccess()
        defer { window.close(); clipboard.releaseGlobally(); quick.shutDown() }
        let editor = AnnotationEditor(project: Project(source: source, marks: [mark]), window: window,
                                      clipboard: clipboard, pin: { _ in }, report: { XCTFail($0.localizedDescription) })
        editor.installToolbar()
        window.makeKeyAndOrderFront(nil)
        editor.canvas.select(IndexSet(integer: 0))
        let copyKey = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                   timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                   characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
        editor.canvas.keyDown(with: copyKey)
        XCTAssertEqual(editor.copyButton?.glyph, "Copy")
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(Images.clipboard(from: clipboard))
        var stageCount = 0
        var revealCount = 0
        editor.copyLanding = { image, screen in
            stageCount += 1
            quick.show(image, preferences: QuickAccessPreferences(timeout: 0), restoreImage: nil,
                       copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                       landingScreen: screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 600))
            guard let panel = quick.panel else { return nil }
            XCTAssertFalse(panel.isVisible)
            return (panel.frame, { revealCount += 1; quick.revealLandingCard(panel) })
        }
        editor.canvas.select([])
        editor.canvas.keyDown(with: copyKey)
        XCTAssertEqual(editor.copyButton?.glyph, "Check")
        XCTAssertEqual(AnnotationEditor.copyConfirmationMilliseconds, 360)
        XCTAssertEqual(AnnotationEditor.copyLandingMilliseconds, 220)
        try proof("Editor-CopyCheckmark", of: XCTUnwrap(window.contentView))
        editor.copyImage()
        let output = try XCTUnwrap(Images.clipboard(from: clipboard))
        XCTAssertEqual(pixel(output, 80, 100), "#229944")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertEqual(stageCount, 0)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(editor.copyButton?.glyph, "Check")
            XCTAssertTrue(window.isVisible)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while revealCount == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(stageCount, 1)
        XCTAssertEqual(revealCount, 1)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(quick.panel?.isVisible == true)
        let card = try XCTUnwrap(quick.panel?.contentView)
        let thumb = try XCTUnwrap(descendants(card).compactMap { $0 as? PromiseThumbnail }.first)
        XCTAssertEqual(thumb.source.map { pixel($0, 80, 100) }, "#229944")
    }

    func testEditedDragPayloadsAreRealFileURLs() throws {
        let source = try fixture()
        let mark = Mark(fields: ["type": "rectangle", "rect": [70, 70, 90, 90], "color": "#CC0044", "fill": "Solid"])
        let edited = try Renderer.flattened(Project(source: source, marks: [mark]))
        let drag = EditorDragButton(filename: { "Fixture.winshot" }, report: { XCTFail($0.localizedDescription) }, image: { edited })
        let thumbnail = PromiseThumbnail(image: source, displaySize: CGSize(width: 160, height: 100),
                                         mediaURL: nil, suggestedFilename: "History Fixture.png")
        thumbnail.replaceImage(edited)
        let urls = [try XCTUnwrap(drag.makeDragPayload()).url, try XCTUnwrap(thumbnail.dragPayload() as? NSURL)]
        for (url, name) in zip(urls, ["Fixture.png", "History Fixture.png"]) {
            let file = url as URL
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            XCTAssertEqual(file.lastPathComponent, name)
            XCTAssertEqual(file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, "WinShotDrag")
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            XCTAssertTrue(board.writeObjects([url]))
            XCTAssertTrue(board.types?.contains(.fileURL) == true)
            XCTAssertEqual(pixel(try XCTUnwrap(Images.decode(Data(contentsOf: file))), 90, 90), "#CC0044")
        }
    }

    func testSharedProjectLockCounterAndInkCutRenderAndRoundTrip() throws {
        let source = try fixture()
        let ink = Mark(fields: ["type": "freehand", "points": [[30, 70], [135, 70]], "color": "#000000",
                                "thickness": 8, "penAspect": 2, "inkScale": 1.3,
                                "inkCuts": [["points": [[85, 64], [85, 76]], "width": 12, "height": 15]],
                                "locked": true])
        let badge = Mark(fields: ["type": "step", "points": [[170, 96]], "number": 2,
                                  "macStepSize": 46, "macLocked": true])
        let project = Project(source: source, marks: [ink, badge])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".winshot")
        defer { try? FileManager.default.removeItem(at: url) }
        try project.write(to: url)
        let loaded = try Project.read(url)
        XCTAssertTrue(loaded.marks.allSatisfy(\.isLocked))
        XCTAssertEqual(loaded.marks[1].fields["thickness"] as? CGFloat, 46)
        XCTAssertNil(loaded.marks[1].fields["macStepSize"])
        XCTAssertNil(loaded.marks[1].fields["macLocked"])
        XCTAssertEqual(loaded.marks[0].inkCuts.count, 1)
        let flattened = try Renderer.flattened(loaded)
        XCTAssertEqual(pixel(flattened, 65, 75), "#000000")
        XCTAssertEqual(pixel(flattened, 85, 70), "#FFFFFF")
    }

    func testPartialEraserRemovesWholeUnlockedShapeAndCutInk() throws {
        let marks = [
            Mark(fields: ["type": "rectangle", "rect": [45, 50, 80, 80], "fill": "Solid"]),
            Mark(fields: ["type": "rectangle", "rect": [45, 50, 80, 80], "fill": "Solid", "locked": true]),
            Mark(fields: ["type": "freehand", "points": [[20, 90], [200, 90]], "thickness": 3])
        ]
        let canvas = EditorCanvas(project: Project(source: try fixture(), marks: marks))
        canvas.refresh()
        canvas.currentTool = .partialEraser
        let point = CGPoint(x: 90, y: 90)
        canvas.mouseDown(with: try event(.leftMouseDown, on: canvas, at: point))
        canvas.mouseUp(with: try event(.leftMouseUp, on: canvas, at: point))
        XCTAssertEqual(canvas.project.marks.filter { $0.kind == "rectangle" }.count, 1)
        XCTAssertTrue(try XCTUnwrap(canvas.project.marks.first).isLocked)
        XCTAssertEqual(canvas.project.marks.filter { $0.kind == "freehand" }.count, 2)
        canvas.undoChange()
        XCTAssertEqual(canvas.project.marks.count, 3)
    }

    func testBeforeAfterHidesOnlyAddedImageLayer() throws {
        let source = try fixture()
        let edit = Mark(fields: ["type": "rectangle", "rect": [40, 60, 90, 75], "color": "#FF0000", "fill": "Solid"])
        let layer = Mark(fields: ["type": "image", "rect": [160, 60, 90, 75], "image": 0])
        let project = Project(source: source, marks: [edit, layer], images: [0: try fixture(.black)])
        let data = try Renderer.beforeAfterGIF(project)
        let gif = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(gif), 2)
        for index in 0..<2 {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, index, nil))
            XCTAssertEqual(pixel(frame, 85, 100), "#FF0000")
            XCTAssertEqual(pixel(frame, 200, 100), index == 0 ? "#FFFFFF" : "#000000")
        }
    }

    func testRestartBackupExistsUntilACompletedReplacement() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = RecordingFiles(directory: directory)
        let prior = try files.newTake()
        try Data([1, 2, 3]).write(to: prior)
        let backup = try files.publish(prior)
        let pending = try files.newTake()
        XCTAssertEqual(try Data(contentsOf: backup), Data([1, 2, 3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        try Data([4, 5, 6]).write(to: pending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        let completed = try files.publish(pending)
        let replacement = files.replaceRestartBackup(backup, with: completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try Data(contentsOf: replacement), Data([4, 5, 6]))
    }

    func testObjectSnapAndCalloutRoutes() {
        let start = CGRect(x: 15, y: 25, width: 28, height: 32)
        let target = CGRect(x: 100, y: 130, width: 40, height: 40)
        let move = EditorGeometry.snapMove(CGPoint(x: 54, y: 71), bounds: start, to: [target], tolerance: 7)
        XCTAssertEqual(move.delta, CGPoint(x: 57, y: 73))
        XCTAssertEqual(move.guides.x, 100)
        XCTAssertEqual(move.guides.y, 130)
        let box = CGRect(x: 50, y: 50, width: 70, height: 45)
        let tip = CGPoint(x: 10, y: 70)
        for knee in [CGPoint(x: 70, y: 65), CGPoint(x: 160, y: 62)] {
            let route = EditorGeometry.calloutRoute(tip: tip, knee: knee, box: box)
            XCTAssertEqual(route.join, CGPoint(x: 50, y: 70))
            XCTAssertLessThan(route.knee.x, box.minX)
            XCTAssertGreaterThan(route.knee.x, tip.x)
        }
    }

    func testResizePercentAndAspectLock() {
        let controls = ImageResizeControls(size: CGSize(width: 480, height: 270))
        controls.apply(percent: 50)
        XCTAssertEqual(controls.targetSize, CGSize(width: 240, height: 135))
        controls.apply(percent: 200)
        XCTAssertEqual(controls.targetSize, CGSize(width: 960, height: 540))
        controls.width.stringValue = "800"
        controls.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controls.width))
        XCTAssertEqual(controls.targetSize, CGSize(width: 800, height: 450))
        controls.aspectLock.state = .off
        controls.width.stringValue = "600"
        controls.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controls.width))
        XCTAssertEqual(controls.targetSize, CGSize(width: 600, height: 450))
    }

    func testHistoryTokenSearchAcrossFields() {
        let date = Date(timeIntervalSince1970: 1_765_800_000)
        let item = HistoryItem(id: UUID(), date: date, ext: "png", kind: "scrolling", filename: "Invoice-Alpha.png", sourceApp: "Safari")
        let url = URL(fileURLWithPath: "/tmp/Invoice-Alpha.png")
        XCTAssertTrue(HistoryWindow.matches(["alpha", "safari", "scrolling", "2025", "KB"], item: item, url: url, bytes: 2415))
        XCTAssertFalse(HistoryWindow.matches(["alpha", "chrome"], item: item, url: url, bytes: 2415))
    }

    func testQRCodeSurvivesUnavailableOCRLanguage() throws {
        let generator = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        generator.setValue(Data("https://example.com/unified-test".utf8), forKey: "inputMessage")
        let output = try XCTUnwrap(generator.outputImage).transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let qr = try XCTUnwrap(CIContext().createCGImage(output, from: output.extent))
        let read = try TextRecognition.read(qr, language: "xx-Invalid")
        XCTAssertEqual(read.codes, ["https://example.com/unified-test"])
    }

    func testMonoMicrophoneLeavesSystemStereoIntact() {
        let audio = RecordingAudio(mono: true, includesSystemAudio: true)
        XCTAssertEqual(audio.writerSettings["AVNumberOfChannelsKey"] as? Int, 2)
        let microphone = audio.mixChannels(left: 0.8, right: 0.2, source: 1)
        XCTAssertEqual(microphone.0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(microphone.1, 0.5, accuracy: 0.0001)
        let system = audio.mixChannels(left: 0.2, right: 0.8, source: 0)
        XCTAssertEqual(system.0, 0.2, accuracy: 0.0001)
        XCTAssertEqual(system.1, 0.8, accuracy: 0.0001)
        let micOnly = RecordingAudio(mono: true)
        XCTAssertEqual(micOnly.writerSettings["AVNumberOfChannelsKey"] as? Int, 1)
    }

    func testGIFPreviewTimingSpeedPingPongAndRepeat() {
        let plan = GIFPlaybackPlan(positions: [0, 0.10, 0.50], delays: [0.10, 0.40, 0.20],
                                   speed: 2, pingPong: true, repeats: 1)
        XCTAssertEqual(plan.positions, [0, 0.10, 0.50, 0.10])
        XCTAssertEqual(plan.duration, 0.55, accuracy: 1e-8)
        XCTAssertEqual(plan.position(at: 0.26)?.time, 0.50)
        XCTAssertEqual(plan.position(at: 0.50)?.time, 0.10)
        XCTAssertEqual(plan.position(at: 0.56)?.time, 0)
        XCTAssertTrue(plan.position(at: 1.11)?.finished == true)
        XCTAssertEqual(plan.startOffset(for: 0.50), 0.25, accuracy: 1e-8)
        XCTAssertEqual(plan.startOffset(for: 0.20), 0.10, accuracy: 1e-8)
        XCTAssertEqual(plan.position(at: 0.10)?.playhead ?? -1, 0.20, accuracy: 1e-8)
        let fast = GIFPlaybackPlan(positions: [0, 0.02], delays: [0.02, 0.02], speed: 2, pingPong: false, repeats: nil)
        XCTAssertEqual(fast.duration, 0.02, accuracy: 1e-8)
    }

    func testProtocolAliasesAndSafePathParsing() throws {
        XCTAssertEqual(CommandRequest(url: try XCTUnwrap(URL(string: "winshot://pick-color")))?.command, .color)
        XCTAssertEqual(CommandRequest(url: try XCTUnwrap(URL(string: "winshot://color-picker")))?.command, .color)
        let paste = try XCTUnwrap(URL(string: "winshot://load-clipboard?then=edit,pin,save,overlay"))
        XCTAssertEqual(CommandRequest(url: paste)?.actions, [.edit, .pin, .save, .thumbnail])
        let edit = try XCTUnwrap(CommandRequest.commandLineURL("edit:/tmp/WinShot Proof.png"))
        XCTAssertEqual(CommandRequest(url: edit)?.imageURL?.path, "/tmp/WinShot Proof.png")
        let bad = try XCTUnwrap(URL(string: "winshot://open-image?path=https%3A%2F%2Fexample.com%2Fa.png"))
        XCTAssertNil(CommandRequest(url: bad))
    }

    // MARK: - Re-Audit A Regression Tests (P0, P1, P2)

    func testCounterDefault34IsolatedStrokeAndCrispThinStem() throws {
        let source = try fixture(.white, width: 320, height: 240)
        let canvas = EditorCanvas(project: Project(source: source))
        canvas.refresh()

        // Setting Pen stroke to 2 pt must NOT shrink subsequent Counters to 12 px.
        canvas.currentTool = .pen
        canvas.setStyle(["thickness": 2])
        canvas.currentTool = .step
        try drag(canvas, from: CGPoint(x: 80, y: 80), to: CGPoint(x: 80, y: 80))
        XCTAssertEqual(canvas.project.marks.count, 1)
        XCTAssertEqual(canvas.project.marks[0].counterSize, 34)
        XCTAssertEqual(canvas.project.marks[0].number("thickness"), 34)

        // Changing Counter size to 48 px must NOT pollute Pen/Rectangle stroke width.
        canvas.setCounterSize(48)
        XCTAssertEqual(canvas.styleFields["thickness"] as? Int, 2)
        try drag(canvas, from: CGPoint(x: 140, y: 80), to: CGPoint(x: 220, y: 104))
        XCTAssertEqual(canvas.project.marks[1].counterSize, 48)
        // Pointer angle offset scales to size / 2 (= 24), so center is (164, 104) -> pointing due east (0°).
        XCTAssertEqual(canvas.project.marks[1].number("pointerAngle"), 0, accuracy: 0.01)

        // Switching back to Rectangle must draw with Pen's 2 pt stroke, never 48 pt.
        canvas.currentTool = .rectangle
        try drag(canvas, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 50, y: 50))
        XCTAssertEqual(canvas.project.marks[2].number("thickness"), 2)

        // Renderer draws a crisp thin pointer stem, NOT a 46 px wide sausage.
        let bigStep = Mark(fields: ["type": "step", "points": [[40, 80], [200, 103]], "color": "#FF0000", "thickness": 46, "number": 1])
        let rendered = try Renderer.flattened(Project(source: source, marks: [bigStep]))
        // Stem centerline at x = 150, y = 103 must be red; 10 px above/below must remain white.
        XCTAssertEqual(pixel(rendered, 150, 103), "#FF0000")
        XCTAssertEqual(pixel(rendered, 150, 93), "#FFFFFF")
        XCTAssertEqual(pixel(rendered, 150, 113), "#FFFFFF")
    }

    func testCanonicalGeometryResizeAcrossMarkTypesAndFlipAfterResize() throws {
        let source = try fixture(.white, width: 400, height: 300)
        // Paint a distinct blue stripe at x in 100..<120 so Magnifier crop can be verified.
        let ctx = try XCTUnwrap(Images.context(400, 300))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        ctx.setFillColor(NSColor.blue.cgColor)
        ctx.fill(CGRect(x: 100, y: 0, width: 20, height: 300))
        let striped = try XCTUnwrap(ctx.makeImage())

        func resize(_ mark: inout Mark, sx: CGFloat, sy: CGFloat) {
            let box = mark.bounds
            let anchor = box.origin
            let affine = CGAffineTransform(translationX: anchor.x, y: anchor.y)
                .scaledBy(x: sx, y: sy)
                .translatedBy(x: -anchor.x, y: -anchor.y)
            mark.resize(using: affine, scale: CGSize(width: sx, height: sy))
        }

        // 1. Spotlight: updates hole rect, no macLinearTransform, dim mask stays unscaled over full sourceBounds.
        var spotlight = Mark(fields: ["type": "spotlight", "rect": [100, 80, 60, 40]])
        resize(&spotlight, sx: 2.0, sy: 1.5)
        XCTAssertNil(spotlight.fields["macLinearTransform"])
        XCTAssertEqual(spotlight.rect?.width ?? 0, 120, accuracy: 0.01)
        XCTAssertEqual(spotlight.rect?.height ?? 0, 60, accuracy: 0.01)
        let spotImg = try Renderer.flattened(Project(source: source, marks: [spotlight]))
        // Outside hole (near corner 5,5 and far edge 390,290) must stay dimmed; inside hole stays white.
        XCTAssertNotEqual(pixel(spotImg, 5, 5), "#FFFFFF")
        XCTAssertNotEqual(pixel(spotImg, 390, 290), "#FFFFFF")
        XCTAssertEqual(pixel(spotImg, 150, 100), "#FFFFFF")

        // 2. Magnifier: updates rect without macLinearTransform so bubble crops crisply.
        var mag = Mark(fields: ["type": "magnifier", "rect": [200, 80, 60, 60], "points": [[110, 100]], "zoom": 2])
        resize(&mag, sx: 1.5, sy: 1.5)
        XCTAssertNil(mag.fields["macLinearTransform"])
        XCTAssertEqual(mag.rect?.width ?? 0, 90, accuracy: 0.01)
        XCTAssertEqual(mag.rect?.height ?? 0, 90, accuracy: 0.01)
        let magImg = try Renderer.flattened(Project(source: striped, marks: [mag]))
        XCTAssertEqual(pixel(magImg, 245, 125), "#0000FF")

        // 3. Cloud rectangle: updates rect without macLinearTransform so Rust recomputes uniform bumps.
        var cloud = Mark(fields: ["type": "rectangle", "rect": [50, 50, 100, 60], "lineStyle": "cloud", "color": "#FF0000"])
        resize(&cloud, sx: 2.0, sy: 1.5)
        XCTAssertNil(cloud.fields["macLinearTransform"])
        XCTAssertEqual(cloud.rect?.width ?? 0, 200, accuracy: 0.01)
        XCTAssertEqual(cloud.rect?.height ?? 0, 90, accuracy: 0.01)

        // 4. Text & Callout: update rect (and fontSize on corner resize, unchanged fontSize on edge-only resize).
        var text = Mark(fields: ["type": "text", "rect": [40, 40, 100, 40], "text": "Hello", "fontSize": 20])
        resize(&text, sx: 1.5, sy: 1.0)
        XCTAssertNil(text.fields["macLinearTransform"])
        XCTAssertEqual(text.rect?.width ?? 0, 150, accuracy: 0.01)
        XCTAssertEqual(text.number("fontSize"), 20, accuracy: 0.01)
        resize(&text, sx: 2.0, sy: 2.0)
        XCTAssertEqual(text.rect?.width ?? 0, 300, accuracy: 0.01)
        XCTAssertEqual(text.number("fontSize"), 40, accuracy: 0.01)

        var callout = Mark(fields: ["type": "callout", "rect": [120, 60, 100, 50],
                                    "points": [[60, 100], [90, 85]], "text": "Note", "fontSize": 16])
        resize(&callout, sx: 1.5, sy: 1.5)
        XCTAssertNil(callout.fields["macLinearTransform"])
        XCTAssertEqual(callout.rect?.width ?? 0, 150, accuracy: 0.01)
        XCTAssertEqual(callout.number("fontSize"), 24, accuracy: 0.01)

        // 5. Freehand ink: updates points, thickness, penAspect, inkScale, inkCuts canonically without macLinearTransform.
        var ink = Mark(fields: ["type": "freehand", "points": [[20, 40], [100, 40]], "thickness": 6,
                                "inkCuts": [["points": [[60, 35], [60, 45]], "width": 8, "height": 8]]])
        resize(&ink, sx: 2.0, sy: 1.5)
        XCTAssertNil(ink.fields["macLinearTransform"])
        XCTAssertEqual(ink.number("thickness"), 12, accuracy: 0.01)
        XCTAssertEqual(ink.number("penAspect"), 0.75, accuracy: 0.01)
        XCTAssertEqual(ink.number("inkScale"), 2.0, accuracy: 0.01)
        XCTAssertEqual(ink.inkCuts.first?.width ?? 0, 16, accuracy: 0.01)
        XCTAssertEqual(ink.inkCuts.first?.height ?? 0, 12, accuracy: 0.01)

        // 6. Redact textOnly: updates rect and textRects without macLinearTransform.
        var redact = Mark(fields: ["type": "redact", "rect": [20, 20, 100, 50], "effect": "BlackOut",
                                   "textOnly": true, "textRects": [[10, 10, 40, 20]]])
        resize(&redact, sx: 2.0, sy: 1.5)
        XCTAssertNil(redact.fields["macLinearTransform"])
        XCTAssertEqual(redact.rect?.width ?? 0, 200, accuracy: 0.01)
        XCTAssertEqual(redact.textRects?.first, CGRect(x: 20, y: 15, width: 80, height: 30))

        // 7. Flip after resize works cleanly (never ignored by a stale macLinearTransform).
        var imageMark = Mark(fields: ["type": "image", "rect": [40, 40, 80, 60], "image": 0])
        resize(&imageMark, sx: 1.5, sy: 1.5)
        XCTAssertNil(imageMark.fields["macLinearTransform"])
        let flip = CanvasTransform.flip(horizontal: true)
        let b = imageMark.bounds
        imageMark.reorient(flip, transform: flip.affine(in: b, at: CGPoint(x: b.midX, y: b.midY)))
        XCTAssertEqual(imageMark.fields["macFlipX"] as? Bool, true)
        XCTAssertEqual(imageMark.transform.a, -1, accuracy: 0.001)
    }

    func testRotationDragShiftHardSnapsTo15Degrees() {
        let frame = SelectionFrame(rect: CGRect(x: -50, y: -30, width: 100, height: 60),
                                   pivot: CGPoint(x: 200, y: 150), angle: 0)
        // Shift hard-snaps 22° -> 15° and 23° -> 30°.
        XCTAssertEqual(frame.snappedAngle(22 * .pi / 180, shift: true, free: false) * 180 / .pi, 15, accuracy: 1e-6)
        XCTAssertEqual(frame.snappedAngle(23 * .pi / 180, shift: true, free: false) * 180 / .pi, 30, accuracy: 1e-6)
        // Without Shift: soft magnet within ±3° of 45°/90°, passes through 22° untouched.
        XCTAssertEqual(frame.snappedAngle(22 * .pi / 180, shift: false, free: false) * 180 / .pi, 22, accuracy: 1e-6)
        XCTAssertEqual(frame.snappedAngle(43 * .pi / 180, shift: false, free: false) * 180 / .pi, 45, accuracy: 1e-6)
        XCTAssertEqual(frame.snappedAngle(88 * .pi / 180, shift: false, free: false) * 180 / .pi, 90, accuracy: 1e-6)
        // Option frees rotation completely (even at 44°).
        XCTAssertEqual(frame.snappedAngle(44 * .pi / 180, shift: false, free: true) * 180 / .pi, 44, accuracy: 1e-6)
        XCTAssertEqual(frame.snappedAngle(22 * .pi / 180, shift: true, free: true) * 180 / .pi, 22, accuracy: 1e-6)
    }

    func testClosingEditorDuringCopyDelayCancelsHandoffTimer() async throws {
        _ = NSApplication.shared
        let source = try fixture()
        let clipboard = NSPasteboard.withUniqueName()
        let window = AnnotationEditor.makeWindow()
        defer { window.close(); clipboard.releaseGlobally() }
        let editor = AnnotationEditor(project: Project(source: source), window: window,
                                      clipboard: clipboard, pin: { _ in }, report: { XCTFail($0.localizedDescription) })
        editor.installToolbar()
        window.makeKeyAndOrderFront(nil)

        var landingCalls = 0
        editor.copyLanding = { _, _ in
            landingCalls += 1
            return nil
        }

        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            editor.copyImage()
            XCTAssertEqual(editor.copyButton?.glyph, "Check")
            XCTAssertEqual(landingCalls, 0)
            // Close immediately during the 360 ms checkmark confirmation delay.
            window.close()
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(landingCalls, 0, "Early window close must cancel the 360 ms Copy handoff timer")
        }
    }

    func testCloudEdgeHandlesUsePillsWhenFitAndMinGapDotsWhenCrowded() {
        // Large cloud (fit = 70 >= 47): edge handles are 28×8 / 8×28 pills sitting directly on the edge.
        let largeCloud = SelectionFrame(rect: CGRect(x: -50, y: -35, width: 100, height: 70),
                                        pivot: CGPoint(x: 150, y: 120), angle: 0, cloud: true)
        XCTAssertFalse(largeCloud.usesCloudEdgeDots(zoom: 1))
        XCTAssertEqual(largeCloud.gripSize(.top, zoom: 1), CGSize(width: 28, height: 8))
        XCTAssertEqual(largeCloud.gripSize(.left, zoom: 1), CGSize(width: 8, height: 28))
        XCTAssertEqual(largeCloud.gripPoint(.top, zoom: 1), ResizeHandle.top.point(in: largeCloud.rect))

        // Crowded cloud (fit = 14 < 47): edge handles switch to 8×8 dots with 4 * scale minGap from corners.
        let crowded = SelectionFrame(rect: CGRect(x: -7, y: -7, width: 14, height: 14),
                                     pivot: CGPoint(x: 150, y: 120), angle: 0, cloud: true)
        XCTAssertTrue(crowded.usesCloudEdgeDots(zoom: 1))
        XCTAssertEqual(crowded.gripSize(.top, zoom: 1), CGSize(width: 8, height: 8))
        let corner = crowded.gripPoint(.topLeft, zoom: 1)
        let edge = crowded.gripPoint(.top, zoom: 1)
        let distance = hypot(edge.x - corner.x, edge.y - corner.y)
        let expectedMinCenterDistance: CGFloat = (11 + 8) / 2 + 4 // corner radius + edge dot radius + 4 px minGap
        XCTAssertGreaterThanOrEqual(distance, expectedMinCenterDistance - 1e-5)
    }

    func testRotationPillInvalidDraftRevertsWithZeroUndoAndGroupShiftStepIs15() throws {
        _ = NSApplication.shared
        let source = try fixture()
        let marks = [
            Mark(fields: ["type": "rectangle", "rect": [80, 80, 90, 60], "angle": 20]),
            Mark(fields: ["type": "rectangle", "rect": [200, 100, 80, 60], "angle": 0])
        ]
        let window = AnnotationEditor.makeWindow()
        let clipboard = NSPasteboard.withUniqueName()
        defer { window.close(); clipboard.releaseGlobally() }
        let editor = AnnotationEditor(project: Project(source: source, marks: marks), window: window,
                                      clipboard: clipboard, pin: { _ in }, report: { XCTFail($0.localizedDescription) })
        editor.installToolbar()
        window.makeKeyAndOrderFront(nil)
        let canvas = editor.canvas
        canvas.setZoomPercent(100)

        // Single mark: type valid preview "55", then clear to invalid "" and press Enter -> reverts to 20° with 0 undo steps!
        canvas.select(IndexSet(integer: 0))
        canvas.showRotationPill(focus: true)
        let pill = try XCTUnwrap(descendants(canvas).compactMap { $0 as? RotationDegreePill }.first)
        XCTAssertEqual(pill.shiftStep, 45)
        let input = try XCTUnwrap(pill.field.currentEditor() as? NSTextView)
        input.string = "55"
        pill.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pill.field))
        XCTAssertEqual(canvas.project.marks[0].number("angle"), 55, accuracy: 0.001)
        input.string = ""
        pill.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pill.field))
        XCTAssertTrue(pill.draftInvalid)
        XCTAssertTrue(pill.control(pill.field, textView: input, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(canvas.project.marks[0].number("angle"), 20, accuracy: 0.001)
        XCTAssertFalse(canvas.hasChanges, "Clearing rotation pill and pressing Enter must revert with 0 undo steps")

        // Invalid text + blur (controlTextDidEndEditing) also reverts with 0 undo steps!
        canvas.showRotationPill(focus: true)
        let input2 = try XCTUnwrap(pill.field.currentEditor() as? NSTextView)
        input2.string = "75"
        pill.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pill.field))
        input2.string = "not-a-number"
        pill.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pill.field))
        pill.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: pill.field))
        XCTAssertEqual(canvas.project.marks[0].number("angle"), 20, accuracy: 0.001)
        XCTAssertFalse(canvas.hasChanges)

        // Group selection: Shift+Up steps 15° (not 45°)!
        canvas.select(IndexSet([0, 1]))
        canvas.showRotationPill(focus: true)
        XCTAssertEqual(pill.shiftStep, 15)
        let groupInput = try XCTUnwrap(pill.field.currentEditor() as? NSTextView)
        XCTAssertTrue(pill.control(pill.field, textView: groupInput, doCommandBy: #selector(NSResponder.moveUpAndModifySelection(_:))))
        XCTAssertEqual(try XCTUnwrap(canvas.selectionFrame).angle * 180 / .pi, 15, accuracy: 0.01)
        XCTAssertTrue(pill.control(pill.field, textView: groupInput, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertFalse(canvas.hasChanges)
    }

    func testRecordingStatusIconTintsWhiteInDarkModeAndShowsRedDot() throws {
        let base = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setFill()
            CGRect(x: 2, y: 4, width: 10, height: 10).fill()
            return true
        }
        base.isTemplate = true
        let composite = StartupContext.recordingStatusIcon(from: base)
        XCTAssertFalse(composite.isTemplate)

        func render(appearanceName: NSAppearance.Name) throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 19, pixelsHigh: 19, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSAppearance(named: appearanceName)?.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                composite.draw(in: CGRect(x: 0, y: 0, width: 19, height: 19))
                NSGraphicsContext.restoreGraphicsState()
            }
            return rep
        }

        // In Dark Mode, the template body at (6, 9) must be crisp white (bright), never black.
        let dark = try render(appearanceName: .darkAqua)
        let darkBody = try XCTUnwrap(dark.colorAt(x: 6, y: 9)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(darkBody.alphaComponent, 0.8)
        XCTAssertGreaterThan(darkBody.redComponent, 0.8)
        XCTAssertGreaterThan(darkBody.greenComponent, 0.8)
        XCTAssertGreaterThan(darkBody.blueComponent, 0.8)
        // Red recording dot sits at bottom-right (x: 15, flipped y: 15).
        let darkDot = try XCTUnwrap(dark.colorAt(x: 15, y: 15)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(darkDot.redComponent, 0.7)
        XCTAssertLessThan(darkDot.greenComponent, 0.45)

        // In Light Mode, the template body must be dark.
        let light = try render(appearanceName: .aqua)
        let lightBody = try XCTUnwrap(light.colorAt(x: 6, y: 9)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(lightBody.alphaComponent, 0.8)
        XCTAssertLessThan(lightBody.redComponent, 0.25)
    }

    func testZoomCompensatedHandleRingAndMultiSelectionOutlineOpacity() {
        XCTAssertEqual(EditorCanvas.gripRingWidth(zoom: 1), 1, accuracy: 1e-6)
        // At 400% zoom, ring scales by gripScale(4) = 0.5 (2 px on screen proportional to handle, NOT 4 px!).
        XCTAssertEqual(EditorCanvas.gripRingWidth(zoom: 4), 0.5, accuracy: 1e-6)
        XCTAssertEqual(EditorCanvas.selectionOutlineOpacity(count: 1), 1.0, accuracy: 1e-6)
        XCTAssertEqual(EditorCanvas.selectionOutlineOpacity(count: 2), 0.6, accuracy: 1e-6)
    }

    func testQuickAccessEnterIgnoresHiddenButton() throws {
        let card = QuickAccessCard(frame: CGRect(x: 0, y: 0, width: 200, height: 125), light: false, showControls: false)
        var clicks = 0
        let btn = ChromeButton("Copy", width: 60, height: 24) { clicks += 1 }
        card.addSubview(btn)
        card.hoverViews = [btn]
        let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                 timestamp: 0, windowNumber: 0, context: nil,
                                                 characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                   timestamp: 0, windowNumber: 0, context: nil,
                                                   characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(card.performKey(tab))
        btn.isHidden = true
        XCTAssertFalse(card.performKey(enter))
        XCTAssertEqual(clicks, 0)
        btn.isHidden = false
        btn.isEnabled = false
        XCTAssertFalse(card.performKey(enter))
        XCTAssertEqual(clicks, 0)
        btn.isEnabled = true
        XCTAssertTrue(card.performKey(enter))
        XCTAssertEqual(clicks, 1)
    }
}
