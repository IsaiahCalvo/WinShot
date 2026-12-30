import AppKit
import WinShotStartup
import XCTest
@testable import WinShotX

/// Wave A: the Capture / Option-W / All-in-One / Color selector against the shipped Windows behaviour.
/// Everything here uses synthetic desktops, in-memory views and injected closures, so nothing
/// reads or writes the user's settings, history, clipboard or Pictures folder.
@MainActor
final class WaveAOverlayTests: XCTestCase {
    private var frame = CGRect(x: 0, y: 0, width: 600, height: 400)
    private var savedPolicy: (() -> Bool)?
    private var hosts: [NSWindow] = []
    private var views: [SelectorView] = []

    private final class CursorProbe: SelectorView {
        var applications: [NSCursor] = []
        var cursorRects: [(CGRect, NSCursor)] = []

        override func applyCursor(_ cursor: NSCursor) {
            applications.append(cursor)
            super.applyCursor(cursor)
        }

        override func addCursorRect(_ rect: NSRect, cursor: NSCursor) {
            cursorRects.append((rect, cursor))
            super.addCursorRect(rect, cursor: cursor)
        }
    }

    override func setUp() async throws {
        _ = NSApplication.shared
        savedPolicy = WinShotMotion.policy
        WinShotMotion.policy = { false }
    }

    override func tearDown() async throws {
        views.forEach { $0.releaseFrame() }
        hosts.forEach { $0.dismissSurface() }
        views = []
        hosts = []
        WinShotMotion.policy = savedPolicy
    }

    // MARK: Fixtures

    /// A flat mid-grey desktop at 2x, so a dimmed pixel and a lit one are unmistakable.
    private func desktop(width: Int = 1200, height: Int = 800, gray: CGFloat = 0.5) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeView(color: Bool = false, windowOnly: Bool = false, allInOne: Bool = false,
                          windows: [CaptureWindow] = [], preferences: SelectorPreferences = .standard,
                          command: Command = .region, picks: RegionPicks? = nil, gray: CGFloat = 0.5,
                          finish: @escaping (Selection) -> Void = { _ in }) throws -> SelectorView {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try desktop(gray: gray))
        let view = SelectorView(frame: frame, display: display, color: color, measure: false, windows: windows,
                                windowOnly: windowOnly, allInOne: allInOne, preferences: preferences,
                                command: command, picks: picks, finish: finish)
        let host = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = view
        hosts.append(host)
        views.append(view)
        return view
    }

    /// A window whose desktop rectangle is `local`, on the main display.
    private func window(_ id: CGWindowID, _ local: CGRect) -> CaptureWindow {
        CaptureWindow(id: id, frame: local.offsetBy(dx: CGDisplayBounds(CGMainDisplayID()).minX,
                                                    dy: CGDisplayBounds(CGMainDisplayID()).minY), appName: "Notes")
    }

    private func mouse(_ type: NSEvent.EventType, _ view: SelectorView, _ point: CGPoint,
                       flags: NSEvent.ModifierFlags = [], clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: flags,
                                         timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                         eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    private func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = [],
                     in view: SelectorView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                       characters: characters, charactersIgnoringModifiers: characters,
                                       isARepeat: false, keyCode: code))
    }

    private func flagsChanged(_ flags: NSEvent.ModifierFlags, code: UInt16, in view: SelectorView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                       characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                                       keyCode: code))
    }

    private func drag(_ view: SelectorView, from: CGPoint, to: CGPoint, flags: NSEvent.ModifierFlags = []) throws {
        view.mouseMoved(with: try mouse(.mouseMoved, view, from))
        view.mouseDown(with: try mouse(.leftMouseDown, view, from, flags: flags))
        view.mouseDragged(with: try mouse(.leftMouseDragged, view, to, flags: flags))
        view.mouseUp(with: try mouse(.leftMouseUp, view, to, flags: flags))
    }

    private func render(_ view: SelectorView) throws -> CGImage {
        let data = try VisualProof.bitmap(view)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: data))
        return try XCTUnwrap(rep.cgImage)
    }

    private func alpha(of image: CGImage, x: Int, y: Int) throws -> Int {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return Int(pixel[3])
    }

    private func luminance(_ image: CGImage, _ point: CGPoint, scale: CGFloat = 2) throws -> Int {
        let color = try XCTUnwrap(ScreenColor.sample(image, x: Int(point.x * scale), y: Int(point.y * scale)))
        return Int(color.red) + Int(color.green) + Int(color.blue)
    }

    // MARK: P0-1 panel frames

    func testOverlayAndRecordingPanelsKeepTheExactScreenFrameIncludingTheMenuBar() throws {
        for screen in NSScreen.screens {
            let full = screen.frame
            let overlay = OverlayPanel.make(covering: full)
            XCTAssertEqual(overlay.constrainFrameRect(full, to: screen), full)
            // A frame that reaches into the menu bar or notch is never nudged down.
            let reaching = CGRect(x: full.minX, y: full.minY, width: full.width, height: full.height + 38)
            XCTAssertEqual(overlay.constrainFrameRect(reaching, to: screen), reaching)
            XCTAssertEqual(overlay.level, .screenSaver)
            XCTAssertEqual(overlay.frame, full)
            overlay.alphaValue = 0
            overlay.ignoresMouseEvents = true
            overlay.orderFrontRegardless()
            XCTAssertEqual(overlay.frame, full, "ordering front must not shift the panel below the menu bar")
            XCTAssertEqual(overlay.frame.maxY, screen.frame.maxY)
            XCTAssertEqual(overlay.frame.minY, screen.frame.minY)
            overlay.orderOut(nil)
            overlay.close()

            let recording = RecordingPanel.floating(size: full.size, canActivate: false)
            XCTAssertEqual(recording.constrainFrameRect(full, to: screen), full)
            XCTAssertEqual(recording.constrainFrameRect(reaching, to: screen), reaching)
            recording.level = .screenSaver
            recording.setFrame(full, display: false)
            recording.alphaValue = 0
            recording.ignoresMouseEvents = true
            recording.orderFrontRegardless()
            XCTAssertEqual(recording.frame, full)
            recording.orderOut(nil)
            recording.close()
        }
    }

    func testStockPanelWouldHaveBeenPushedBelowTheMenuBar() throws {
        // Records the bug this wave fixes; informational where the display has no menu-bar inset.
        let screen = try XCTUnwrap(NSScreen.main)
        let stock = NSPanel(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        let constrained = stock.constrainFrameRect(screen.frame, to: screen)
        let inset = screen.frame.maxY - screen.visibleFrame.maxY
        XCTContext.runActivity(named: "stock constrain on \(screen.frame): \(constrained) (menu bar/notch inset \(inset) pt)") { _ in }
        XCTAssertEqual(OverlayPanel.make(covering: screen.frame).constrainFrameRect(screen.frame, to: screen), screen.frame)
    }

    // MARK: P0-2 CG display coordinates

    func testDesktopOriginIsCGDisplayBoundsOrigin() throws {
        let view = try makeView()
        XCTAssertEqual(view.desktopOrigin, CGDisplayBounds(CGMainDisplayID()).origin)
        let origin = view.desktopOrigin
        let desktopRect = CGRect(x: origin.x + 40, y: origin.y + 60, width: 100, height: 50)
        XCTAssertEqual(view.viewFrame(of: desktopRect), CGRect(x: 40, y: 60, width: 100, height: 50))
        // Anything outside the display is clipped to it.
        XCTAssertEqual(view.viewFrame(of: CGRect(x: origin.x - 20, y: origin.y - 20, width: 70, height: 70)),
                       CGRect(x: 0, y: 0, width: 50, height: 50))
    }

    // MARK: P1-1 rounded window highlight

    func testWindowHoverCutoutAndWashHugRoundedCorners() throws {
        let local = CGRect(x: 100, y: 80, width: 300, height: 220)
        let view = try makeView(windowOnly: true, windows: [window(1, local)])
        view.showProofWindow(window(1, local))
        XCTAssertTrue(view.hoverWindowStyle)
        let image = try render(view)
        let inside = try luminance(image, CGPoint(x: local.midX, y: local.midY - 40))
        let corner = try luminance(image, CGPoint(x: local.minX + 1.5, y: local.minY + 1.5))
        let outside = try luminance(image, CGPoint(x: local.minX - 20, y: local.minY - 20))
        XCTAssertGreaterThan(inside, corner + 60, "the dim must still cover the square corner outside the rounded window")
        XCTAssertEqual(corner, outside, accuracy: 24, "the square corner reads as dimmed backdrop, not as window")
        XCTAssertEqual(SelectorView.windowCornerRadius(for: local), 8)
        XCTAssertEqual(SelectorView.windowCornerRadius(for: CGRect(x: 0, y: 0, width: 10, height: 40)), 5)
        XCTAssertEqual(SelectorView.windowCornerRadius(for: CGRect(x: 0, y: 0, width: 400, height: 8)), 4)
    }

    func testWindowHoverUsesSquareCornersForMaximizedAndDisplaySpanningWindows() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let full = CGRect(origin: .zero, size: screen.frame.size)
        let work = CGRect(x: screen.visibleFrame.minX - screen.frame.minX,
                          y: screen.frame.maxY - screen.visibleFrame.maxY,
                          width: screen.visibleFrame.width, height: screen.visibleFrame.height)
        let floating = work.insetBy(dx: 40, dy: 50)
        frame = full
        let view = try makeView(windowOnly: true)
        for rect in [full, work, full.offsetBy(dx: -40, dy: 0)] {
            view.showProofWindow(window(1, rect))
            XCTAssertEqual(view.hoverCornerRadius, 0)
        }
        view.showProofWindow(window(2, floating))
        XCTAssertEqual(view.hoverCornerRadius, 8)
    }

    func testRepeatedWindowHoverKeepsCursorRectAndLeavesChromeClean() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let local = CGRect(x: 100, y: 80, width: 300, height: 220)
        let adjacent = CGRect(x: 420, y: 80, width: 160, height: 220)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try desktop())
        let view = CursorProbe(frame: frame, display: display, color: false, measure: false,
                               windows: [window(1, local), window(2, adjacent)], windowOnly: true) { _ in }
        let host = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = view
        defer { host.dismissSurface() }

        NSCursor.arrow.set()
        view.mouseMoved(with: try mouse(.mouseMoved, view, CGPoint(x: 150, y: 150)))
        XCTAssertEqual(view.hoverPresentation, local)
        XCTAssertEqual(view.applications.count, 1)
        view.resetCursorRects()
        XCTAssertEqual(view.cursorRects.last?.0, view.bounds)
        XCTAssertTrue(view.cursorRects.last?.1 === SelectorCursors.camera)

        view.cursorRects.removeAll()
        host.displayIfNeeded()
        let dirtyViews = { view.subviews.filter(\.needsDisplay).map { String(describing: type(of: $0)) } }
        XCTAssertEqual(dirtyViews(), [], "The initial display pass should settle the backdrop and chrome")
        for x in 151...200 {
            view.mouseMoved(with: try mouse(.mouseMoved, view, CGPoint(x: CGFloat(x), y: 150)))
        }
        XCTAssertEqual(view.applications.count, 1)
        XCTAssertTrue(view.cursorRects.isEmpty)
        XCTAssertEqual(dirtyViews(), [])

        NSCursor.arrow.set()
        view.mouseMoved(with: try mouse(.mouseMoved, view, CGPoint(x: 201, y: 150)))
        XCTAssertEqual(view.applications.count, 2, "Restore the camera if AppKit changed the current cursor")
        XCTAssertTrue(view.cursorRects.isEmpty, "Cursor recovery reuses the existing rectangle")
        XCTAssertEqual(dirtyViews(), [])

        view.cursorUpdate(with: try mouse(.mouseMoved, view, CGPoint(x: 201, y: 150)))
        XCTAssertEqual(view.applications.count, 3, "Reapply the camera when WindowServer requests a cursor update")
        XCTAssertTrue(view.cursorRects.isEmpty)
        XCTAssertEqual(dirtyViews(), [])

        try view.mouseMoved(with: mouse(.mouseMoved, view, CGPoint(x: 460, y: 150)))
        XCTAssertEqual(view.hoverPresentation, adjacent)
        XCTAssertEqual(view.applications.count, 4, "Keep the camera applied across a window boundary")
        XCTAssertTrue(view.cursorRects.isEmpty)

        view.keyDown(with: try key(" ", code: 49, in: view))
        view.resetCursorRects()
        XCTAssertTrue(view.cursorRects.last?.1 === NSCursor.crosshair)
        XCTAssertEqual(view.applications.count, 5)
    }

    func testFrozenBackdropExportsInScreenOrientationAfterFrameReplacement() throws {
        let view = try makeView(windowOnly: true)
        let context = try XCTUnwrap(Images.context(1200, 800))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 400, width: 1200, height: 400))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 400))
        view.replaceFrame(try XCTUnwrap(context.makeImage()))
        let rendered = try render(view)
        let top = try XCTUnwrap(ScreenColor.sample(rendered, x: 20, y: 20))
        let bottom = try XCTUnwrap(ScreenColor.sample(rendered, x: 20, y: rendered.height - 20))
        XCTAssertGreaterThan(top.red, top.blue)
        XCTAssertGreaterThan(bottom.blue, bottom.red)
    }

    // MARK: P0-3 pointer-seeded hover

    func testHoverStartsFromThePointerAndLeavesIntoIt() throws {
        let seed = SelectorView.hoverSeed(at: CGPoint(x: 5, y: 6))
        XCTAssertEqual(seed, CGRect(x: 5, y: 6, width: 0, height: 0))
        XCTAssertNil(SelectorView.hoverSeed(at: nil))
        XCTAssertEqual(SelectorView.hoverStart(painted: nil, amount: 0, seed: seed), seed)
        let painted = CGRect(x: 10, y: 10, width: 80, height: 60)
        XCTAssertEqual(SelectorView.hoverStart(painted: painted, amount: 1, seed: seed), painted)
        XCTAssertEqual(SelectorView.hoverStart(painted: painted, amount: 0, seed: seed), seed)
        XCTAssertEqual(SelectorView.hoverStart(painted: CGRect(x: 1, y: 1, width: 1, height: 1), amount: 1, seed: seed), seed)

        let local = CGRect(x: 100, y: 80, width: 300, height: 220)
        let entering = try makeView(windowOnly: true, windows: [window(1, local)])
        let inside = CGPoint(x: local.midX, y: local.midY)
        WinShotMotion.policy = { true }
        entering.mouseMoved(with: try mouse(.mouseMoved, entering, inside))
        XCTAssertEqual(entering.hoverPresentation, CGRect(origin: inside, size: .zero),
                       "the first window hover grows out of the pointer")
        entering.releaseFrame()
        WinShotMotion.policy = { false }
        let leaving = try makeView(windowOnly: true, windows: [window(1, local)])
        leaving.mouseMoved(with: try mouse(.mouseMoved, leaving, inside))
        XCTAssertEqual(leaving.hoverPresentation, local)
        // Leaving every window keeps painting the highlight (it shrinks into the pointer).
        WinShotMotion.policy = { true }
        leaving.mouseExited(with: try mouse(.mouseMoved, leaving, CGPoint(x: 590, y: 390)))
        XCTAssertEqual(leaving.hoverPresentation, local)
        XCTAssertTrue(leaving.hoverWindowStyle, "the outgoing highlight keeps its rounded window shape")
        leaving.releaseFrame()
        WinShotMotion.policy = { false }
    }

    // MARK: P0-4 / P0-5 release rules

    func testMinConfirmDragAndControlXOR() throws {
        XCTAssertEqual(SelectorView.minConfirmDragPx, 8)
        XCTAssertTrue(SelectorView.shouldAutoConfirm(pixels: CGSize(width: 8, height: 8), adjust: false))
        XCTAssertFalse(SelectorView.shouldAutoConfirm(pixels: CGSize(width: 7, height: 40), adjust: false))
        XCTAssertFalse(SelectorView.shouldAutoConfirm(pixels: CGSize(width: 40, height: 7), adjust: false))
        XCTAssertFalse(SelectorView.shouldAutoConfirm(pixels: CGSize(width: 80, height: 80), adjust: true))
        XCTAssertFalse(SelectorView.shouldAdjustSelection(preference: false, control: false))
        XCTAssertTrue(SelectorView.shouldAdjustSelection(preference: false, control: true))
        XCTAssertTrue(SelectorView.shouldAdjustSelection(preference: true, control: false))
        XCTAssertFalse(SelectorView.shouldAdjustSelection(preference: true, control: true))

        var results: [Selection] = []
        let view = try makeView { results.append($0) }
        // 3.4 pt is 6.8 px at 2x: travelled, but too small to trust.
        try drag(view, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 103.4, y: 103.4))
        XCTAssertTrue(results.isEmpty, "an accidental 7 px drag must not fire a capture")
        let pending = try XCTUnwrap(view.selectedPixels)
        XCTAssertLessThan(pending.width, 8)
        // A real drag takes the shot on release.
        let big = try makeView { results.append($0) }
        try drag(big, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 160, y: 140))
        guard case .region(let region, _, _)? = results.last else { return XCTFail("expected a region, got \(results)") }
        XCTAssertEqual(region.pixels.size, CGSize(width: 120, height: 80))
    }

    func testAdjustBeforeCaptureIsFlippedByControlAtRelease() throws {
        var adjusting = SelectorPreferences.standard
        adjusting.adjustSelection = true
        var results: [Selection] = []
        let held = try makeView(preferences: adjusting) { results.append($0) }
        try drag(held, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 200, y: 180))
        XCTAssertTrue(results.isEmpty, "adjust-before-capture leaves the selection framed")
        XCTAssertNotNil(held.selectedPixels)
        let flipped = try makeView(preferences: adjusting) { results.append($0) }
        try drag(flipped, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 200, y: 180), flags: .control)
        guard case .region? = results.last else { return XCTFail("Control should flip adjust to capture, got \(results)") }
        results = []
        let normal = try makeView { results.append($0) }
        try drag(normal, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 200, y: 180), flags: .control)
        XCTAssertTrue(results.isEmpty, "Control flips capture to adjust when the setting is off")
    }

    func testRegionPlainClickOnAHoveredWindowCapturesTheWindow() throws {
        var results: [Selection] = []
        let local = CGRect(x: 100, y: 80, width: 300, height: 220)
        let view = try makeView(windows: [window(42, local)]) { results.append($0) }
        let inside = CGPoint(x: local.midX, y: local.midY)
        view.mouseMoved(with: try mouse(.mouseMoved, view, inside))
        view.mouseDown(with: try mouse(.leftMouseDown, view, inside))
        view.mouseUp(with: try mouse(.leftMouseUp, view, inside))
        guard case .window(let id)? = results.last else { return XCTFail("expected .window(42), got \(results)") }
        XCTAssertEqual(id, 42)
        // A click on empty desktop is not a window.
        results = []
        let empty = try makeView(windows: [window(42, local)]) { results.append($0) }
        let outside = CGPoint(x: 500, y: 350)
        empty.mouseMoved(with: try mouse(.mouseMoved, empty, outside))
        empty.mouseDown(with: try mouse(.leftMouseDown, empty, outside))
        empty.mouseUp(with: try mouse(.leftMouseUp, empty, outside))
        XCTAssertTrue(results.isEmpty)
    }

    // MARK: P0-7 / P0-8 cursor and Color

    func testCameraCursorIsARetinaSilhouetteAndColorLensHidesThePointer() throws {
        let one = try XCTUnwrap(SelectorCursors.cameraBitmap(scale: 1))
        let two = try XCTUnwrap(SelectorCursors.cameraBitmap(scale: 2))
        XCTAssertEqual(one.pixelsWide, 32)
        XCTAssertEqual(two.pixelsWide, 64)
        XCTAssertEqual(two.size, CGSize(width: 32, height: 32))
        func alpha(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat { rep.colorAt(x: x, y: y)?.alphaComponent ?? 0 }
        XCTAssertEqual(alpha(two, 0, 0), 0, "corners are transparent")
        XCTAssertGreaterThan(alpha(two, 32, 36), 0.99, "the body is solid")
        XCTAssertEqual(SelectorCursors.camera.hotSpot, CGPoint(x: 16, y: 16))
        XCTAssertGreaterThanOrEqual(SelectorCursors.camera.image.representations.count, 2)

        let windowView = try makeView(windowOnly: true)
        XCTAssertTrue(windowView.baseCursor === SelectorCursors.camera)
        XCTAssertTrue(try makeView().baseCursor === NSCursor.crosshair)
        let color = try makeView(color: true)
        XCTAssertTrue(color.baseCursor === NSCursor.crosshair, "zoom starts off, so the crosshair stays")
        try color.flagsChanged(with: flagsChanged(.option, code: 58, in: color))
        XCTAssertTrue(color.baseCursor === SelectorCursors.blank, "the centred lens replaces the pointer")
        try color.flagsChanged(with: flagsChanged([], code: 58, in: color))
        try color.flagsChanged(with: flagsChanged(.option, code: 58, in: color))
        XCTAssertTrue(color.baseCursor === NSCursor.crosshair, "a second Option tap turns it off again")
    }

    func testColorConfirmsOnMouseUpNotMouseDown() throws {
        var results: [Selection] = []
        let view = try makeView(color: true, gray: 0.5) { results.append($0) }
        let point = CGPoint(x: 200, y: 150)
        view.mouseMoved(with: try mouse(.mouseMoved, view, point))
        view.mouseDown(with: try mouse(.leftMouseDown, view, point))
        XCTAssertTrue(results.isEmpty, "mouseDown must not take the colour")
        view.mouseUp(with: try mouse(.leftMouseUp, view, point))
        guard case .color(let value)? = results.last else { return XCTFail("expected .color, got \(results)") }
        XCTAssertEqual(value.hex, "#808080")
        // Return confirms too, and Cmd+Shift+C confirms as CMYK.
        results = []
        let returned = try makeView(color: true) { results.append($0) }
        returned.mouseMoved(with: try mouse(.mouseMoved, returned, point))
        returned.keyDown(with: try key("\r", code: 36, in: returned))
        guard case .color? = results.last else { return XCTFail("Return should confirm") }
        results = []
        let cmyk = try makeView(color: true) { results.append($0) }
        cmyk.mouseMoved(with: try mouse(.mouseMoved, cmyk, point))
        cmyk.keyDown(with: try key("c", code: 8, flags: [.command, .shift], in: cmyk))
        guard case .color? = results.last else { return XCTFail("Cmd+Shift+C should confirm") }
    }

    func testColorPillSitsBesideTheLensAndFlipsAtTheEdges() {
        let client = CGSize(width: 600, height: 400)
        let middle = SelectorView.colorPillFrame(in: client, pointer: CGPoint(x: 200, y: 150))
        XCTAssertEqual(middle.size, CGSize(width: 119, height: 33))
        XCTAssertEqual(middle.minX, 200 + 60 + 17, accuracy: 0.001)
        XCTAssertEqual(middle.minY, 150 + 17, accuracy: 0.001)
        let right = SelectorView.colorPillFrame(in: client, pointer: CGPoint(x: 560, y: 380))
        XCTAssertLessThan(right.maxX, 560)
        XCTAssertLessThan(right.maxY, 380)
        XCTAssertTrue(CGRect(origin: .zero, size: client).contains(right))
    }

    // MARK: P1-7 All-in-One

    func testAllInOneShowsBothBarsFromOpenOnOneBaseline() throws {
        frame = CGRect(x: 0, y: 0, width: 1000, height: 500)
        let view = try makeView(allInOne: true)
        let bars = view.dockSurfaces
        XCTAssertEqual(bars.count, 2)
        XCTAssertTrue(bars.allSatisfy { !$0.isHidden && $0.alphaValue == 1 })
        XCTAssertEqual(bars[0].frame.minY, 18)
        XCTAssertEqual(bars[1].frame.minY, 18)
        XCTAssertEqual(bars[1].frame.minX - bars[0].frame.maxX, 12)
        XCTAssertEqual(bars[0].frame.height, bars[1].frame.height)
    }

    func testAllInOneConfirmCheckmarkCrossFadesWithThePendingSelection() throws {
        let view = try makeView(allInOne: true)
        let button = try XCTUnwrap(view.confirmButton)
        XCTAssertEqual(button.fallbackSymbol, "checkmark")
        XCTAssertEqual(SelectorView.confirmIdleAlpha, 0x60 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(button.alphaValue, SelectorView.confirmIdleAlpha, accuracy: 0.0001)
        XCTAssertFalse(button.isHidden)
        view.showProofSelection()
        XCTAssertEqual(button.alphaValue, 1, accuracy: 0.0001)
        XCTAssertEqual(WinShotMotion.quick, 140)
    }

    func testAllInOneChipSlidesOverTheSwapDuration() throws {
        XCTAssertEqual(WinShotMotion.swap, 220)
        let view = try makeView(allInOne: true)
        let chip = try XCTUnwrap(view.pickedModeChip)
        let bar = try XCTUnwrap(chip.superview)
        let timer = try XCTUnwrap(bar.subviews.compactMap { $0 as? ChromeButton }.first { $0.title == "Timer" })
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WinShotX/Capture/FrozenOverlay.swift"), encoding: .utf8)
        let slide = try XCTUnwrap(source.range(of: "dockMotion.run("))
        XCTAssertTrue(source[slide.lowerBound...].prefix(80).contains("WinShotMotion.swap"))
        timer.performClick(nil)
        XCTAssertEqual(chip.frame, timer.frame.insetBy(dx: 4, dy: 2))
    }

    func testAllInOneRatioBadgeAppearsAndExpandKeepsTheRatio() throws {
        let view = try makeView(allInOne: true)
        let ratio = try XCTUnwrap(view.ratioButton)
        let badge = try XCTUnwrap(view.ratioBadge)
        XCTAssertEqual(badge.alphaValue, 0)
        let menu = ratio.choiceMenu()
        let index = try XCTUnwrap(menu.items.firstIndex { $0.title == "16:9" })
        menu.performActionForItem(at: index)
        XCTAssertEqual(badge.stringValue, "16:9")
        XCTAssertEqual(badge.alphaValue, 1, accuracy: 0.001)
        XCTAssertNotEqual(ratio.face, .clear)
        let hud = try XCTUnwrap(view.selectionHUD)
        let expand = try XCTUnwrap(hud.subviews.compactMap { $0 as? ChromeButton }.first { $0.title == "Expand" })
        expand.performClick(nil)
        let pixels = try XCTUnwrap(view.selectedPixels)
        XCTAssertEqual(pixels.width / pixels.height, 16.0 / 9.0, accuracy: 0.02)
        XCTAssertEqual(pixels.width, 1200, accuracy: 1)
        // Freeform removes the badge again.
        menu.performActionForItem(at: 0)
        XCTAssertEqual(badge.alphaValue, 0, accuracy: 0.001)
    }

    func testAllInOneTypedSizeAppliesImmediately() throws {
        let view = try makeView(allInOne: true)
        view.showProofSelection()
        let hud = try XCTUnwrap(view.selectionHUD)
        let fields = hud.subviews.compactMap { $0 as? NSTextField }.filter { $0.isEditable }
        XCTAssertEqual(fields.count, 2)
        fields[0].integerValue = 300
        fields[1].integerValue = 200
        for field in fields { _ = NSApp.sendAction(try XCTUnwrap(field.action), to: field.target, from: field) }
        let pixels = try XCTUnwrap(view.selectedPixels)
        XCTAssertEqual(pixels.size, CGSize(width: 300, height: 200))
        XCTAssertNil(view.selectionPresentation, "typed sizes do not glide")
    }

    func testAllInOneRegionModeDoesNotHoverWindowsAndConfirmsAMarqueeOnRelease() throws {
        var results: [Selection] = []
        let local = CGRect(x: 100, y: 80, width: 300, height: 220)
        let view = try makeView(allInOne: true, windows: [window(7, local)]) { results.append($0) }
        view.mouseMoved(with: try mouse(.mouseMoved, view, CGPoint(x: local.midX, y: local.midY)))
        XCTAssertNil(view.hoverTarget, "Region mode is a plain marquee")
        // Switching to Window brings the hover back.
        let bar = try XCTUnwrap(view.dockSurfaces.first)
        let windowButton = try XCTUnwrap(bar.subviews.compactMap { $0 as? ChromeButton }.first { $0.title == "Window" })
        windowButton.performClick(nil)
        view.mouseMoved(with: try mouse(.mouseMoved, view, CGPoint(x: local.midX + 1, y: local.midY)))
        XCTAssertEqual(view.hoverTarget, local)
        // Back in Region, a drag confirms on release.
        let region = try XCTUnwrap(bar.subviews.compactMap { $0 as? ChromeButton }.first { $0.title == "Region" })
        region.performClick(nil)
        try drag(view, from: CGPoint(x: 450, y: 250), to: CGPoint(x: 520, y: 320))
        guard case .region(_, _, let mode)? = results.last else { return XCTFail("expected a region, got \(results)") }
        XCTAssertEqual(mode, .region)
    }

    func testAllInOneWindowModeCommitsAClickOrAMarqueeOnlyOnRelease() throws {
        var results: [Selection] = []
        let local = CGRect(x: 100, y: 100, width: 300, height: 240)
        let view = try makeView(allInOne: true, windows: [window(7, local)]) { results.append($0) }
        let mode = try XCTUnwrap(view.dockButtons.first { $0.title == "Window" })
        mode.performClick(nil)
        let start = CGPoint(x: 240, y: 210)
        view.mouseMoved(with: try mouse(.mouseMoved, view, start))
        view.mouseDown(with: try mouse(.leftMouseDown, view, start))
        XCTAssertTrue(results.isEmpty)
        view.mouseUp(with: try mouse(.leftMouseUp, view, start))
        guard case .window(7)? = results.popLast() else { return XCTFail("Expected a window click") }

        view.mouseDown(with: try mouse(.leftMouseDown, view, start))
        let end = CGPoint(x: 288, y: 249)
        view.mouseDragged(with: try mouse(.leftMouseDragged, view, end))
        XCTAssertTrue(results.isEmpty)
        view.mouseUp(with: try mouse(.leftMouseUp, view, end))
        guard case .region(_, _, .window?)? = results.last else { return XCTFail("Expected a marquee from Window mode") }
    }

    // MARK: P1-11 snapping, halo, flash

    func testLiveEdgeSnapPullsWithinSixPixelsOnly() throws {
        XCTAssertEqual(SelectorView.liveSnapReach, 6)
        XCTAssertEqual(SelectorView.snapCoordinate(604, to: [600]), 600)
        XCTAssertEqual(SelectorView.snapCoordinate(606, to: [600]), 600)
        XCTAssertEqual(SelectorView.snapCoordinate(607, to: [600]), 607)
        XCTAssertEqual(SelectorView.snapCoordinate(596, to: [600, 598]), 598)
        XCTAssertEqual(SelectorView.snapCoordinate(50, to: []), 50)

        var adjusting = SelectorPreferences.standard
        adjusting.adjustSelection = true
        let neighbour = CGRect(x: 300, y: 0, width: 200, height: 400)
        let view = try makeView(windows: [window(9, neighbour)], preferences: adjusting)
        // 2 pt short of the neighbour's left edge is 4 px: it lands exactly on it.
        try drag(view, from: CGPoint(x: 50, y: 50), to: CGPoint(x: 298, y: 200))
        XCTAssertEqual(try XCTUnwrap(view.selectedPixels).maxX, 600)
        let free = try makeView(windows: [window(9, neighbour)], preferences: adjusting)
        try drag(free, from: CGPoint(x: 50, y: 50), to: CGPoint(x: 290, y: 200))
        XCTAssertEqual(try XCTUnwrap(free.selectedPixels).maxX, 580)
    }

    func testPadEdgesFlashesWhenAlreadyFlushWithTheDisplay() throws {
        var adjusting = SelectorPreferences.standard
        adjusting.adjustSelection = true
        let view = try makeView(preferences: adjusting)
        try drag(view, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 600, y: 400))
        let pad = try XCTUnwrap(allSubviews(view).compactMap { $0 as? ChromeButton }.first { $0.title == "Pad edges" })
        pad.performClick(nil)
        XCTAssertEqual(view.message, "The selection already reaches the edge of the screen.")
    }

    private func allSubviews(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(allSubviews) }

    func testFlashMessageDodgesBarsInsteadOfParkingAtFixedHeight() {
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)
        let size = CGSize(width: 200, height: 30)
        XCTAssertEqual(SelectorView.messageOrigin(size: size, in: bounds, avoiding: []),
                       CGPoint(x: 200, y: 400 * 0.78))
        let bar = CGRect(x: 180, y: 300, width: 240, height: 42)
        let lifted = SelectorView.messageOrigin(size: size, in: bounds, avoiding: [bar])
        XCTAssertLessThan(lifted.y + size.height, bar.minY)
        XCTAssertFalse(CGRect(origin: lifted, size: size).intersects(bar))
    }

    func testGrabbedHandleKeepsItsHaloAndHandlesStayVisibleWhileResizing() throws {
        var adjusting = SelectorPreferences.standard
        adjusting.adjustSelection = true
        adjusting.showCrosshair = false
        adjusting.showMagnifier = false
        let view = try makeView(preferences: adjusting)
        view.showProofSelection()
        let rect = CGRect(x: 130, y: 120, width: 340, height: 220)
        let corner = CGPoint(x: rect.minX, y: rect.minY)
        view.mouseMoved(with: try mouse(.mouseMoved, view, corner))
        view.mouseDown(with: try mouse(.leftMouseDown, view, corner))
        view.mouseDragged(with: try mouse(.leftMouseDragged, view, CGPoint(x: corner.x - 20, y: corner.y - 20)))
        let image = try render(view)
        // Halo: the dot's neighbourhood is tinted accent-blue rather than plain dimmed grey.
        let sample = try XCTUnwrap(ScreenColor.sample(image, x: Int((corner.x - 20 - 7) * 2), y: Int((corner.y - 20) * 2)))
        XCTAssertGreaterThan(Int(sample.blue), Int(sample.red) + 8)
        view.mouseUp(with: try mouse(.leftMouseUp, view, CGPoint(x: corner.x - 20, y: corner.y - 20)))
    }

    // MARK: P2 hints, aim aids, nudge, edge arming

    func testHintCopyAndPendingHint() throws {
        XCTAssertTrue(SelectorView.windowHint.contains("Hold D for the full display"))
        for part in ["Shift+Click", "Space", "Option", "C copies"] {
            XCTAssertTrue(SelectorView.areaHint.contains(part), part)
        }
        XCTAssertEqual(SelectorView.pendingHint, "Arrows nudge, [ and ] resize, A lines it up with what's on screen, Return captures.")
        var adjusting = SelectorPreferences.standard
        adjusting.adjustSelection = true
        let view = try makeView(preferences: adjusting)
        XCTAssertEqual(view.hintText, SelectorView.areaHint)
        view.showProofSelection()
        XCTAssertEqual(view.hintText, SelectorView.pendingHint)
        XCTAssertEqual(view.instructionAmount, 1, "a framed selection brings the pending hint up")
        XCTAssertEqual(try makeView(windowOnly: true).hintText, SelectorView.windowHint)
        XCTAssertEqual([WinShotMotion.enter, WinShotMotion.quick], [280, 140])
    }

    func testCrosshairAndLoupeAreHiddenInWindowModeAndWhileAdjusting() throws {
        XCTAssertTrue(try makeView().aimAidsVisible)
        XCTAssertFalse(try makeView(windowOnly: true).aimAidsVisible)
        let adjusting = try makeView()
        adjusting.showProofSelection()
        XCTAssertFalse(adjusting.aimAidsVisible, "a framed selection hides the aim aids")
        let marquee = try makeView()
        marquee.mouseMoved(with: try mouse(.mouseMoved, marquee, CGPoint(x: 100, y: 100)))
        marquee.mouseDown(with: try mouse(.leftMouseDown, marquee, CGPoint(x: 100, y: 100)))
        marquee.mouseDragged(with: try mouse(.leftMouseDragged, marquee, CGPoint(x: 150, y: 140)))
        XCTAssertTrue(marquee.aimAidsVisible, "a marquee in flight keeps them")
    }

    func testBracketNudgeIsImmediateAndLeavesThePointerAlone() throws {
        var adjusting = SelectorPreferences.standard
        adjusting.adjustSelection = true
        let view = try makeView(preferences: adjusting)
        view.showProofSelection()
        let before = try XCTUnwrap(view.selectedPixels)
        let pointer = view.pointerLocation
        view.keyDown(with: try key("]", code: 30, in: view))
        let after = try XCTUnwrap(view.selectedPixels)
        XCTAssertGreaterThan(after.width, before.width)
        XCTAssertNil(view.selectionPresentation, "[ and ] apply without a glide")
        view.keyDown(with: try key("\u{F702}", code: 123, in: view))
        XCTAssertEqual(view.pointerLocation, pointer, "arrows move the selection, not the pointer")
    }

    func testEdgePressArmsMoveAndSnapsOnlyWhenNotTravelled() throws {
        var adjusting = SelectorPreferences.standard
        adjusting.adjustSelection = true
        let view = try makeView(preferences: adjusting)
        view.showProofSelection()
        let rect = CGRect(x: 130, y: 120, width: 340, height: 220)
        let onEdge = CGPoint(x: rect.minX + 1, y: rect.midY + 30)
        view.mouseMoved(with: try mouse(.mouseMoved, view, onEdge))
        let before = try XCTUnwrap(view.selectedPixels)
        view.mouseDown(with: try mouse(.leftMouseDown, view, onEdge))
        view.mouseDragged(with: try mouse(.leftMouseDragged, view, CGPoint(x: onEdge.x + 40, y: onEdge.y + 10)))
        view.mouseUp(with: try mouse(.leftMouseUp, view, CGPoint(x: onEdge.x + 40, y: onEdge.y + 10)))
        let moved = try XCTUnwrap(view.selectedPixels)
        XCTAssertEqual(moved.size, before.size, "dragging from an edge moves the selection")
        XCTAssertEqual(moved.minX - before.minX, 80, accuracy: 2)
    }

    // MARK: Live screen

    func testUnfrozenScreenRendersTransparentlyAndSamplesOnDemand() throws {
        var preferences = SelectorPreferences.standard
        XCTAssertFalse(SelectorView.usesLiveBackdrop(color: false, preferences: preferences, canSample: true))
        preferences.freezeScreen = false
        XCTAssertTrue(SelectorView.usesLiveBackdrop(color: false, preferences: preferences, canSample: true))
        XCTAssertFalse(SelectorView.usesLiveBackdrop(color: false, preferences: preferences, canSample: false))
        XCTAssertFalse(SelectorView.usesLiveBackdrop(color: true, preferences: preferences, canSample: true))

        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try desktop())
        func lit(live: Bool) throws -> Int {
            let view = SelectorView(frame: frame, display: display, color: false, measure: false, windows: [],
                                    windowOnly: false, preferences: preferences, liveBackdrop: live,
                                    sampler: live ? { _ in try self.desktop() } : nil) { _ in }
            let host = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            host.contentView = view
            defer { view.releaseFrame(); host.dismissSurface() }
            view.showProofSelection()
            let data = try VisualProof.bitmap(view)
            let image = try XCTUnwrap(NSBitmapImageRep(data: data)?.cgImage)
            return try alpha(of: image, x: 600, y: 400)
        }
        XCTAssertEqual(try lit(live: false), 255)
        XCTAssertEqual(try lit(live: true), 0, "the framed area shows the live desktop through the panel")
    }

    // MARK: Proofs

    private func proofFolder() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["WINSHOT_PROOF_DIR"] else {
            throw XCTSkip("Set WINSHOT_PROOF_DIR to render the Wave A proof images.")
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A believable desktop: wallpaper gradient, a menu bar, and macOS-style rounded windows.
    /// `windows` are in top-left view points, drawn back to front.
    private func proofDesktop(size: CGSize, windows: [(CGRect, CGColor)], scale: CGFloat = 2) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(Int(size.width * scale), Int(size.height * scale)))
        context.scaleBy(x: scale, y: scale)
        let colors = [CGColor(red: 0.16, green: 0.2, blue: 0.42, alpha: 1), CGColor(red: 0.55, green: 0.32, blue: 0.58, alpha: 1)]
        let gradient = try XCTUnwrap(CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray,
                                                locations: [0, 1]))
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
        for (top, fill) in windows {
            let rect = CGRect(x: top.minX, y: size.height - top.maxY, width: top.width, height: top.height)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil))
            context.setFillColor(fill)
            context.fillPath()
            context.setFillColor(CGColor(gray: 0, alpha: 0.12))
            context.fill(CGRect(x: rect.minX, y: rect.maxY - 36, width: rect.width, height: 1))
        }
        context.setFillColor(CGColor(gray: 0.1, alpha: 0.6))
        context.fill(CGRect(x: 0, y: size.height - 24, width: size.width, height: 24))
        return try XCTUnwrap(context.makeImage())
    }

    private func proofWindows(_ size: CGSize) -> [(CGRect, CGColor)] {
        [(CGRect(x: size.width - 520, y: size.height * 0.4, width: 400, height: size.height * 0.6),
          CGColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1)),
         (CGRect(x: 120, y: 120, width: size.width - 520, height: size.height * 0.62),
          CGColor(gray: 0.96, alpha: 1))]
    }

    private func proofView(_ size: CGSize, windowOnly: Bool = false, allInOne: Bool = false, color: Bool = false,
                           windows: [CaptureWindow] = [], preferences: SelectorPreferences = .standard,
                           desktopWindows: [(CGRect, CGColor)]? = nil) throws -> SelectorView {
        let screen = try XCTUnwrap(NSScreen.main)
        let image = try proofDesktop(size: size, windows: desktopWindows ?? proofWindows(size))
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: image)
        let view = SelectorView(frame: CGRect(origin: .zero, size: size), display: display, color: color, measure: false,
                                windows: windows, windowOnly: windowOnly, allInOne: allInOne, preferences: preferences) { _ in }
        let host = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = view
        hosts.append(host)
        views.append(view)
        return view
    }

    func testRenderOptionWWindowHoverProof() throws {
        let folder = try proofFolder()
        let screen = try XCTUnwrap(NSScreen.main)
        let size = screen.frame.size
        // A tall window that runs all the way to the bottom of the display: nothing may be shaved off it.
        let local = CGRect(x: 120, y: 90, width: size.width - 520, height: size.height - 90)
        let backdrop = (CGRect(x: size.width - 520, y: size.height * 0.4, width: 400, height: size.height * 0.6),
                        CGColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1))
        let window = self.window(5, local)
        let view = try proofView(size, windowOnly: true, windows: [window],
                                 desktopWindows: [backdrop, (local, CGColor(gray: 0.96, alpha: 1))])
        view.showProofWindow(window)
        XCTAssertFalse(view.aimAidsVisible)
        try VisualProof.bitmap(view).write(to: folder.appendingPathComponent("OptionW-WindowHover.png"), options: .atomic)
        XCTAssertEqual(view.hoverTarget, local)
        XCTAssertEqual(view.hoverTarget?.maxY, size.height, "the highlight reaches the very bottom of the display")
    }

    func testRenderAllInOneProofs() throws {
        let folder = try proofFolder()
        let size = CGSize(width: 1280, height: 800)
        let idle = try proofView(size, allInOne: true)
        try VisualProof.bitmap(idle).write(to: folder.appendingPathComponent("AllInOne-Idle.png"), options: .atomic)
        let view = try proofView(size, allInOne: true)
        let ratio = try XCTUnwrap(view.ratioButton)
        let menu = ratio.choiceMenu()
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "16:9" }))
        view.showProofSelection()
        try VisualProof.bitmap(view).write(to: folder.appendingPathComponent("AllInOne-Open.png"), options: .atomic)
        let bars = view.dockSurfaces
        XCTAssertEqual(bars.map(\.frame.minY), [18, 18])
    }

    func testRenderColorPickerProofs() throws {
        let folder = try proofFolder()
        let size = CGSize(width: 900, height: 560)
        func render(zoom: Bool, name: String) throws {
            let view = try proofView(size, color: true)
            if zoom { try view.flagsChanged(with: flagsChanged(.option, code: 58, in: view)) }
            view.mouseMoved(with: try mouse(.mouseMoved, view, CGPoint(x: 330, y: 250)))
            try VisualProof.bitmap(view).write(to: folder.appendingPathComponent(name), options: .atomic)
        }
        try render(zoom: false, name: "ColorPicker-Swatch.png")
        try render(zoom: true, name: "ColorPicker-Zoom.png")
        // One sheet with both states side by side.
        let swatch = try XCTUnwrap(NSImage(contentsOf: folder.appendingPathComponent("ColorPicker-Swatch.png")))
        let zoom = try XCTUnwrap(NSImage(contentsOf: folder.appendingPathComponent("ColorPicker-Zoom.png")))
        let sheet = NSImage(size: CGSize(width: size.width * 2 + 12, height: size.height))
        sheet.lockFocus()
        NSColor(white: 0.08, alpha: 1).setFill()
        CGRect(origin: .zero, size: sheet.size).fill()
        swatch.draw(in: CGRect(origin: .zero, size: size))
        zoom.draw(in: CGRect(x: size.width + 12, y: 0, width: size.width, height: size.height))
        sheet.unlockFocus()
        let tiff = try XCTUnwrap(sheet.tiffRepresentation)
        let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent("ColorPicker-SwatchAndZoom.png"), options: .atomic)
    }
}
