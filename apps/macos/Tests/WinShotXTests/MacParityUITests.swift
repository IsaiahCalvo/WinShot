import AppKit
import ApplicationServices
import XCTest
@testable import WinShotX

final class MacParityUITests: XCTestCase {
    @MainActor
    func testPackagedAppRoutesSecondLaunchFileAndURLToSameProcess() async throws {
        guard let path = ProcessInfo.processInfo.environment["WINSHOT_TEST_LAUNCH_BUNDLE"] else {
            throw XCTSkip("Set WINSHOT_TEST_LAUNCH_BUNDLE to the isolated diagnostic bundle.")
        }
        let bundle = URL(fileURLWithPath: path, isDirectory: true)
        try XCTSkipUnless(AXIsProcessTrusted(), "Window readback requires Accessibility access.")
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = scratch.appendingPathComponent("WinShot Launch Fixture.winshot")
        try Project(source: capture()).write(to: project)
        let ready = scratch.appendingPathComponent("ready")
        let firstOpen = NSWorkspace.OpenConfiguration()
        firstOpen.createsNewApplicationInstance = true
        firstOpen.activates = false
        firstOpen.arguments = ["--benchmark-no-hotkeys", "--ready-file", ready.path]
        let running = try await NSWorkspace.shared.openApplication(at: bundle, configuration: firstOpen)
        defer { if !running.isTerminated { _ = running.terminate() } }
        let pid = running.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        func titles() throws -> [String] {
            var result: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &result)
            if status == .noValue { return [] }
            XCTAssertEqual(status, .success)
            return (try XCTUnwrap(result as? [AXUIElement])).compactMap { window in
                var title: CFTypeRef?
                AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title)
                return title as? String
            }
        }
        func waitFor(_ condition: () throws -> Bool) async throws {
            for _ in 0..<60 {
                if try condition() { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("The packaged app did not reach the expected state.")
        }
        try await waitFor { FileManager.default.fileExists(atPath: ready.path) }
        XCTAssertTrue(try titles().isEmpty)
        let reuse = NSWorkspace.OpenConfiguration()
        reuse.activates = false
        let second = try await NSWorkspace.shared.openApplication(at: bundle, configuration: reuse)
        XCTAssertEqual(second.processIdentifier, pid)
        let file = try await NSWorkspace.shared.open([project], withApplicationAt: bundle, configuration: reuse)
        XCTAssertEqual(file.processIdentifier, pid)
        try await waitFor { try titles().contains(project.lastPathComponent) }
        let settings = try XCTUnwrap(URL(string: "winshot://settings"))
        let url = try await NSWorkspace.shared.open([settings], withApplicationAt: bundle, configuration: reuse)
        XCTAssertEqual(url.processIdentifier, pid)
        try await waitFor { try titles().contains { $0.hasSuffix("Settings") } }
        try await Task.sleep(for: .milliseconds(450))
        let observed = try titles()
        XCTAssertEqual(observed.filter { $0 == project.lastPathComponent }.count, 1)
        XCTAssertEqual(observed.filter { $0.hasSuffix("Settings") }.count, 1)
        let exit = try XCTUnwrap(URL(string: "winshot://exit"))
        let quitting = try await NSWorkspace.shared.open([exit], withApplicationAt: bundle, configuration: reuse)
        XCTAssertEqual(quitting.processIdentifier, pid)
        try await waitFor { running.isTerminated }
    }

    @MainActor
    func testScreenColorPreviewAtTwoXMatchesCenterAndNeighborPixels() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 400, height: 360)
        let context = try XCTUnwrap(Images.context(800, 720))
        let background = ScreenColor(red: 25, green: 26, blue: 35)
        let center = ScreenColor(red: 242, green: 45, blue: 71)
        let left = ScreenColor(red: 31, green: 211, blue: 96)
        let above = ScreenColor(red: 44, green: 103, blue: 231)
        for (rect, color) in [(CGRect(x: 0, y: 0, width: 800, height: 720), background),
                              (CGRect(x: 200, y: 519, width: 1, height: 1), center),
                              (CGRect(x: 199, y: 519, width: 1, height: 1), left),
                              (CGRect(x: 200, y: 520, width: 1, height: 1), above)] {
            context.setFillColor(color.appKit.cgColor)
            context.fill(rect)
        }
        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try XCTUnwrap(context.makeImage()))
        var selection: ScreenColor?
        let picker = SelectorView(frame: frame, display: display, color: true,
                                  measure: false, windows: [], windowOnly: false) {
            if case .color(let color) = $0 { selection = color }
        }
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = picker
        let point = picker.convert(CGPoint(x: 100.25, y: 100.25), to: nil)
        picker.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0)))
        func pixels() throws -> CGImage {
            let image = try XCTUnwrap(Images.decode(VisualProof.bitmap(picker)))
            XCTAssertEqual([image.width, image.height], [800, 720])
            return image
        }
        func check(_ image: CGImage, atX x: Int, y: Int, color: ScreenColor,
                   file: StaticString = #filePath, line: UInt = #line) throws {
            let actual = try XCTUnwrap(ScreenColor.sample(image, x: x, y: y), file: file, line: line)
            XCTAssertEqual(actual, color, file: file, line: line)
        }
        let loupe = try pixels()
        try check(loupe, atX: 368, y: 424, color: center)
        try check(loupe, atX: 352, y: 424, color: left)
        try check(loupe, atX: 368, y: 408, color: above)
        try press("\r", flags: [], on: picker, code: 36)
        XCTAssertEqual(selection, center)

        try press("\t", flags: [], on: picker, code: 48)
        let crosshair = try pixels()
        let stroke = try XCTUnwrap(ScreenColor.sample(crosshair, x: 80, y: 201))
        XCTAssertGreaterThan(stroke.red, 130)
        try check(crosshair, atX: 200, y: 200, color: center)
        try check(crosshair, atX: 199, y: 200, color: left)
        try check(crosshair, atX: 268, y: 265, color: center)

        try press("\t", flags: [], on: picker, code: 48)
        let swatch = try pixels()
        try check(swatch, atX: 80, y: 201, color: background)
        try check(swatch, atX: 200, y: 200, color: center)
        try check(swatch, atX: 200, y: 199, color: above)
        try check(swatch, atX: 268, y: 265, color: center)
        try press("\t", flags: [.shift], on: picker, code: 48)
        try check(pixels(), atX: 268, y: 265, color: center)
        try press("\r", flags: [], on: picker, code: 36)
        XCTAssertEqual(selection, center)
    }

    @MainActor
    func testQuickAccessRightClickOnAllSurfacesUsesInboardMenu() throws {
        _ = NSApplication.shared
        let quick = QuickAccess()
        defer { quick.dismiss() }
        quick.show(try capture(), present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        let window = try XCTUnwrap(quick.panel)
        let card = try XCTUnwrap(window.contentView as? QuickAccessCard)
        let menu = try XCTUnwrap(card.menu)
        XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "|" : $0.title }, [
            "Open Annotate tool", "Pin to the screen", "Extract text", "Add background", "|",
            "Rotate left", "Rotate right", "Flip horizontal", "Flip vertical", "Resize…", "|",
            "Print…", "Save", "Save as…", "|", "Open", "Open with…", "Show in Finder", "Move to Trash",
            "|", "Share…", "|", "Save all…", "Close all", "Temporarily hide", "Close"
        ])
        XCTAssertEqual(menu.items.filter { $0.image != nil }.map(\.title),
                       ["Open Annotate tool", "Pin to the screen", "Extract text", "Add background",
                        "Rotate left", "Rotate right", "Flip horizontal", "Flip vertical", "Resize…"])
        for (title, key, flags) in [("Open Annotate tool", "e", NSEvent.ModifierFlags.command),
                                    ("Pin to the screen", "p", []), ("Extract text", "o", []), ("Add background", "b", []),
                                    ("Save", "s", .command), ("Close", "w", .command)] {
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, flags)
        }
        let screen = CGRect(x: -1600, y: 30, width: 1600, height: 900)
        let bottomRight = CGRect(x: -216, y: 46, width: 200, height: 120)
        let size = CGSize(width: 240, height: 500)
        XCTAssertEqual(QuickAccessCard.menuOrigin(card: bottomRight, menu: size, screen: screen),
                       CGPoint(x: -464, y: 46))
        XCTAssertEqual(QuickAccessCard.menuOrigin(card: bottomRight.offsetBy(dx: -1368, dy: 800), menu: size, screen: screen),
                       CGPoint(x: -1376, y: 430))

        var deliveries = 0
        card.presentContextMenu = { presented, event, owner in
            XCTAssertTrue(presented === menu)
            XCTAssertEqual(event.type, .rightMouseDown)
            XCTAssertTrue(owner === card)
            XCTAssertTrue(window.firstResponder === card)
            deliveries += 1
        }
        let targets = [card] + card.subviews
        XCTAssertEqual(targets.compactMap { $0 as? ContextChromeButton }.count, 5)
        for target in targets {
            let event = try mouse(.rightMouseDown, in: target)
            XCTAssertTrue(target.menu(for: event) === menu)
            target.rightMouseDown(with: event)
        }
        XCTAssertEqual(deliveries, targets.count)
    }

    @MainActor
    func testQuickAccessMouseAndKeyboardOpenEditorAndRouteToCard() throws {
        _ = NSApplication.shared
        let quick = QuickAccess()
        let image = try capture()
        var editors: [AnnotationEditor] = []
        defer { quick.dismiss(); editors.forEach { $0.close() } }
        var actions: [String] = []
        quick.show(image, preferences: QuickAccessPreferences(timeout: 0), present: false, restoreImage: nil,
                   copy: { _ in }, save: { _ in actions.append("save") }, edit: { _ in
                       let window = AnnotationEditor.makeWindow(prepared: true)
                       let editor = AnnotationEditor(project: Project(source: image), window: window,
                                                     pin: { _ in }, report: { XCTFail("\($0)") })
                       editor.showWindow(nil)
                       editors.append(editor)
                   }, pin: { _ in actions.append("pin") }, text: { _ in actions.append("text") },
                   backdrop: { _, _ in actions.append("background") })
        let card = try XCTUnwrap(quick.panel?.contentView as? QuickAccessCard)
        let thumbnail = try XCTUnwrap(card.subviews.compactMap { $0 as? PromiseThumbnail }.first)
        for view in [card, thumbnail] {
            try doubleClick(view)
        }
        card.mouseDown(with: try mouse(.leftMouseDown, in: card, clicks: 2))
        card.mouseDragged(with: try mouse(.leftMouseDragged, in: card, clicks: 2, dx: 10))
        card.mouseUp(with: try mouse(.leftMouseUp, in: card, clicks: 2))
        XCTAssertEqual(editors.count, 2)
        XCTAssertTrue(editors.allSatisfy { $0.window?.isVisible == true })
        let window = try XCTUnwrap(quick.panel)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(card))
        for (key, flags) in [("e", NSEvent.ModifierFlags.command), ("e", []), ("p", []), ("o", []),
                             ("b", []), ("s", .command)] {
            try press(key, flags: flags, on: card)
        }
        XCTAssertEqual(editors.count, 4)
        XCTAssertEqual(actions, ["pin", "text", "background", "save"])
        try press("w", flags: .command, on: card)
        XCTAssertNil(quick.panel)
        quick.show(image, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        try press("", flags: [], on: XCTUnwrap(quick.panel?.contentView), code: 53)
        XCTAssertNil(quick.panel)
    }

    @MainActor
    func testRecordingMenuUsesFileActionsForBothFormats() throws {
        _ = NSApplication.shared
        let image = try capture()
        for ext in ["mp4", "gif"] {
            let access = QuickAccess()
            defer { access.dismiss() }
            let url = URL(fileURLWithPath: "/Recording.\(ext)")
            var saved: URL?
            var edited: URL?
            access.show(image, preferences: .standard, present: false, mediaURL: url, restoreImage: nil,
                        copy: { _ in }, save: { _ in XCTFail("Used screenshot save") }, edit: { _ in XCTFail("Used screenshot editor") },
                        pin: { _ in XCTFail("Offered screenshot pin") }, text: { _ in XCTFail("Offered screenshot OCR") },
                        media: .init(copy: { _ in }, save: { saved = $0 }, edit: { file, _ in edited = file }))
            let card = try XCTUnwrap(access.panel?.contentView)
            let menu = try XCTUnwrap(card.menu)
            XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "|" : $0.title }, [
                "Open", "Edit video", "|", "Save a copy…", "|", "Open with…", "Show in Finder", "Move to Trash",
                "|", "Share…", "|", "Save all…", "Close all", "Temporarily hide", "Close"
            ])
            try press("e", flags: .command, on: card)
            try press("s", flags: .command, on: card)
            XCTAssertEqual(edited, url)
            XCTAssertEqual(saved, url)
        }
    }

    @MainActor
    func testPinContextMenuAndDoubleClickOpenEditor() throws {
        let app = NSApplication.shared
        let image = try capture()
        let pins = Pins()
        defer { pins.closeAll() }
        var editor: AnnotationEditor?
        defer { editor?.close() }
        let baseline = Set(app.windows.map(ObjectIdentifier.init))
        pins.add(image, edit: {
            let window = AnnotationEditor.makeWindow(prepared: true)
            let controller = AnnotationEditor(project: Project(source: image), window: window,
                                              pin: { _ in }, report: { XCTFail("\($0)") })
            controller.showWindow(nil)
            editor = controller
        }, copy: {}, save: {})
        let panel = try XCTUnwrap(app.windows.first { !baseline.contains(ObjectIdentifier($0)) && $0.title == "Pinned Capture" })
        let pin = try XCTUnwrap(panel.contentView as? PinSurface)
        pin.setHovered(true)
        var calls = 0
        pin.presentContextMenu = { menu, _, view in
            XCTAssertTrue(view === pin)
            XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "|" : $0.title }, ["Edit", "Copy", "Save…", "Lock", "|", "Close"])
            XCTAssertEqual(menu.item(withTitle: "Lock")?.keyEquivalent, "l")
            calls += 1
        }
        pin.rightMouseDown(with: try mouse(.rightMouseDown, in: pin))
        let button = try XCTUnwrap(views(pin).compactMap { $0 as? ContextChromeButton }.first)
        button.rightMouseDown(with: try mouse(.rightMouseDown, in: button))
        XCTAssertEqual(calls, 2)
        try doubleClick(pin)
        XCTAssertTrue(editor?.window?.isVisible == true)
    }

    @MainActor
    func testEditorAndComposerDarkControlsAndCollapsedRow() throws {
        _ = NSApplication.shared
        let project = Project(source: try capture(), marks: [
            Mark(fields: ["type": "rectangle", "rect": [40, 30, 80, 60], "color": "#FF453A"])
        ])
        let window = AnnotationEditor.makeWindow(prepared: true)
        let editor = AnnotationEditor(project: project, window: window, pin: { _ in }, report: { XCTFail("\($0)") })
        defer { editor.shortcutWindow?.close(); editor.close() }
        editor.installToolbar()
        let root = try XCTUnwrap(window.contentView)
        let canvas = try XCTUnwrap(window.scroller.documentView as? EditorCanvas)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        let undo = try XCTUnwrap(views(root).compactMap { $0 as? ChromeButton }.first { $0.title == "Undo" })
        XCTAssertEqual(undo.convert(undo.bounds, to: root).minX, 78, accuracy: 1)
        let cluster = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-tool-cluster" })
        for width in [1080, 980, 1220] {
            window.setContentSize(CGSize(width: width, height: 550))
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(cluster.convert(cluster.bounds, to: root).midX, root.bounds.midX, accuracy: 0.5)
        }
        let strip = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-properties" })
        XCTAssertTrue(strip.isHidden)
        let height = window.scroller.frame.height
        for tool in [EditorTool.arrow, .rectangle, .ellipse, .pen, .text, .cloud, .redact, .step, .callout, .spotlight, .magnifier, .crop] {
            canvas.currentTool = tool
            root.layoutSubtreeIfNeeded()
            XCTAssertFalse(strip.isHidden, tool.rawValue)
            XCTAssertEqual(window.scroller.frame.height, height - 36, accuracy: 0.5)
            let controls = try XCTUnwrap(strip.subviews.first)
            XCTAssertEqual(controls.frame.midX, strip.bounds.midX, accuracy: 0.5)
        }
        canvas.currentTool = .select
        XCTAssertTrue(strip.isHidden)
        XCTAssertEqual(window.scroller.frame.height, height, accuracy: 0.5)
        let point = canvas.convert(canvas.displayRect(CGRect(x: 40, y: 48, width: 1, height: 1)).origin, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { canvas.mouseDown(with: event) }
            else { canvas.mouseUp(with: event) }
        }
        let selectionBar = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-selection-quick-bar" })
        XCTAssertFalse(selectionBar.isHidden)
        let selection = canvas.convert(canvas.displayRect(canvas.selectionBounds), to: root)
        XCTAssertGreaterThan(selectionBar.frame.minY, selection.maxY)
        try press("", flags: [], on: canvas, code: 53)
        XCTAssertTrue(selectionBar.isHidden)
        editor.shortcuts()
        let sheet = try XCTUnwrap(editor.shortcutWindow)
        XCTAssertEqual(sheet.contentView?.bounds.width, 560)
        let composer = BackgroundComposer(project: project, apply: { _ in }, close: {})
        for view in [root, try XCTUnwrap(sheet.contentView), composer.view] {
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(views(view).allSatisfy { !($0 is NSPopUpButton) && !($0 is NSColorWell) })
            XCTAssertTrue(views(view).compactMap { $0 as? NSButton }.allSatisfy { !$0.isBordered && $0.bezelStyle != .rounded })
        }
    }

    private func capture() throws -> CGImage {
        let context = try XCTUnwrap(Images.context(320, 180))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor
    private func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap { views($0) } }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, in view: NSView, clicks: Int = 1, dx: CGFloat = 0) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(CGPoint(x: view.bounds.midX + dx, y: view.bounds.midY), to: nil),
                                       modifierFlags: [], timestamp: 1, windowNumber: view.window?.windowNumber ?? 0,
                                       context: nil, eventNumber: 1, clickCount: clicks, pressure: 1))
    }

    @MainActor
    private func doubleClick(_ view: NSView) throws {
        view.mouseDown(with: try mouse(.leftMouseDown, in: view, clicks: 2))
        view.mouseUp(with: try mouse(.leftMouseUp, in: view, clicks: 2))
    }

    @MainActor
    private func press(_ key: String, flags: NSEvent.ModifierFlags, on view: NSView, code: UInt16 = 0) throws {
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 1, windowNumber: view.window?.windowNumber ?? 0, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
    }
}
