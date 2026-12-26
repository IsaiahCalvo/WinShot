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
                try XCTUnwrap(swatches.first { $0.title == "Transparent" }).performClick(nil)
                XCTAssertEqual(color.alphaComponent, 0)
                try XCTUnwrap(swatches.first { $0.title == "#FF0000" }).performClick(nil)
                XCTAssertEqual(color.alphaComponent, 0.46, accuracy: 0.001)
                try XCTUnwrap(descendants(view).compactMap { $0 as? ChromeButton }.first { $0.title == "Save color" }).performClick(nil)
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
        XCTAssertTrue(pill.control(pill.field, textView: input, doCommandBy: #selector(NSResponder.moveDownAndModifySelection(_:))))
        XCTAssertEqual(canvas.project.marks[0].number("angle"), 28, accuracy: 0.001)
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
}
