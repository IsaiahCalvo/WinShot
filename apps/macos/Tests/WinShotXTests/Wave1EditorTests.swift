import AppKit
import XCTest
@testable import WinShotX

@MainActor
final class Wave1EditorTests: XCTestCase {
    private var editors: [AnnotationEditor] = []
    private let suite = "Wave1EditorTests"

    override func tearDown() async throws {
        await MainActor.run {
            editors.forEach { $0.shortcutWindow?.close(); $0.close() }
            editors.removeAll()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            Toast.dismiss()
        }
    }

    // MARK: Done and Quick Access

    func testDoneHandsTheFlattenedEditBackToTheCard() throws {
        let editor = try editor()
        var received: [CGImage] = []
        editor.applyToCard = { received.append($0) }
        editor.canvas.currentTool = .rectangle
        try drag(editor.canvas, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 120, y: 90))
        try XCTUnwrap(button("Done", in: editor)).performClick(nil)
        XCTAssertEqual(received.count, 1)
        XCTAssertNotEqual(try Images.png(XCTUnwrap(received.first)), try Images.png(try blank()))
    }

    func testClosingTheWindowUpdatesTheCardOnlyAfterAnEdit() throws {
        let untouched = try editor()
        var calls = 0
        untouched.applyToCard = { _ in calls += 1 }
        untouched.window?.close()
        XCTAssertEqual(calls, 0)

        let edited = try editor()
        edited.applyToCard = { _ in calls += 1 }
        edited.canvas.currentTool = .rectangle
        try drag(edited.canvas, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 120, y: 90))
        edited.window?.close()
        XCTAssertEqual(calls, 1)
    }

    // MARK: Resize handles

    func testEveryHandleResizesFromItsOwnEdge() throws {
        let start = CGRect(x: 40, y: 30, width: 80, height: 50)
        for handle in ResizeHandle.allCases {
            let canvas = try canvas(marks: [rectangle(start)])
            canvas.select(IndexSet(integer: 0))
            let from = handle.point(in: start)
            let to = CGPoint(x: from.x + CGFloat(handle.horizontal) * 10, y: from.y + CGFloat(handle.vertical) * 8)
            XCTAssertNotEqual(canvas.cursor(at: from), NSCursor.arrow, "\(handle)")
            try drag(canvas, from: from, to: to)
            let result = try XCTUnwrap(canvas.project.marks.first?.shapeBounds)
            XCTAssertEqual(result.width, start.width + CGFloat(abs(handle.horizontal)) * 10, accuracy: 0.6, "\(handle)")
            XCTAssertEqual(result.height, start.height + CGFloat(abs(handle.vertical)) * 8, accuracy: 0.6, "\(handle)")
            let anchor = handle.anchor(in: start)
            XCTAssertEqual(handle.anchor(in: result).x, anchor.x, accuracy: 0.6, "\(handle)")
            XCTAssertEqual(handle.anchor(in: result).y, anchor.y, accuracy: 0.6, "\(handle)")
        }
    }

    // MARK: Crop

    func testCropBoxWaitsForApplyAndCanBeAdjusted() throws {
        let canvas = try canvas()
        canvas.currentTool = .crop
        try drag(canvas, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 100, y: 80))
        XCTAssertEqual(canvas.project.sourceBounds.size, CGSize(width: 180, height: 120))
        XCTAssertEqual(canvas.pendingCrop, CGRect(x: 20, y: 20, width: 80, height: 60))

        try drag(canvas, from: CGPoint(x: 100, y: 80), to: CGPoint(x: 110, y: 90))
        XCTAssertEqual(canvas.pendingCrop, CGRect(x: 20, y: 20, width: 90, height: 70))
        try drag(canvas, from: CGPoint(x: 60, y: 50), to: CGPoint(x: 70, y: 55))
        XCTAssertEqual(canvas.pendingCrop, CGRect(x: 30, y: 25, width: 90, height: 70))

        canvas.keyDown(with: try key("\r", code: 36))
        XCTAssertNil(canvas.pendingCrop)
        XCTAssertEqual(canvas.project.sourceBounds.size, CGSize(width: 90, height: 70))
        canvas.undoChange()
        XCTAssertEqual(canvas.project.sourceBounds.size, CGSize(width: 180, height: 120))
    }

    func testEscapeCancelsTheCrop() throws {
        let canvas = try canvas()
        canvas.currentTool = .crop
        try drag(canvas, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 100, y: 80))
        canvas.keyDown(with: try key("\u{1b}", code: 53))
        XCTAssertNil(canvas.pendingCrop)
        XCTAssertFalse(canvas.hasChanges)
    }

    func testCropRowOffersAspectApplyAndDontCrop() throws {
        let editor = try editor()
        editor.canvas.currentTool = .crop
        let apply = try XCTUnwrap(button("Apply crop", in: editor))
        XCTAssertFalse(apply.isEnabled)
        try drag(editor.canvas, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 100, y: 80))
        XCTAssertTrue(try XCTUnwrap(button("Apply crop", in: editor)).isEnabled)
        let aspect = try XCTUnwrap(menuButton("Aspect ratio", in: editor))
        try invoke("1:1", in: aspect.choiceMenu())
        let crop = try XCTUnwrap(editor.canvas.pendingCrop)
        XCTAssertEqual(crop.width, crop.height, accuracy: 0.5)
        try XCTUnwrap(button("Don't crop", in: editor)).performClick(nil)
        XCTAssertNil(editor.canvas.pendingCrop)
        XCTAssertEqual(editor.canvas.currentTool, .select)
    }

    // MARK: Menus and keys

    func testRightClickSelectsTheMarkAndOffersItsActions() throws {
        let canvas = try canvas(marks: [rectangle(CGRect(x: 20, y: 20, width: 40, height: 40)),
                                        rectangle(CGRect(x: 90, y: 40, width: 40, height: 40))])
        let menu = try XCTUnwrap(canvas.menu(for: event(.rightMouseDown, on: canvas, at: CGPoint(x: 90, y: 60))))
        XCTAssertEqual(menu.items.map(\.title).filter { !$0.isEmpty },
                       ["Cut", "Copy", "Paste", "Duplicate", "Delete", "Lock", "Bring Forward", "Bring to Front",
                        "Send Backward", "Send to Back", "Group", "Ungroup"])
        XCTAssertEqual(canvas.selected, IndexSet(integer: 1))
        try invoke("Send to Back", in: menu)
        XCTAssertEqual(canvas.project.marks.first?.rect?.minX, 90)
    }

    func testCommandBracketsChangeOrder() throws {
        let canvas = try canvas(marks: (0..<3).map { rectangle(CGRect(x: 10 + $0 * 40, y: 10, width: 30, height: 30)) })
        canvas.select(IndexSet(integer: 0))
        canvas.keyDown(with: try key("]", code: 30, flags: .command))
        XCTAssertEqual(canvas.selected, IndexSet(integer: 1))
        canvas.keyDown(with: try key("}", code: 30, flags: [.command, .shift]))
        XCTAssertEqual(canvas.selected, IndexSet(integer: 2))
        canvas.keyDown(with: try key("[", code: 33, flags: .command))
        XCTAssertEqual(canvas.selected, IndexSet(integer: 1))
        canvas.keyDown(with: try key("{", code: 33, flags: [.command, .shift]))
        XCTAssertEqual(canvas.selected, IndexSet(integer: 0))
    }

    func testShiftSquaresShapesAndSnapsLines() throws {
        let canvas = try canvas()
        canvas.currentTool = .rectangle
        try drag(canvas, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 70, y: 40), flags: .shift)
        let box = try XCTUnwrap(canvas.project.marks.first?.rect)
        XCTAssertEqual(box.width, box.height, accuracy: 0.5)
        canvas.currentTool = .line
        try drag(canvas, from: CGPoint(x: 90, y: 20), to: CGPoint(x: 150, y: 27), flags: .shift)
        let points = try XCTUnwrap(canvas.project.marks.last?.points)
        XCTAssertEqual(points[0].y, points[1].y, accuracy: 0.5)
    }

    func testOptionDragLeavesTheOriginalAndMovesACopy() throws {
        let original = CGRect(x: 20, y: 20, width: 40, height: 40)
        let canvas = try canvas(marks: [rectangle(original)])
        canvas.select(IndexSet(integer: 0))
        try drag(canvas, from: CGPoint(x: 20, y: 30), to: CGPoint(x: 90, y: 30), flags: .option)
        XCTAssertEqual(canvas.project.marks.count, 2)
        XCTAssertEqual(canvas.project.marks[0].rect, original)
        XCTAssertEqual(canvas.project.marks[1].shapeBounds.minX, 90, accuracy: 0.6)
        canvas.undoChange()
        XCTAssertEqual(canvas.project.marks.count, 1)
    }

    func testDroppedImageFilesBecomeImages() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("drop.png")
        try Images.png(try blank()).write(to: file)
        let canvas = try canvas()
        XCTAssertTrue(canvas.registeredDraggedTypes.contains(.fileURL))
        XCTAssertTrue(canvas.insertImages([file], at: CGPoint(x: 10, y: 10)))
        XCTAssertEqual(canvas.project.marks.first?.kind, "image")
    }

    func testTextKeepsSeveralLinesAndGrows() throws {
        let canvas = try canvas()
        canvas.currentTool = .text
        try drag(canvas, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 120, y: 40))
        let view = try XCTUnwrap(canvas.inlineView)
        view.string = "One\nTwo\nThree\nFour"
        view.finish?(true)
        let mark = try XCTUnwrap(canvas.project.marks.first)
        XCTAssertEqual(mark.text, "One\nTwo\nThree\nFour")
        XCTAssertGreaterThan(try XCTUnwrap(mark.rect).height, 90)
    }

    // MARK: Second toolbar row

    func testShapeRowHasColorWellSizePillAndLineStyle() throws {
        let editor = try editor()
        editor.canvas.currentTool = .rectangle
        XCTAssertNotNil(button("Color", in: editor))
        XCTAssertNotNil(button("Width", in: editor))
        XCTAssertNotNil(menuButton("Line style", in: editor))
        editor.canvas.setStyle(["fill": "Quarter", "fillColor": NSNull()])
        try drag(editor.canvas, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 100, y: 80))
        XCTAssertEqual(editor.canvas.project.marks.first?.fields["fill"] as? String, "Quarter")
    }

    func testQuarterFillPaintsPolygons() throws {
        let polygon = Mark(fields: ["type": "polygon", "color": "#FF0000", "fill": "Quarter",
                                    "points": [[20, 20], [120, 20], [120, 100], [20, 100]]])
        let image = try Renderer.flattened(Project(source: try blank(), marks: [polygon]))
        let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: image).colorAt(x: 70, y: 60))
        XCTAssertEqual(pixel.redComponent, 1, accuracy: 0.05)
        XCTAssertEqual(pixel.greenComponent, 0.75, accuracy: 0.05)
    }

    func testArrowCanHaveHeadsOnBothEnds() throws {
        let editor = try editor()
        editor.canvas.currentTool = .arrow
        let headMenu = try XCTUnwrap(menuButton("Arrowhead", in: editor))
        try invoke("Both ends", in: headMenu.choiceMenu())
        try drag(editor.canvas, from: CGPoint(x: 20, y: 60), to: CGPoint(x: 140, y: 60))
        XCTAssertEqual(editor.canvas.project.marks.first?.fields["startHead"] as? String, "solidTriangle")
        try invoke("Both ends", in: try XCTUnwrap(menuButton("Arrowhead", in: editor)).choiceMenu())
        XCTAssertNil(editor.canvas.styleFields["startHead"])
    }

    func testRedactOffersEraseAndTextOnly() throws {
        let editor = try editor()
        editor.canvas.currentTool = .redact
        let style = try XCTUnwrap(menuButton("Redaction style", in: editor))
        try invoke("Erase", in: style.choiceMenu())
        XCTAssertEqual(editor.canvas.concealMode, .erase)
        try XCTUnwrap(button("Redact text only", in: editor)).performClick(nil)
        XCTAssertEqual(editor.canvas.concealMode, .eraseText)
        try invoke("Blackout", in: try XCTUnwrap(menuButton("Redaction style", in: editor)).choiceMenu())
        XCTAssertFalse(try XCTUnwrap(button("Redact text only", in: editor)).isEnabled)
    }

    func testCounterStartIsInlineWhenSelected() throws {
        let editor = try editor(marks: [Mark(fields: ["type": "step", "points": [[40, 40]], "number": 1])])
        editor.canvas.select(IndexSet(integer: 0))
        let start = try XCTUnwrap(views(try root(editor)).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityLabel() == "Start number" })
        start.stringValue = "7"
        start.sendAction(start.action, to: start.target)
        XCTAssertEqual(editor.canvas.counterSeries.start, 7)
    }

    func testDrawGroupHasEraserWithRow2PartialToggle() throws {
        let editor = try editor()
        editor.canvas.currentTool = .pen
        XCTAssertNil(button("Partial Eraser", in: editor))
        try XCTUnwrap(button("Eraser", in: editor)).performClick(nil)
        try XCTUnwrap(button("Partial", in: editor)).performClick(nil)
        XCTAssertEqual(editor.canvas.currentTool, .partialEraser)
    }

    func testSelectionBarHasLineStylesAndMore() throws {
        let editor = try editor(marks: [rectangle(CGRect(x: 20, y: 20, width: 60, height: 40))])
        editor.canvas.select(IndexSet(integer: 0))
        XCTAssertNotNil(button("Line style", in: editor))
        XCTAssertNotNil(button("More", in: editor))
        try invoke("Dashed", in: editor.lineStyleMenu())
        XCTAssertEqual(editor.canvas.project.marks.first?.fields["lineStyle"] as? String, "dashed")
    }

    func testHexSavedColorsAndEyedropper() throws {
        XCTAssertNotNil(ChromeColorPicker.parse("34c759"))
        XCTAssertNil(ChromeColorPicker.parse("#12345"))
        XCTAssertNil(ChromeColorPicker.parse("nothex"))
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        var applied: [NSColor] = []
        let picker = ChromeColorPicker(color: .red, preferences: preferences,
                                       eyedropper: { $0(.blue) }, apply: { applied.append($0) })
        let content = try XCTUnwrap(picker.contentViewController?.view)
        let hex = try XCTUnwrap(views(content).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityLabel() == "Hex color" })
        hex.stringValue = "#123456"
        hex.sendAction(hex.action, to: hex.target)
        let buttons = views(content).compactMap { $0 as? ChromeButton }
        try XCTUnwrap(buttons.first { $0.title == "Save color" }).performClick(nil)
        XCTAssertEqual(ChromeColorPicker.saved(in: preferences), ["#123456"])
        try XCTUnwrap(buttons.first { $0.title == "Eyedropper" }).performClick(nil)
        XCTAssertEqual(applied.last, .blue)
    }

    // MARK: Helpers

    private func blank() throws -> CGImage {
        let context = try XCTUnwrap(Images.context(180, 120))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 180, height: 120))
        return try XCTUnwrap(context.makeImage())
    }

    private func rectangle(_ rect: CGRect) -> Mark {
        Mark(fields: ["type": "rectangle", "color": "#FF453A",
                      "rect": [rect.minX, rect.minY, rect.width, rect.height].map { Double($0) }])
    }

    private func canvas(marks: [Mark] = []) throws -> EditorCanvas {
        _ = NSApplication.shared
        let view = EditorCanvas(project: Project(source: try blank(), marks: marks))
        view.refresh()
        return view
    }

    func testZoomKeysAndTextSelectionMenu() throws {
        let canvas = try editor().canvas
        for (characters, code, mode) in [("2", UInt16(19), EditorCanvas.ZoomMode.fitWidth), ("3", 20, .fitHeight),
                                         ("1", 18, .fit), ("0", 29, .manual)] {
            canvas.keyDown(with: try key(characters, code: code, flags: .command))
            XCTAssertEqual(canvas.zoomMode, mode, "Command-\(characters)")
        }
        XCTAssertEqual(canvas.zoomScale, 1, accuracy: 0.001)
        canvas.currentTool = .textSelect
        XCTAssertEqual(canvas.textSelectionMenu().items.map(\.title), ["Copy", "Select All"])
    }

    private func editor(marks: [Mark] = []) throws -> AnnotationEditor {
        _ = NSApplication.shared
        let window = AnnotationEditor.makeWindow(prepared: true)
        let editor = AnnotationEditor(project: Project(source: try blank(), marks: marks), window: window,
                                      zoomMode: .manual, preferences: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                      clipboard: NSPasteboard(name: .init(suite)),
                                      pin: { _ in }, report: { XCTFail("\($0)") })
        editor.canvas.setZoomPercent(100)
        editors.append(editor)
        return editor
    }

    private func root(_ editor: AnnotationEditor) throws -> NSView { try XCTUnwrap(editor.window?.contentView) }

    private func views(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + views($0) } }

    private func button(_ label: String, in editor: AnnotationEditor) -> ChromeButton? {
        editor.window?.contentView.map(views)?.compactMap { $0 as? ChromeButton }
            .first { $0.accessibilityLabel() == label || $0.title == label }
    }

    private func menuButton(_ label: String, in editor: AnnotationEditor) -> ChromeMenuButton? {
        editor.window?.contentView.map(views)?.compactMap { $0 as? ChromeMenuButton }
            .first { $0.accessibilityLabel() == label }
    }

    private func invoke(_ title: String, in menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.items.first { $0.title == title }, menu.items.map(\.title).joined(separator: ", "))
        _ = item.target?.perform(item.action, with: item)
    }

    private func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    /// `point` is in project coordinates.
    private func event(_ type: NSEvent.EventType, on canvas: EditorCanvas, at point: CGPoint,
                       flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let origin = canvas.displayRect(CGRect(origin: point, size: .zero)).origin
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(origin, to: nil),
                                                modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func drag(_ canvas: EditorCanvas, from: CGPoint, to: CGPoint, flags: NSEvent.ModifierFlags = []) throws {
        // The mapping is taken once: growing the canvas mid-drag must not move the pointer.
        let down = try event(.leftMouseDown, on: canvas, at: from, flags: flags)
        let moved = try event(.leftMouseDragged, on: canvas, at: to, flags: flags)
        let up = try event(.leftMouseUp, on: canvas, at: to, flags: flags)
        canvas.mouseDown(with: down)
        canvas.mouseDragged(with: moved)
        canvas.mouseUp(with: up)
    }
}
