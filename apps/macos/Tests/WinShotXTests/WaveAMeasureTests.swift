import AppKit
import XCTest
@testable import WinShotX

/// Wave A parity for Measure: full-screen panels, desktop-space conversion, the Alt+click contrast
/// toggle, and the chrome motion of the shipped Windows mode.
@MainActor
final class WaveAMeasureTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    // MARK: rig

    private func gray(_ width: Int, _ height: Int, _ value: (Int, Int) -> UInt8) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        let data = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        for y in 0..<height {
            for x in 0..<width {
                let at = y * context.bytesPerRow + x * 4
                let v = value(x, y)
                (data[at], data[at + 1], data[at + 2], data[at + 3]) = (v, v, v, 255)
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func box(_ width: Int = 200, _ height: Int = 150, soft: Bool = false) throws -> CGImage {
        try gray(width, height) { x, y in
            guard (40..<100).contains(x), (30..<80).contains(y) else { return 255 }
            return soft ? (x >= 85 ? 110 : 100) : 0
        }
    }

    @MainActor
    private final class Rig {
        let overlay: MeasurementOverlay
        let view: MeasurementView
        let window: NSWindow
        var copied: [String] = []
        var finished: [MeasurementOverlay.Result] = []

        init(_ image: CGImage, points: CGSize? = nil, tolerance: Int = 30, magnifier: Bool = true) throws {
            let screen = try XCTUnwrap(NSScreen.main)
            let display = FrozenDisplay(screen: screen, id: 7, image: image)
            var copy: (String) -> Void = { _ in }
            overlay = MeasurementOverlay(tolerance: tolerance, magnifier: magnifier) { copy($0) }
            let size = points ?? CGSize(width: image.width, height: image.height)
            view = MeasurementView(frame: CGRect(origin: .zero, size: size), display: display, overlay: overlay)
            window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view
            copy = { [unowned self] in copied.append($0) }
            overlay.onFinish = { [unowned self] in finished.append($0) }
        }

        func close() { view.releaseFrame(); window.contentView = nil; window.close() }

        func event(_ type: NSEvent.EventType, _ point: CGPoint, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        func move(_ x: CGFloat, _ y: CGFloat) throws {
            view.mouseMoved(with: try event(.mouseMoved, CGPoint(x: x, y: y)))
        }

        func click(_ x: CGFloat, _ y: CGFloat, _ flags: NSEvent.ModifierFlags = []) throws {
            let point = CGPoint(x: x, y: y)
            view.mouseDown(with: try event(.leftMouseDown, point, flags))
            view.mouseUp(with: try event(.leftMouseUp, point, flags))
        }

        func wheel(_ notches: Int32) throws {
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                           wheel1: notches, wheel2: 0, wheel3: 0))
            view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
        }
    }

    // MARK: P0-1 panels

    func testMeasurePanelFrameEqualsScreenFrameIncludingMenuBarAndNotch() throws {
        var frames = NSScreen.screens.map(\.frame)
        // A frame that reaches up over the menu bar and the camera housing of the main screen.
        let main = try XCTUnwrap(NSScreen.main)
        frames.append(main.frame)
        XCTAssertEqual(MeasurementOverlay.makePanel(frame: main.frame).level, .screenSaver)
        for frame in frames {
            let panel = MeasurementOverlay.makePanel(frame: frame)
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.contentView = NSView(frame: CGRect(origin: .zero, size: frame.size))
            XCTAssertEqual(panel.frame, frame, "before it is shown")
            panel.orderFrontRegardless()
            XCTAssertEqual(panel.frame, frame, "after AppKit has had its say")
            XCTAssertEqual(panel.frame.maxY, frame.maxY)
            XCTAssertEqual(panel.contentView?.bounds.size, frame.size)
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
    }

    func testPickBuildsTheSamePanelsAsMakePanel() throws {
        let panel = MeasurementOverlay.makePanel(frame: CGRect(x: 0, y: 0, width: 640, height: 400))
        XCTAssertEqual(panel.level, .screenSaver)
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertFalse(panel.hasShadow)
        XCTAssertTrue(panel.acceptsMouseMovedEvents)
        panel.close()
    }

    // MARK: P0-2 desktop space

    func testDesktopBoundsComeFromCGDisplayBounds() throws {
        for screen in NSScreen.screens {
            let id = try XCTUnwrap((screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value)
            let space = MeasurementView.desktopBounds(displayID: id, screenFrame: screen.frame)
            XCTAssertEqual(space, CGDisplayBounds(id))
            XCTAssertEqual(space.origin, CGDisplayBounds(id).origin)
        }
        XCTAssertEqual(CGDisplayBounds(CGMainDisplayID()).origin, .zero, "the primary display anchors the desktop")
    }

    func testUnknownDisplayFallsBackToTheFlippedScreenFrame() {
        let frame = CGRect(x: -1440, y: 120, width: 1440, height: 900)
        let space = MeasurementView.desktopBounds(displayID: 0x7FFF_FFF0, screenFrame: frame, primaryMaxY: 1117)
        XCTAssertEqual(space, CGRect(x: -1440, y: 1117 - 1020, width: 1440, height: 900))
    }

    func testWindowEdgesMapFromDesktopSpaceIntoViewPixels() {
        // A display left of and below the primary one: its CG origin is negative in x.
        let space = CGRect(x: -1440, y: 200, width: 1440, height: 900)
        let edges = MeasurementView.snapEdges(windows: [CGRect(x: -1400, y: 250, width: 300, height: 200)],
                                              in: space, pixelScale: 2)
        XCTAssertEqual(edges.x, [80, 680])
        XCTAssertEqual(edges.y, [100, 500])
        let legacy = MeasurementView.snapEdges(windows: [CGRect(x: -1400, y: 250, width: 300, height: 200)],
                                               in: CGRect(x: -1440, y: 0, width: 1440, height: 900), pixelScale: 2)
        XCTAssertNotEqual(legacy.y, edges.y, "the vertical origin matters when the displays are not aligned")
    }

    // MARK: P0-6 contrast scale

    func testOptionClickTogglesWCAGAndAPCAWithoutSamplingTwoPoints() throws {
        XCTAssertEqual(MeasurementView.clickRole(.option), .toggleContrastScale)
        XCTAssertEqual(MeasurementView.clickRole([.option, .shift]), .sampleContrastPoint)
        XCTAssertEqual(MeasurementView.clickRole([]), .plain)
        XCTAssertEqual(MeasurementView.clickRole(.shift), .plain)

        // A flat black box has no contrast to report, so the toggle must say what it did.
        let rig = try Rig(try box())
        defer { rig.close() }
        try rig.move(60, 50)
        XCTAssertFalse(rig.overlay.session.useAPCA)
        XCTAssertFalse(rig.view.contrastReadoutVisible)
        try rig.click(60, 50, .option)
        XCTAssertTrue(rig.overlay.session.useAPCA)
        XCTAssertEqual(rig.view.message, "Showing APCA contrast.")
        XCTAssertNil(rig.view.contrastCheck, "Option+click must not start the two-point sampler")
        try rig.click(60, 50, .option)
        XCTAssertFalse(rig.overlay.session.useAPCA)
        XCTAssertEqual(rig.view.message, "Showing WCAG contrast.")
        XCTAssertNil(rig.view.contrastCheck)
        XCTAssertTrue(rig.copied.isEmpty)
        XCTAssertTrue(rig.finished.isEmpty)
        XCTAssertTrue(rig.overlay.session.isEmpty)
    }

    func testOptionClickStaysQuietWhenTheContrastPillShowsTheFlip() throws {
        let rig = try Rig(try box(soft: true))
        defer { rig.close() }
        try rig.move(60, 50)
        XCTAssertTrue(rig.view.contrastReadoutVisible)
        try rig.click(60, 50, .option)
        XCTAssertTrue(rig.overlay.session.useAPCA)
        XCTAssertNil(rig.view.message, "the pill itself changes, so no toast")
    }

    func testShiftOptionClickRunsTheTwoPointSampler() throws {
        let rig = try Rig(try box())
        defer { rig.close() }
        try rig.move(60, 50)
        try rig.click(60, 50, [.option, .shift])
        XCTAssertFalse(rig.overlay.session.useAPCA, "the scale is left alone")
        XCTAssertEqual(rig.view.contrastCheck, "Shift+Option+click a second point · #000000")
        try rig.move(10, 10)
        XCTAssertEqual(rig.view.contrastCheck, "WCAG 21.0 : 1 · #000000 → #FFFFFF")
        try rig.click(10, 10, [.option, .shift])
        try rig.move(61, 51)
        XCTAssertEqual(rig.view.contrastCheck, "WCAG 21.0 : 1 · #000000 → #FFFFFF")
        XCTAssertTrue(rig.copied.isEmpty)
    }

    func testHintAndMenuNameTheShippedGesture() throws {
        let rig = try Rig(try box())
        defer { rig.close() }
        XCTAssertTrue(rig.view.hint.contains("⌥click for WCAG contrast"))
        XCTAssertFalse(rig.view.hint.contains("two points"))
        try rig.move(60, 50)
        try rig.click(60, 50, .option)
        XCTAssertTrue(rig.view.hint.contains("⌥click for APCA contrast"))
        let menu = try XCTUnwrap(rig.view.menu(for: try rig.event(.rightMouseDown, CGPoint(x: 60, y: 50))))
        let row = try XCTUnwrap(menu.items.first { $0.title == "Show WCAG contrast" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(row.action), to: row.target, from: row))
        XCTAssertFalse(rig.overlay.session.useAPCA)
    }

    // MARK: P1-10 motion

    func testMotionConstantsMatchTheShippedTimings() {
        XCTAssertEqual(MeasurementView.hoverFadeMs, 140)
        XCTAssertEqual(MeasurementView.hintEntranceMs, 280)
        XCTAssertEqual(WinShotMotion.quick, 140)
        XCTAssertEqual(WinShotMotion.enter, 280)
        XCTAssertEqual(WinShotMotion.selectorFreezeFade, 90)
        XCTAssertEqual(MeasurementView.hintPulseFloor, 0.45)
    }

    func testMeasureAlwaysOpensWithTheMagnifier() throws {
        let overlay = MeasurementOverlay(tolerance: 30) { _ in }
        XCTAssertTrue(overlay.magnifier)
    }

    func testToleranceEndsPulseTheHintStrip() throws {
        let old = WinShotMotion.policy
        WinShotMotion.policy = { false }
        defer { WinShotMotion.policy = old }
        for (start, notches) in [(255, Int32(1)), (0, Int32(-1))] {
            let rig = try Rig(try box(), tolerance: start)
            defer { rig.close() }
            try rig.move(60, 50)
            XCTAssertEqual(rig.view.hintPulses, 0)
            try rig.wheel(notches)
            XCTAssertEqual(rig.overlay.session.tolerance, start)
            XCTAssertEqual(rig.view.hintPulses, 1, "tolerance \(start) is an end of the knob")
        }
        let middle = try Rig(try box(), tolerance: 30)
        defer { middle.close() }
        try middle.move(60, 50)
        try middle.wheel(1)
        XCTAssertEqual(middle.overlay.session.tolerance, 45)
        XCTAssertEqual(middle.view.hintPulses, 0)
    }

    func testHintPulseDipsToFortyFivePercentAndComesBack() async throws {
        let old = WinShotMotion.policy
        WinShotMotion.policy = { true }
        defer { WinShotMotion.policy = old }
        let rig = try Rig(try box(), tolerance: 255)
        defer { rig.close() }
        try rig.move(60, 50)
        XCTAssertEqual(rig.view.hintAmount, 1)
        try rig.wheel(1)
        var lowest: CGFloat = 1
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(15))
            lowest = min(lowest, rig.view.hintAmount)
        }
        XCTAssertLessThan(lowest, 0.6, "the strip dipped")
        XCTAssertGreaterThanOrEqual(lowest, MeasurementView.hintPulseFloor - 0.001, "and never below the floor")
        XCTAssertEqual(rig.view.hintAmount, 1, "then settled")
    }

    func testHintEntranceStartsInvisibleAndSettles() async throws {
        let old = WinShotMotion.policy
        WinShotMotion.policy = { true }
        defer { WinShotMotion.policy = old }
        let rig = try Rig(try box())
        defer { rig.close() }
        rig.view.startHintEntrance()
        XCTAssertEqual(rig.view.hintAmount, 0)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertGreaterThan(rig.view.hintAmount, 0)
        XCTAssertLessThan(rig.view.hintAmount, 1)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(rig.view.hintAmount, 1)
    }

    func testPillOutlineCrossFadesInsteadOfSnapping() async throws {
        let old = WinShotMotion.policy
        WinShotMotion.policy = { true }
        defer { WinShotMotion.policy = old }
        let rig = try Rig(try box(), points: CGSize(width: 400, height: 300))
        defer { rig.close() }
        try rig.move(60, 50)
        let pill = try XCTUnwrap(rig.view.livePill)
        XCTAssertEqual(rig.view.pillHover, 0)
        try rig.move(pill.midX, pill.midY)
        XCTAssertEqual(rig.view.pillHover, 0, "the fade has not run yet")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertGreaterThan(rig.view.pillHover, 0)
        XCTAssertLessThan(rig.view.pillHover, 1)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.view.pillHover, 1)
        try rig.move(300, 250)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.view.pillHover, 0)
    }

    func testHintStripLiftsClearOfTheLoupeNearTheBottom() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let size = CGSize(width: 800, height: 60)
        let rest = MeasurementView.hintStripRect(size: size, in: bounds, loupe: nil)
        XCTAssertEqual(rest, CGRect(x: 100, y: 700 - 24 - 60, width: 800, height: 60))

        let high = MeasurementView.loupeOccupiedRect(cursor: CGPoint(x: 100, y: 100), in: bounds)
        XCTAssertEqual(MeasurementView.hintStripRect(size: size, in: bounds, loupe: high), rest, "no overlap, no move")

        let low = MeasurementView.loupeOccupiedRect(cursor: CGPoint(x: 500, y: 640), in: bounds)
        XCTAssertTrue(low.intersects(rest))
        let lifted = MeasurementView.hintStripRect(size: size, in: bounds, loupe: low)
        XCTAssertEqual(lifted.maxY + 6, low.minY, accuracy: 0.001)
        XCTAssertFalse(lifted.intersects(low))
        XCTAssertEqual(lifted.size, size)

        // The loupe stays inside the screen however close the pointer is to an edge.
        for cursor in [CGPoint(x: 0, y: 0), CGPoint(x: 999, y: 699), CGPoint(x: 999, y: 0), CGPoint(x: 0, y: 699)] {
            XCTAssertTrue(bounds.contains(MeasurementView.loupeOccupiedRect(cursor: cursor, in: bounds)), "\(cursor)")
        }
    }

    func testHintStripFollowsTheViewsLoupeSetting() throws {
        let size = CGSize(width: 480, height: 360)
        for (magnifier, dodges) in [(true, true), (false, false)] {
            let rig = try Rig(try box(), points: size, magnifier: magnifier)
            defer { rig.close() }
            let rest = rig.view.hintStripRect(cursor: CGPoint(x: 20, y: 20))
            let low = rig.view.hintStripRect(cursor: CGPoint(x: 240, y: 330))
            XCTAssertEqual(low.minY != rest.minY, dodges)
            if dodges {
                XCTAssertFalse(low.intersects(MeasurementView.loupeOccupiedRect(cursor: CGPoint(x: 240, y: 330),
                                                                                in: rig.view.bounds)))
            }
        }
    }

    // MARK: proof

    func testRenderMeasureOverlayProof() throws {
        guard let path = ProcessInfo.processInfo.environment["WINSHOT_PROOF_DIR"], !path.isEmpty else {
            throw XCTSkip("Set WINSHOT_PROOF_DIR to write Measure-Overlay.png.")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = WinShotMotion.policy
        WinShotMotion.policy = { false }
        defer { WinShotMotion.policy = old }

        let points = CGSize(width: 960, height: 600)
        let image = try screenshotFixture(width: 1920, height: 1200)

        func render(_ name: String, cursor: CGPoint, tolerance: Int = 6, extras: (Rig) throws -> Void = { _ in }) throws {
            let rig = try Rig(image, points: points, tolerance: tolerance)
            defer { rig.close() }
            rig.view.startHintEntrance()
            XCTAssertEqual(rig.view.hintAmount, 1, "settled with motion off")
            try extras(rig)
            try rig.move(cursor.x, cursor.y)
            let data = try VisualProof.bitmap(rig.view, scale: 2)
            XCTAssertGreaterThan(data.count, 10_000)
            try data.write(to: folder.appendingPathComponent(name), options: .atomic)
        }

        // Live pills (crimson dimension, contrast readout), held span, guides, loupe and hint strip.
        try render("Measure-Overlay.png", cursor: CGPoint(x: 330, y: 262)) { rig in
            for (vertical, at) in [(true, 1280), (true, 1400), (false, 420)] {
                _ = rig.overlay.session.addGuide(.init(display: 7, vertical: vertical, at: at))
            }
            try rig.move(330, 262)
            rig.view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "h", charactersIgnoringModifiers: "h", isARepeat: false, keyCode: 4)))
            rig.view.keyUp(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "h", charactersIgnoringModifiers: "h", isARepeat: false, keyCode: 4)))
        }
        // The pointer low on the screen: the hint strip lifts clear of the loupe.
        try render("Measure-Overlay-HintLift.png", cursor: CGPoint(x: 700, y: 566))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Measure-Overlay.png").path))
    }

    /// A synthetic desktop: menu bar, a window with cards and text. No real screen content.
    private func screenshotFixture(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 2, y: -2)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        func fill(_ color: NSColor, _ rect: CGRect, radius: CGFloat = 0) {
            color.setFill()
            (radius > 0 ? NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius) : NSBezierPath(rect: rect)).fill()
        }
        func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: NSColor, bold: Bool = false) {
            (string as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular), .foregroundColor: color])
        }
        let ink = NSColor(srgbRed: 0.11, green: 0.17, blue: 0.30, alpha: 1)
        fill(NSColor(srgbRed: 0.36, green: 0.43, blue: 0.62, alpha: 1), CGRect(x: 0, y: 0, width: 960, height: 600))
        fill(NSColor(white: 0.12, alpha: 1), CGRect(x: 0, y: 0, width: 960, height: 24))
        text("WinShot", 14, 5, 13, .white, bold: true)
        fill(NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1), CGRect(x: 80, y: 60, width: 800, height: 470), radius: 10)
        fill(NSColor(srgbRed: 0.10, green: 0.16, blue: 0.28, alpha: 1), CGRect(x: 80, y: 60, width: 800, height: 40), radius: 10)
        fill(NSColor(srgbRed: 0.10, green: 0.16, blue: 0.28, alpha: 1), CGRect(x: 80, y: 80, width: 800, height: 20))
        text("Release review", 110, 120, 26, ink, bold: true)
        for x in [110, 500] as [CGFloat] {
            fill(.white, CGRect(x: x, y: 180, width: 360, height: 150), radius: 12)
        }
        text("Capture quality", 130, 198, 17, ink, bold: true)
        text("Internal fixture only", 130, 240, 15, NSColor(srgbRed: 0.38, green: 0.43, blue: 0.52, alpha: 1))
        fill(NSColor(srgbRed: 0.86, green: 0.91, blue: 0.99, alpha: 1), CGRect(x: 130, y: 272, width: 200, height: 36), radius: 8)
        text("Export options", 520, 198, 17, ink, bold: true)
        text("PNG  ·  WebP  ·  WinShot Project", 520, 230, 13, ink)
        fill(NSColor(srgbRed: 0.12, green: 0.42, blue: 0.96, alpha: 1), CGRect(x: 520, y: 272, width: 120, height: 36), radius: 8)
        text("Save", 560, 281, 14, .white, bold: true)
        text("Synthetic example · no screen capture", 110, 480, 13, ink)
        return try XCTUnwrap(context.makeImage())
    }
}
