import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
import WinShotStartup
@testable import WinShotX

/// One regression per finding of the two Wave 3 re-audits.
@MainActor
final class Wave3AuditFixesTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    override func tearDown() async throws { Toast.dismiss() }

    // MARK: Helpers

    private func scratch() throws -> LocalStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wave3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return LocalStore(directory: folder)
    }

    private func picture(_ width: Int = 600, _ height: Int = 400) throws -> CGImage {
        try Wave2.image(width, height) { x, y in UInt8((x + y) % 251) }
    }

    private func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        root.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] } + root.subviews.flatMap { views($0, type) }
    }

    /// Kept alive for the whole test: every control holds its editor weakly.
    private var editors: [AnnotationEditor] = []

    private func editor(_ marks: [Mark] = []) throws -> (AnnotationEditor, EditorCanvas, NSView) {
        let window = AnnotationEditor.makeWindow()
        let editor = AnnotationEditor(project: Project(source: try picture(), marks: marks), window: window,
                                      pin: { _ in }, report: { XCTFail("\($0)") })
        editors.append(editor)
        addTeardownBlock { @MainActor in window.contentView = nil; window.close() }
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        return (editor, try XCTUnwrap(window.scroller.documentView as? EditorCanvas), root)
    }

    private func press(_ canvas: EditorCanvas, at point: CGPoint, clicks: Int = 1) throws {
        let shown = canvas.displayRect(CGRect(origin: point, size: .zero)).origin
        canvas.mouseDown(with: try Wave2.mouse(canvas, .leftMouseDown, shown, clicks: clicks))
        canvas.mouseUp(with: try Wave2.mouse(canvas, .leftMouseUp, shown, clicks: clicks))
    }

    private func text(_ string: String, at y: CGFloat = 80, _ extra: [String: Any] = [:]) -> Mark {
        Mark(fields: ["type": "text", "rect": [60, y, 220, 50], "text": string, "color": "#FF453A",
                      "fontSize": 24].merging(extra) { _, new in new })
    }

    private func click(_ title: String, in root: NSView) throws {
        try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == title }, title).performClick(nil)
    }

    // MARK: 1, 10 — Quick Access keys

    func testHoverClaimsOnlyCopyAndAnnotateAndFocusedCardTakesBareCAndS() throws {
        let quick = QuickAccess()
        var copied = 0, saved = 0, edited = 0
        quick.show(try picture(60, 40), present: true, copy: { copied += 1 }, save: { saved += 1 },
                   edit: { edited += 1 }, pin: {}, text: {})
        defer { quick.dismiss() }
        let card = try XCTUnwrap(quick.panel?.contentView as? QuickAccessCard)
        card.onPointer?(true)
        XCTAssertEqual(quick.hoverKeys.claimedKeys, ["⌘c", "⌘e"])
        for key in ["p", "o", "b", "c", "s", "⌘s", "⌘w"] { quick.hoverKeys.perform(key) }
        XCTAssertEqual([copied, saved, edited], [0, 0, 0], "typing is left alone")
        quick.hoverKeys.perform("⌘e")
        XCTAssertEqual([copied, edited], [0, 1])
        card.onPointer?(false)
        // Bare C copies and keeps the card open.
        XCTAssertTrue(card.performKey(try Wave2.key(8, characters: "c")))
        XCTAssertEqual([copied, saved], [1, 0])
        XCTAssertNotNil(quick.panel)
        // S saves and closes the card.
        XCTAssertTrue(card.performKey(try Wave2.key(1, characters: "s")))
        XCTAssertEqual([copied, saved], [1, 1])
        XCTAssertNil(quick.panel)
        // Cmd+C on hovered card copies and closes the card.
        quick.show(try picture(60, 40), present: true, copy: { copied += 1 }, save: { saved += 1 },
                   edit: { edited += 1 }, pin: {}, text: {})
        let card2 = try XCTUnwrap(quick.panel?.contentView as? QuickAccessCard)
        card2.onPointer?(true)
        quick.hoverKeys.perform("⌘c")
        XCTAssertEqual([copied, saved, edited], [2, 1, 1])
        XCTAssertNil(quick.panel)
    }

    // MARK: 2 — inline text

    func testStyleChangedWhileTypingSurvivesTheCommit() throws {
        let (_, canvas, root) = try editor([text("Old")])
        canvas.currentTool = .select
        try press(canvas, at: CGPoint(x: 100, y: 100), clicks: 2)
        let typing = try XCTUnwrap(canvas.inlineView)
        typing.string = "New"
        try click("Blue", in: root)
        canvas.setStyle(["fontSize": 48, "bold": true])
        XCTAssertNotNil(canvas.inlineView, "styling does not end the edit")
        XCTAssertEqual(typing.font?.fontDescriptor.symbolicTraits.contains(.bold), true)
        canvas.commitInlineText()
        let mark = canvas.project.marks[0]
        XCTAssertEqual(mark.text, "New")
        XCTAssertEqual(mark.fields["color"] as? String, "#FF0000FF")
        XCTAssertEqual(mark.fields["bold"] as? Bool, true)
        XCTAssertEqual(mark.number("fontSize"), 48)
    }

    func testStyleChangedWhileTypingNewTextAppliesToIt() throws {
        let (_, canvas, root) = try editor([text("Bystander", at: 300)])
        canvas.select(IndexSet(integer: 0))
        canvas.currentTool = .text
        try press(canvas, at: CGPoint(x: 100, y: 100))
        try XCTUnwrap(canvas.inlineView).string = "Fresh"
        try click("Blue", in: root)
        canvas.setStyle(["italic": true])
        canvas.commitInlineText()
        XCTAssertEqual(canvas.project.marks.count, 2)
        XCTAssertEqual(canvas.project.marks[1].fields["color"] as? String, "#FF0000FF")
        XCTAssertEqual(canvas.project.marks[1].fields["italic"] as? Bool, true)
        XCTAssertNil(canvas.project.marks[0].fields["italic"])
        XCTAssertEqual(canvas.project.marks[0].fields["color"] as? String, "#FF453A")
    }

    func testEmptyingATextMarkRemovesItAndCanBeUndone() throws {
        let (_, canvas, _) = try editor([text("Gone soon")])
        canvas.currentTool = .select
        try press(canvas, at: CGPoint(x: 100, y: 100), clicks: 2)
        try XCTUnwrap(canvas.inlineView).string = "  "
        canvas.commitInlineText()
        XCTAssertTrue(canvas.project.marks.isEmpty)
        canvas.undoChange()
        XCTAssertEqual(canvas.project.marks.map(\.text), ["Gone soon"])
    }

    // MARK: 3 — Annotation Style and swatches

    func testAnnotationStyleWritesOnlyWhatWasChanged() throws {
        let (editor, canvas, _) = try editor([
            text("One", at: 80, ["fontSize": 18, "thickness": 2]),
            text("Two", at: 200, ["fontSize": 40, "thickness": 9, "italic": true])
        ])
        canvas.select(IndexSet([0, 1]))
        editor.applyStyle(editor.annotationStyleForm())
        XCTAssertNil(canvas.project.marks[0].fields["lineStyle"], "Apply with no edits writes nothing")
        let form = editor.annotationStyleForm()
        try click("Bold", in: form.view)
        let changes = form.changes()
        XCTAssertEqual(changes.fields.keys.sorted(), ["bold"])
        XCTAssertEqual(changes.text, "")
        editor.applyStyle(form)
        XCTAssertEqual(canvas.project.marks.map { $0.number("fontSize") }, [18, 40])
        XCTAssertEqual(canvas.project.marks.map { $0.number("thickness") }, [2, 9])
        XCTAssertEqual(canvas.project.marks.map(\.text), ["One", "Two"])
        XCTAssertEqual(canvas.project.marks[1].fields["italic"] as? Bool, true)
        XCTAssertEqual(canvas.project.marks.map { $0.fields["bold"] as? Bool }, [true, true])
    }

    func testAnnotationStyleWithNothingSelectedKeepsDefaultsClean() throws {
        let (editor, canvas, _) = try editor()
        let form = editor.annotationStyleForm()
        try XCTUnwrap(views(form.view, NSTextField.self).first { $0.identifier?.rawValue == "thickness" })
            .stringValue = "7"
        editor.applyStyle(form)
        XCTAssertEqual(canvas.styleFields.keys.sorted(), ["thickness"])
    }

    func testSwatchRecolorsTextThatHadItsOwnFontColor() throws {
        let (_, canvas, root) = try editor([text("Tinted", at: 80, ["fontColor": "#00FF00"])])
        canvas.setStyle(["fontColor": "#00FF00"])
        canvas.select(IndexSet(integer: 0))
        try click("Blue", in: root)
        XCTAssertEqual(canvas.project.marks[0].fields["color"] as? String, "#FF0000FF")
        XCTAssertNil(canvas.project.marks[0].fields["fontColor"])
        XCTAssertNil(canvas.styleFields["fontColor"])
    }

    // MARK: 4 — empty-canvas menu

    func testCanvasMenuRebuildsOnEveryOpen() throws {
        let (editor, canvas, _) = try editor()
        let menu = try XCTUnwrap(canvas.menu)
        let delegate = try XCTUnwrap(menu.delegate)
        editor.applyToCard = { _ in }
        editor.captureRegion = { _ in }
        delegate.menuNeedsUpdate?(menu)
        let first = menu.items.map(\.title)
        delegate.menuNeedsUpdate?(menu)
        XCTAssertEqual(menu.items.map(\.title), first, "nothing is doubled")
        XCTAssertTrue(first.contains("Apply to Quick Access"))
        XCTAssertTrue(first.contains("Add Capture…"))
        XCTAssertEqual(first.filter { $0 == "Paste Image" }.count, 1)
    }

    // MARK: 5 — media editor width

    private func assertFits(_ editor: MediaEditor, width: CGFloat, file: StaticString = #filePath,
                            line: UInt = #line) throws {
        let window = try XCTUnwrap(editor.window)
        let content = try XCTUnwrap(window.contentView)
        window.setContentSize(CGSize(width: width, height: 600))
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).width, width, accuracy: 0.5,
                       file: file, line: line)
        for control in views(content, NSControl.self) where !control.isHiddenOrHasHiddenAncestor {
            let frame = control.convert(control.bounds, to: content)
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control)", file: file, line: line)
            XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(control) \(control.accessibilityLabel() ?? "")",
                                     file: file, line: line)
        }
    }

    func testAWidePictureNeverPushesTrimmerOrGIFControlsOffTheWindow() throws {
        for gif in [false, true] {
            let store = try scratch()
            let editor = MediaEditor(url: store.directory.appendingPathComponent("Clip.mp4"), gif: gif,
                                     proofImage: try picture(1280, 720), settingsStore: store,
                                     report: { XCTFail("\($0)") })
            defer { editor.window?.close() }
            try assertFits(editor, width: gif ? 700 : 760)
            let content = try XCTUnwrap(editor.window?.contentView)
            editor.progress.isHidden = false
            for label in views(content, NSTextField.self) where !label.isEditable && label.stringValue.isEmpty {
                label.stringValue = "Saved " + String(repeating: "A very long recording name ", count: 6) + ".mp4"
            }
            try assertFits(editor, width: gif ? 700 : 760)
            // The narrowest the window allows, with the long status still showing.
            try assertFits(editor, width: 620)
        }
    }

    // MARK: 6 — Measure

    func testCommandCCopiesAgainWithoutAKeyUp() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let image = try Wave2.image(200, 150) { x, y in
            CGRect(x: 40, y: 30, width: 60, height: 50).contains(CGPoint(x: x, y: y)) ? 0 : 255
        }
        var copied: [String] = []
        let overlay = MeasurementOverlay(tolerance: 30, windows: []) { copied.append($0) }
        let view = MeasurementView(frame: CGRect(x: 0, y: 0, width: 200, height: 150),
                                   display: FrozenDisplay(screen: screen, id: 7, image: image), overlay: overlay)
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        view.mouseMoved(with: try Wave2.mouse(view, .mouseMoved, CGPoint(x: 60, y: 50)))
        view.keyDown(with: try Wave2.key(8, .command))
        view.keyDown(with: try Wave2.key(8, .command))
        XCTAssertEqual(copied.count, 2)
        view.keyDown(with: try Wave2.key(8, [.command, .shift]))
        view.keyDown(with: try Wave2.key(8, [.command, .shift]))
        XCTAssertEqual(copied.count, 4)

        // A held H whose release ⌘ swallowed does not stay held.
        view.keyDown(with: try Wave2.key(4))
        XCTAssertEqual(view.liveAxes, [.horizontal])
        view.flagsChanged(with: try Wave2.key(55, .command, type: .flagsChanged))
        view.flagsChanged(with: try Wave2.key(55, type: .flagsChanged))
        XCTAssertEqual(view.liveAxes, [.horizontal, .vertical])
    }

    // MARK: 7 — Input Monitoring

    func testKeystrokeOverlayAsksForInputMonitoringOnce() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: try scratch(), pasteboard: board)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        var asked = 0
        app.listenAccess = { false }
        app.requestListenAccess = { asked += 1 }
        var options = RecordingOptions.standard
        options.shortcutOverlay = false
        options.hideCursorOnTyping = false
        XCTAssertFalse(app.askForKeystrokeAccess(options))
        XCTAssertEqual(asked, 0)
        options.shortcutOverlay = true
        XCTAssertTrue(app.askForKeystrokeAccess(options))
        XCTAssertTrue(app.askForKeystrokeAccess(options))
        XCTAssertEqual(asked, 1)
    }

    // MARK: 8 — All-in-One

    func testPlainClickOnTheHighlightedWindowCapturesIt() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        var preferences = SelectorPreferences.standard
        preferences.rememberAllInOne = false
        var results: [Selection] = []
        let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 400, height: 300),
                                display: FrozenDisplay(screen: screen, id: 3, image: try picture(400, 300)),
                                color: false, measure: false,
                                windows: [CaptureWindow(id: 9, frame: CGRect(x: 20, y: 20, width: 200, height: 150))],
                                windowOnly: false, allInOne: false, preferences: preferences, command: .region,
                                picks: RegionPicks()) { results.append($0) }
        view.elementChain = { _, _ in [] }
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        let point = CGPoint(x: 100, y: 100)
        view.mouseMoved(with: try Wave2.mouse(view, .mouseMoved, point))
        view.mouseDown(with: try Wave2.mouse(view, .leftMouseDown, point))
        view.mouseUp(with: try Wave2.mouse(view, .leftMouseUp, point))
        guard case .window(let id) = results.first else { return XCTFail("\(results)") }
        XCTAssertEqual(id, 9)
    }

    // MARK: 9 — crop

    func testCropAsksBeforeDroppingAMarkThatIsFullyOutside() throws {
        let (_, canvas, _) = try editor([Mark(fields: ["type": "rectangle", "rect": [450, 300, 60, 40]])])
        var prompts = 0
        canvas.confirmFlattenedCrop = { prompts += 1; return false }
        canvas.currentTool = .crop
        let a = canvas.displayRect(CGRect(x: 20, y: 20, width: 0, height: 0)).origin
        let b = canvas.displayRect(CGRect(x: 220, y: 180, width: 0, height: 0)).origin
        canvas.mouseDown(with: try Wave2.mouse(canvas, .leftMouseDown, a))
        canvas.mouseDragged(with: try Wave2.mouse(canvas, .leftMouseDragged, b))
        canvas.mouseUp(with: try Wave2.mouse(canvas, .leftMouseUp, b))
        XCTAssertFalse(canvas.applyPendingCrop())
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(canvas.project.marks.count, 1)
    }

    // MARK: 11, 12 — composer and lock

    func testBackgroundComposerTakesTheTextStillBeingTyped() throws {
        let (editor, canvas, _) = try editor()
        canvas.currentTool = .text
        try press(canvas, at: CGPoint(x: 100, y: 100))
        try XCTUnwrap(canvas.inlineView).string = "Kept"
        let before = Set(NSApp.windows)
        editor.background()
        defer { NSApp.windows.filter { !before.contains($0) }.forEach { $0.close() } }
        XCTAssertNil(canvas.inlineView)
        XCTAssertEqual(canvas.project.marks.map(\.text), ["Kept"])
    }

    func testLockingRefreshesTheQuickBarAtOnce() throws {
        let (_, canvas, root) = try editor([Mark(fields: ["type": "rectangle", "rect": [150, 120, 200, 100]])])
        canvas.select(IndexSet(integer: 0))
        func delete() throws -> ChromeButton {
            let bar = try XCTUnwrap(views(root, NSView.self).first {
                $0.accessibilityIdentifier() == "editor-selection-quick-bar"
            })
            return try XCTUnwrap(views(bar, ChromeButton.self).first { $0.title == "Delete" })
        }
        XCTAssertTrue(try delete().isEnabled)
        canvas.toggleLock()
        XCTAssertFalse(try delete().isEnabled)
        canvas.toggleLock()
        XCTAssertTrue(try delete().isEnabled)
    }

    // MARK: 13 — pins

    func testMiddleClickClosesAPin() async throws {
        let pins = Pins()
        let before = Set(NSApp.windows)
        pins.add(try picture(300, 200), edit: {}, copy: {}, save: {})
        let window = try XCTUnwrap(NSApp.windows.first { !before.contains($0) && $0.title == "Pinned Capture" })
        defer { window.close() }
        let surface = try XCTUnwrap(window.contentView as? PinSurface)
        let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                                          mouseCursorPosition: .zero, mouseButton: .center))
        surface.otherMouseDown(with: try XCTUnwrap(NSEvent(cgEvent: event)))
        for _ in 0..<60 where window.isVisible { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(window.isVisible)
    }

    // MARK: 14 — GIF editor

    private func gif(in folder: URL, delays: [Double]) throws -> URL {
        let url = folder.appendingPathComponent("Source.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString,
                                                                        delays.count, nil))
        for (index, delay) in delays.enumerated() {
            let image = try Wave2.image(64, 40) { x, _ in UInt8((x + index * 20) % 251) }
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary:
                [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    func testSaveGIFTakesTheOutFrameStillBeingTypedAndOffersEveryRate() async throws {
        let store = try scratch()
        let output = store.directory.appendingPathComponent("Out.gif")
        let editor = MediaEditor(url: try gif(in: store.directory, delays: Array(repeating: 0.1, count: 10)), gif: true, settingsStore: store,
                                 chooseDestination: { _ in output }, report: { XCTFail("\($0)") })
        defer { editor.window?.close() }
        let content = try XCTUnwrap(editor.window?.contentView)
        let rates = try XCTUnwrap(views(content, NSPopUpButton.self).first { $0.itemTitles.contains("Source") })
        XCTAssertEqual(rates.itemTitles, ["Source", "5", "10", "12", "15", "20", "24", "25", "30", "50"])
        rates.selectItem(withTitle: "Source")
        XCTAssertEqual(editor.gifExportFPS, 10, accuracy: 0.01)
        let out = try XCTUnwrap(views(content, NSTextField.self).first { $0.accessibilityLabel() == "Out frame" })
        out.stringValue = "4"
        try click("Save GIF", in: content)
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: output.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try GIFSource(url: output).count, 4)
    }

    func testSourceRateKeepsEachFramesOwnDelay() async throws {
        let store = try scratch()
        let output = store.directory.appendingPathComponent("Out.gif")
        let delays = [0.5, 0.05, 0.2, 0.03]
        let editor = MediaEditor(url: try gif(in: store.directory, delays: delays), gif: true, settingsStore: store,
                                 chooseDestination: { _ in output }, report: { XCTFail("\($0)") })
        defer { editor.window?.close() }
        let content = try XCTUnwrap(editor.window?.contentView)
        try XCTUnwrap(views(content, NSPopUpButton.self).first { $0.itemTitles.contains("Source") })
            .selectItem(withTitle: "Source")
        try click("Save GIF", in: content)
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: output.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let written = try GIFSource(url: output)
        XCTAssertEqual(written.count, 4)
        for index in delays.indices {
            XCTAssertEqual(written.start(of: index + 1) - written.start(of: index), delays[index], accuracy: 0.001)
        }
    }

    func testRemovingMarksWhileTypingNeverRewritesAnotherMark() throws {
        let (_, canvas, root) = try editor([text("Same", at: 80), text("Same", at: 250)])
        canvas.currentTool = .select
        try press(canvas, at: CGPoint(x: 100, y: 100), clicks: 2)
        try XCTUnwrap(canvas.inlineView).string = "Edited"
        try click("Delete", in: root)
        XCTAssertNil(canvas.inlineView)
        XCTAssertEqual(canvas.project.marks.map(\.text), ["Same"])
        XCTAssertEqual(canvas.project.marks[0].rect?.minY, 250)
    }

    // MARK: 15 — History

    func testHistoryFollowsRenamesAndDeletes() throws {
        let store = try scratch()
        for width in [30, 50] {
            try store.addToHistory("png", limit: 10) { try Images.png(self.picture(width, 20)).write(to: $0) }
        }
        let history = HistoryWindow(store: store, open: { _ in })
        let window = try XCTUnwrap(history.window)
        history.showWindow(nil)
        defer { window.close() }
        let grid = try XCTUnwrap(views(try XCTUnwrap(window.contentView), HistoryGrid.self).first)
        func urls() -> [URL] {
            (0..<history.collectionView(grid, numberOfItemsInSection: 0)).compactMap {
                history.collectionView(grid, pasteboardWriterForItemAt: IndexPath(item: $0, section: 0)) as? URL
            }
        }
        func records() -> [HistoryItem] { store.load("history.json", fallback: [HistoryItem]()) }
        try store.rename(records()[0], stem: "Renamed")
        XCTAssertTrue(urls().contains { $0.lastPathComponent == "Renamed.png" })
        try store.delete(records()[0])
        XCTAssertEqual(urls().count, 1)
    }

    // MARK: 16 — scrolling

    func testAnAbandonedScrollingCaptureStillDeliversItsStitch() async throws {
        let frame = try picture(200, 160)
        let source = ScrollSource(image: { frame }, isVisible: { true }, pointerInside: { true },
                                  canAutoScroll: { true }, post: { _, _ in })
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let session = ScrollingCapture(source: source, rect: CGRect(x: 0, y: 0, width: 200, height: 160),
                                       region: CGRect(x: screen.minX + 300, y: screen.minY + 300, width: 200, height: 160),
                                       direction: .down)
        session.idleTimeout = .milliseconds(900)
        let run = Task { try await session.run() }
        try await Task.sleep(for: .milliseconds(100))
        session.start()
        let image = try await run.value
        XCTAssertEqual(image?.height, 160)
    }
}
