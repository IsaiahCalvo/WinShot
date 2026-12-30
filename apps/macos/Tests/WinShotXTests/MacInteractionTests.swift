import AppKit
import WinShotStartup
import XCTest
@testable import WinShotX

final class MacInteractionTests: XCTestCase {
    @MainActor
    func testMouseDragDrawsRectangleAndSupportsUndoRedo() throws {
        let canvas = try canvas()
        canvas.currentTool = .rectangle
        try drag(canvas, from: CGPoint(x: 22, y: 25), to: CGPoint(x: 80, y: 70))
        XCTAssertEqual(canvas.project.marks.first?.rect, CGRect(x: 22, y: 25, width: 58, height: 45))
        canvas.undoChange()
        XCTAssertTrue(canvas.project.marks.isEmpty)
        canvas.redoChange()
        XCTAssertEqual(canvas.project.marks.count, 1)
    }

    @MainActor
    func testSelectDragMovesExistingMark() throws {
        let canvas = try canvas(marks: [Mark(fields: ["type": "rectangle", "rect": [24, 24, 48, 42]])])
        let original = canvas.project.marks[0].bounds
        try drag(canvas, from: CGPoint(x: 30, y: 24), to: CGPoint(x: 45, y: 41))
        XCTAssertEqual(canvas.selected, IndexSet(integer: 0))
        XCTAssertEqual(canvas.project.marks.first?.bounds, original.offsetBy(dx: 15, dy: 17))
    }

    @MainActor
    func testInlineTextCommandReturnCommitsMark() throws {
        let canvas = try canvas()
        canvas.currentTool = .text
        try drag(canvas, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 105, y: 55))
        let field = try XCTUnwrap(canvas.inlineView)
        field.string = "Release note"
        field.finish?(true)
        XCTAssertEqual(canvas.project.marks.first?.text, "Release note")
        XCTAssertNil(field.superview)
    }

    @MainActor
    func testInlineTextEscapeKeepsExistingText() throws {
        let canvas = try canvas(marks: [
            Mark(fields: ["type": "text", "rect": [24, 24, 110, 42], "text": "Original"])
        ])
        canvas.mouseDown(with: try event(.leftMouseDown, on: canvas, at: CGPoint(x: 30, y: 30), clicks: 2))
        let field = try XCTUnwrap(canvas.inlineView)
        field.string = "Discard this"
        field.finish?(false)
        XCTAssertEqual(canvas.project.marks.first?.text, "Original")
    }

    @MainActor
    func testEditorCentersSmallImageWithoutDisablingScrollForLargeImage() {
        let clip = CenteredEditorClip(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let document = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 640))
        clip.documentView = document
        let actual = clip.constrainBoundsRect(CGRect(x: 20, y: 150, width: 400, height: 300))
        XCTAssertEqual(actual.origin, CGPoint(x: -100, y: 150))
    }

    @MainActor
    func testQuickAccessButtonsRouteActions() throws {
        let panel = QuickAccess()
        panel.isOptionHeld = { false } // Exercise normal Copy regardless of live keyboard modifiers.
        var actions: [String] = []
        let src = try image()
        func showFresh() throws -> NSView {
            panel.show(src, present: false, copy: { actions.append("Copy") }, save: { actions.append("Save") },
                       edit: { actions.append("Edit") }, pin: { actions.append("Pin") }, text: { actions.append("OCR") })
            return try XCTUnwrap(panel.panel?.contentView)
        }
        var root = try showFresh()
        try XCTUnwrap(descendants(root, NSButton.self).first { $0.title == "Edit" }).performClick(nil)
        let menu = try XCTUnwrap(root.menu)
        let extract = try XCTUnwrap(menu.item(withTitle: "Extract text"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(extract.action), to: extract.target, from: extract))
        try XCTUnwrap(descendants(root, NSButton.self).first { $0.title == "Copy" }).performClick(nil)
        XCTAssertNil(panel.panel)
        root = try showFresh()
        try XCTUnwrap(descendants(root, NSButton.self).first { $0.title == "Save" }).performClick(nil)
        XCTAssertNil(panel.panel)
        root = try showFresh()
        try XCTUnwrap(descendants(root, NSButton.self).first { $0.title == "Pin" }).performClick(nil)
        XCTAssertNil(panel.panel)
        XCTAssertEqual(actions, ["Edit", "OCR", "Copy", "Save", "Pin"])
        root = try showFresh()
        try XCTUnwrap(descendants(root, NSButton.self).first { $0.title == "Close" }).performClick(nil)
        XCTAssertNil(panel.panel)
    }

    @MainActor
    func testHistorySearchAndEnterOpenTheSelectedFile() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LocalStore(directory: folder)
        try store.addToHistory("png", limit: 10) { try Images.png(image()).write(to: $0) }
        try store.addToHistory("gif", limit: 10) { try Data([0]).write(to: $0) }
        var opened: URL?
        let history = HistoryWindow(store: store) { opened = $0 }
        let root = try XCTUnwrap(history.window?.contentView)
        let search = try XCTUnwrap(descendants(root, NSSearchField.self).first)
        let grid = try XCTUnwrap(descendants(root, HistoryGrid.self).first)
        XCTAssertEqual(history.collectionView(grid, numberOfItemsInSection: 0), 2)
        search.stringValue = "PNG"
        history.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(history.collectionView(grid, numberOfItemsInSection: 0), 1)
        grid.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                  timestamp: 0, windowNumber: 0, context: nil,
                                                  characters: "\r", charactersIgnoringModifiers: "\r",
                                                  isARepeat: false, keyCode: 36))
        grid.keyDown(with: enter)
        XCTAssertEqual(opened?.pathExtension, "png")
    }

    @MainActor
    func testFinderServiceOpensImageFileFromPasteboard() throws {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
        try Images.png(image()).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL]))
        let app = WinShotApp(startup: StartupContext(enabled: false))
        let previous = Set(NSApp.windows)
        var error: NSString?
        app.editWithWinShot(pasteboard, userData: nil, error: &error)
        XCTAssertNil(error)
        let opened = NSApp.windows.first { !previous.contains($0) && $0.isVisible }
        defer { opened?.close() }
        XCTAssertTrue(opened?.firstResponder is EditorCanvas)
    }

    @MainActor
    func testFinderServiceRejectsUnsupportedPasteboard() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("plain text only", forType: .string)
        var error: NSString?
        WinShotApp(startup: StartupContext(enabled: false)).editWithWinShot(pasteboard, userData: nil, error: &error)
        XCTAssertEqual(error as String?, "WinShot X could not read the selected image.")
    }

    func testDesktopLayoutUsesMixedDisplayOriginsAndRetinaScale() {
        let retina = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let external = CGRect(x: -1920, y: 170, width: 1920, height: 1080)
        let layout = DesktopLayout(bounds: retina.union(external), scale: 2)
        XCTAssertEqual(layout.pixelRect(for: retina), CGRect(x: 3840, y: 0, width: 3024, height: 1964))
        XCTAssertEqual(layout.pixelRect(for: external), CGRect(x: 0, y: 340, width: 3840, height: 2160))
    }

    @MainActor
    private func canvas(marks: [Mark] = []) throws -> EditorCanvas {
        _ = NSApplication.shared
        let view = EditorCanvas(project: Project(source: try image(), marks: marks))
        view.refresh()
        return view
    }

    private func image() throws -> CGImage {
        let context = try XCTUnwrap(Images.context(180, 120))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 180, height: 120))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor
    private func event(_ type: NSEvent.EventType, on canvas: EditorCanvas, at point: CGPoint, clicks: Int = 1) throws -> NSEvent {
        // Canvas uses a 96-point margin around the project at 100% zoom.
        let location = canvas.convert(CGPoint(x: point.x + 96, y: point.y + 96), to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                               windowNumber: 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    @MainActor
    private func drag(_ view: EditorCanvas, from: CGPoint, to: CGPoint) throws {
        view.mouseDown(with: try event(.leftMouseDown, on: view, at: from))
        view.mouseDragged(with: try event(.leftMouseDragged, on: view, at: to))
        view.mouseUp(with: try event(.leftMouseUp, on: view, at: to))
    }

    private func descendants<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
        view.subviews.flatMap { child in
            (child as? T).map { [$0] } ?? descendants(child, type)
        }
    }
}
