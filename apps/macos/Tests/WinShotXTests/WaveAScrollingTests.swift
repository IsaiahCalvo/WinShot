import AppKit
import XCTest
@testable import WinShotX

/// Wave A parity for the scrolling-capture chrome (ScrollCaptureChrome.cs, ScrollingCaptureService.cs).
@MainActor
final class WaveAScrollingTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    override func tearDown() async throws { WinShotMotion.policy = nil }

    // MARK: Fixtures

    private func page(width: Int = 200, height: Int = 600) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        context.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for row in 0..<(height / 14) {
            let shade = 0.15 + 0.5 * Double((row * 37) % 11) / 11
            context.setFillColor(CGColor(srgbRed: shade, green: shade + 0.05, blue: 0.4, alpha: 1))
            let length = 40 + (row * 53) % (width - 70)
            context.fill(CGRect(x: 14, y: row * 14 + 3, width: length, height: 7))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func flat(_ red: CGFloat, size: Int = 64) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(size, size))
        context.setFillColor(CGColor(srgbRed: red, green: 0.3, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return try XCTUnwrap(context.makeImage())
    }

    private func region() throws -> CGRect {
        let screen = try XCTUnwrap(NSScreen.main)
        return CGRect(x: screen.frame.midX - 120, y: screen.frame.midY - 90, width: 240, height: 180)
    }

    private func capture(image: CGImage? = nil) throws -> ScrollingCapture {
        let frame = try image ?? page()
        return ScrollingCapture(source: ScrollSource(image: { frame }, isVisible: { true }, pointerInside: { true },
                                                     canAutoScroll: { false }, post: { _, _ in }),
                                rect: CGRect(x: 0, y: 0, width: 200, height: 160), region: try region(), direction: .down)
    }

    private func rgb(_ color: NSColor) throws -> [CGFloat] {
        let c = try XCTUnwrap(color.usingColorSpace(.sRGB))
        return [c.redComponent, c.greenComponent, c.blueComponent].map { (($0 * 255).rounded()) }
    }

    // MARK: Panel style

    func testHUDPanelIsBorderlessAndNonActivating() throws {
        let scrolling = try capture()
        scrolling.buildChrome()
        let panel = try XCTUnwrap(scrolling.panel)
        XCTAssertTrue(panel is ScrollHUDPanel)
        XCTAssertFalse(panel.canBecomeKey, "the target app keeps keyboard and wheel focus")
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.styleMask.contains(.titled))
        XCTAssertFalse(panel.styleMask.contains(.utilityWindow))
        XCTAssertEqual(panel.styleMask, ScrollCapsule.styleMask)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.backgroundColor, .clear)
        let preview = try XCTUnwrap(scrolling.previewPanel)
        XCTAssertFalse(preview.canBecomeKey)
        XCTAssertTrue(preview.styleMask.contains(.nonactivatingPanel))
    }

    func testShowingTheCapsuleNeverMakesItKey() throws {
        let scrolling = try capture()
        scrolling.buildChrome()
        let panel = try XCTUnwrap(scrolling.panel)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertFalse(panel.isMainWindow)
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WinShotX/Features/Scrolling.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("makeKeyAndOrderFront"), "the controls are shown with orderFrontRegardless")
    }

    // MARK: Capsule geometry

    func testCapsuleIsOneRoundedRow() throws {
        let buttons = [("Auto-Scroll", 96), ("Done · Enter", 100), ("Cancel · Esc", 96)].map {
            ChromeButton($0.0, width: CGFloat($0.1), height: ScrollCapsule.buttonHeight) {}
        }
        let status = NSTextField(labelWithString: "Scroll slowly within the selected area.")
        let panel = ScrollingCapture.makeHUD(status: status, buttons: buttons)
        let hud = try XCTUnwrap(panel.contentView as? ScrollHUDView)
        hud.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, ScrollCapsule.height)
        XCTAssertEqual(hud.layer?.cornerRadius, ScrollCapsule.height / 2, "a capsule: radius is half the height")
        XCTAssertEqual(panel.frame.width, ScrollCapsule.width(parts: [310, 96, 100, 96]))
        let parts = hud.visibleParts
        XCTAssertEqual(parts.count, 4)
        let frames = parts.map { $0.convert($0.bounds, to: hud) }
        for frame in frames {
            XCTAssertEqual(frame.midY, hud.bounds.midY, accuracy: 0.51, "one row: every part is centered on it")
            XCTAssertTrue(hud.bounds.insetBy(dx: ScrollCapsule.inset - 0.5, dy: 0).contains(frame))
        }
        for (left, right) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(right.minX - left.maxX, ScrollCapsule.gap, accuracy: 0.51, "no overlap, one gap between parts")
        }
        XCTAssertEqual(frames.first?.width, ScrollCapsule.statusWidth)
        XCTAssertEqual(frames.first?.height, ScrollCapsule.statusHeight)
        XCTAssertEqual(status.lineBreakMode, .byTruncatingTail)
        XCTAssertEqual(status.maximumNumberOfLines, 1)
    }

    func testCapsuleIsJustStartAndCancelBeforeCapture() throws {
        WinShotMotion.policy = { false }
        let scrolling = try capture()
        scrolling.buildChrome()
        let panel = try XCTUnwrap(scrolling.panel)
        let hud = try XCTUnwrap(panel.contentView as? ScrollHUDView)
        XCTAssertTrue(hud.pill.isHidden, "no status line before Start")
        XCTAssertEqual(panel.frame.width, ScrollCapsule.width(parts: [112, 96]))
        XCTAssertEqual(scrolling.buttons.filter { !$0.value.isHidden }.keys.sorted(), ["cancel", "start"])
        scrolling.start()
        XCTAssertFalse(hud.pill.isHidden)
        XCTAssertEqual(panel.frame.height, ScrollCapsule.height)
        XCTAssertEqual(panel.frame.width, ScrollCapsule.width(parts: [310, 140, 96, 70, 70, 100, 96]), accuracy: 1)
        XCTAssertEqual(panel.frame.width, hud.fittedWidth, accuracy: 1)
        XCTAssertEqual(scrolling.buttons.filter { !$0.value.isHidden }.keys.sorted(),
                       ["auto", "cancel", "done", "pause", "speed"])
        XCTAssertEqual(scrolling.status.stringValue, "Scroll manually or choose an arrow and Auto-Scroll.")
    }

    func testStartExpandsTheCapsuleOverTheSwapDuration() async throws {
        WinShotMotion.policy = { true }
        let scrolling = try capture()
        scrolling.buildChrome()
        let panel = try XCTUnwrap(scrolling.panel)
        let collapsed = panel.frame.width
        let final = ScrollCapsule.width(parts: [310, 140, 96, 70, 70, 100, 96])
        scrolling.start()
        var widths: [CGFloat] = []
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.frame.width != final, ContinuousClock.now < deadline {
            widths.append(panel.frame.width)
            try await Task.sleep(for: .milliseconds(8))
        }
        XCTAssertEqual(panel.frame.width, final, accuracy: 1)
        XCTAssertTrue(widths.contains { $0 > collapsed && $0 < final }, "the capsule grows through the widths between")
        XCTAssertEqual(widths, widths.sorted(), "growing, never shrinking back")
        try await waitFor { WinShotMotion.Tween.activeCount == 0 }
        XCTAssertEqual(WinShotMotion.Tween.lastCompletedDuration, 0.220, accuracy: 0.08)
    }

    func testExpansionConstantsAreTheSwapAndEnterMotions() {
        XCTAssertEqual(ScrollCapsule.expandMilliseconds, 220)
        XCTAssertEqual(ScrollCapsule.expandMilliseconds, WinShotMotion.swap)
        XCTAssertEqual(ScrollChromeFade.inMilliseconds, 280)
        XCTAssertEqual(ScrollChromeFade.outMilliseconds, 280)
        XCTAssertEqual(ScrollChromeFade.inMilliseconds, WinShotMotion.enter)
    }

    func testCapsulePlacementKeepsTheBarOnScreen() {
        let area = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let size = CGSize(width: 806, height: 44)
        // Below the region and centered on it.
        XCTAssertEqual(ScrollCapsule.origin(size: size, region: CGRect(x: 400, y: 300, width: 200, height: 200), area: area),
                       CGPoint(x: 97, y: 242))
        // No room below: above it.
        XCTAssertEqual(ScrollCapsule.origin(size: size, region: CGRect(x: 400, y: 10, width: 200, height: 200), area: area).y, 224)
        // The bar never leaves the screen horizontally.
        XCTAssertEqual(ScrollCapsule.origin(size: size, region: CGRect(x: 0, y: 300, width: 100, height: 100), area: area).x, 0)
    }

    // MARK: Fade

    func testFadeCurves() {
        XCTAssertEqual(ScrollChromeFade.inAmount(0), 0)
        XCTAssertEqual(ScrollChromeFade.inAmount(1), 1)
        XCTAssertEqual(ScrollChromeFade.inAmount(0.5), 0.875, accuracy: 1e-9, "easeOutCubic")
        XCTAssertEqual(ScrollChromeFade.outAmount(from: 1, 0), 1)
        XCTAssertEqual(ScrollChromeFade.outAmount(from: 1, 1), 0)
        XCTAssertEqual(ScrollChromeFade.outAmount(from: 1, 0.5), 0.875, accuracy: 1e-9, "easeInCubic")
        XCTAssertEqual(ScrollChromeFade.outAmount(from: 0.4, 0), 0.4, "an exit inside the entrance starts where it is")
        XCTAssertEqual(ScrollChromeFade.outAmount(from: 0.4, 1), 0)
    }

    func testThreeSurfacesFadeInAndOutTogether() async throws {
        WinShotMotion.policy = { true }
        let scrolling = try capture()
        let task = Task { try await scrolling.run() }
        defer { task.cancel() }
        try await waitFor { scrolling.panel != nil && scrolling.previewPanel != nil && scrolling.dim?.panels.isEmpty == false }

        func alphas() throws -> [CGFloat] {
            let panel = try XCTUnwrap(scrolling.panel), preview = try XCTUnwrap(scrolling.previewPanel)
            let dims = scrolling.dim?.panels.map(\.alphaValue) ?? []
            return [panel.alphaValue, preview.alphaValue] + dims
        }
        XCTAssertFalse(try XCTUnwrap(scrolling.panel).isKeyWindow)
        let entering = try alphas()
        XCTAssertGreaterThanOrEqual(entering.count, 3)
        XCTAssertEqual(entering.max() ?? 0, entering.min() ?? 1, accuracy: 0.0001, "the surfaces arrive as one")
        try await waitFor { try alphas().allSatisfy { $0 == 1 } }

        scrolling.cancel()
        var exiting: [CGFloat] = []
        let deadline = ContinuousClock.now + .seconds(1)
        while exiting.isEmpty, ContinuousClock.now < deadline {
            if let sample = try? alphas(), let first = sample.first, first < 1, first > 0 { exiting = sample }
            try await Task.sleep(for: .milliseconds(4))
        }
        XCTAssertFalse(exiting.isEmpty, "the surfaces are still on screen part way through the exit")
        XCTAssertEqual(exiting.max() ?? 0, exiting.min() ?? 1, accuracy: 0.0001, "and they leave as one")
        let image = try await task.value
        XCTAssertNil(image)
        XCTAssertNil(scrolling.panel)
        XCTAssertNil(scrolling.previewPanel)
        XCTAssertNil(scrolling.dim)
    }

    private func waitFor(_ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while try !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: Hints

    func testHintCopyAndColorsMatchWindows() throws {
        XCTAssertEqual(ScrollHintText.text(for: .slowDown), "Uncertain join · Scroll back a little")
        XCTAssertEqual(ScrollHintText.text(for: .alreadyCaptured), "Already captured · Scroll past either end")
        XCTAssertNil(ScrollHintText.text(for: .none))
        XCTAssertEqual(try rgb(ScrollHintText.warn), [0xFF, 0x9F, 0x0A], "ThemePalette.Warn")
        XCTAssertEqual(try rgb(ScrollHintText.secondary), [0xBE, 0xBE, 0xBF], "ThemePalette.TextSecondary")
        for hint in [ScrollHint.slowDown, .alreadyCaptured, .lost] {
            XCTAssertTrue(ScrollHintText.isWarning(hint))
            XCTAssertEqual(try rgb(ScrollHintText.color(for: hint)), [0xFF, 0x9F, 0x0A])
        }
        XCTAssertFalse(ScrollHintText.isWarning(.moveCursorHere), "the pointer gate is ordinary paused state")
        XCTAssertFalse(ScrollHintText.isWarning(.none))
    }

    func testWarningHintsStyleTheCapsuleAndThePreviewCaption() throws {
        WinShotMotion.policy = { false }
        let scrolling = try capture()
        scrolling.buildChrome()
        scrolling.start()
        XCTAssertEqual(try rgb(scrolling.status.textColor ?? .clear), [0xBE, 0xBE, 0xBF])
        for hint in [ScrollHint.alreadyCaptured, .slowDown, .lost] {
            scrolling.setHint(hint)
            XCTAssertEqual(scrolling.hint, hint)
            let text = try XCTUnwrap(ScrollHintText.text(for: hint))
            XCTAssertEqual(scrolling.status.stringValue, text)
            XCTAssertEqual(scrolling.previewCaption.stringValue, text)
            XCTAssertEqual(try rgb(scrolling.status.textColor ?? .clear), [0xFF, 0x9F, 0x0A], "\(hint) capsule")
            XCTAssertEqual(try rgb(scrolling.previewCaption.textColor ?? .clear), [0xFF, 0x9F, 0x0A], "\(hint) caption")
        }
        scrolling.setHint(.moveCursorHere)
        XCTAssertEqual(try rgb(scrolling.status.textColor ?? .clear), [0xBE, 0xBE, 0xBF])
        XCTAssertEqual(try rgb(scrolling.previewCaption.textColor ?? .clear), [0xBE, 0xBE, 0xBF])
        scrolling.setHint(.none)
        XCTAssertEqual(scrolling.hint, .none)
        XCTAssertEqual(try rgb(scrolling.previewCaption.textColor ?? .clear), [0xBE, 0xBE, 0xBF])
    }

    func testScrollingBackOverCapturedContentShowsAlreadyCapturedUntilTheEndIsPassed() throws {
        let tall = try page(height: 700)
        func strip(_ offset: Int) throws -> CGImage {
            try XCTUnwrap(tall.cropping(to: CGRect(x: 0, y: offset, width: 200, height: 160)))
        }
        let view = ScrollPreviewView(frame: CGRect(x: 0, y: 0, width: 204, height: 252))
        let first = try strip(0)
        let stitcher = ScrollStitcher(first, direction: .down)
        view.begin(first, horizontal: false)
        for (offset, expected) in [(60, true), (20, false), (60, false), (120, true)] {
            let delta = stitcher.displacement(in: try strip(offset))
            XCTAssertNotEqual(delta, 0)
            XCTAssertEqual(view.advance(delta), expected)
            view.show(try XCTUnwrap(stitcher.preview()))
            XCTAssertEqual(view.image?.height, view.extent)
        }
    }

    // MARK: Polling

    func testPollIntervalsStayAtWindowsCadence() {
        XCTAssertLessThanOrEqual(ScrollPolling.manualMilliseconds, 30)
        XCTAssertLessThanOrEqual(ScrollPolling.settleMilliseconds, 20)
        XCTAssertEqual(ScrollPolling.noMovementMilliseconds, 470)
        XCTAssertEqual(ScrollPolling.settleTimeoutMilliseconds, 710)
    }

    func testSettleReturnsAsSoonAsAMovedPageStops() async throws {
        let before = try flat(0.1), after = try flat(0.9)
        var clock = 0
        var frames = [try flat(0.5), after, after]
        let settled = try await ScrollPolling.settle(
            before: before, grab: { frames.removeFirst() }, wait: { clock += $0 }, milliseconds: { clock })
        XCTAssertTrue(ScrollFrameProbe.identical(try XCTUnwrap(settled), after))
        XCTAssertEqual(clock, 3 * ScrollPolling.settleMilliseconds, "polled every 20 ms, returned at the first still frame")
    }

    func testSettleWaitsTheMinimumOnlyForAPageThatDidNotMove() async throws {
        let still = try flat(0.4)
        var clock = 0
        let settled = try await ScrollPolling.settle(
            before: still, grab: { still }, wait: { clock += $0 }, milliseconds: { clock })
        XCTAssertNotNil(settled)
        XCTAssertGreaterThanOrEqual(clock, ScrollPolling.noMovementMilliseconds)
        XCTAssertLessThan(clock, ScrollPolling.noMovementMilliseconds + ScrollPolling.settleMilliseconds)
    }

    func testSettleGivesUpOnAPageThatNeverStops() async throws {
        var clock = 0, count = 0
        let settled = try await ScrollPolling.settle(
            before: try flat(0.1), grab: { count += 1; return try self.flat(CGFloat(count % 200) / 255) },
            wait: { clock += $0 }, milliseconds: { clock })
        XCTAssertNil(settled)
        XCTAssertGreaterThanOrEqual(clock, ScrollPolling.settleTimeoutMilliseconds)
    }

    func testSparseProbeSeparatesMovedFramesFromUnchangedOnes() throws {
        let tall = try page(height: 700)
        let a = try XCTUnwrap(tall.cropping(to: CGRect(x: 0, y: 0, width: 200, height: 160)))
        let again = try XCTUnwrap(tall.cropping(to: CGRect(x: 0, y: 0, width: 200, height: 160)))
        let moved = try XCTUnwrap(tall.cropping(to: CGRect(x: 0, y: 7, width: 200, height: 160)))
        XCTAssertEqual(ScrollFrameProbe.sparse(a), ScrollFrameProbe.sparse(again))
        XCTAssertNotEqual(ScrollFrameProbe.sparse(a), ScrollFrameProbe.sparse(moved))
        XCTAssertTrue(ScrollFrameProbe.identical(a, again))
        XCTAssertFalse(ScrollFrameProbe.identical(a, moved))
    }

    func testManualScrollingKeepsUpWithAComfortableScroll() async throws {
        // A page that moves 8 points on every frame grab, the way a hand scrolls.
        let tall = try page(width: 200, height: 3000)
        var offset = 0, grabs = 0
        let source = ScrollSource(
            image: {
                grabs += 1
                offset = min(3000 - 160, offset + (grabs > 1 ? 8 : 0))
                return try XCTUnwrap(tall.cropping(to: CGRect(x: 0, y: offset, width: 200, height: 160)))
            },
            isVisible: { true }, pointerInside: { true }, canAutoScroll: { false }, post: { _, _ in })
        let scrolling = ScrollingCapture(source: source, rect: CGRect(x: 0, y: 0, width: 200, height: 160),
                                         region: try region(), direction: .down)
        WinShotMotion.policy = { false }
        let task = Task { try await scrolling.run() }
        try await waitFor { scrolling.panel != nil }
        scrolling.start()
        let started = ContinuousClock.now
        try await waitFor { scrolling.preview.extent >= 160 + 8 * 12 }
        let elapsed = started.duration(to: .now)
        scrolling.done()
        let image = try await task.value
        XCTAssertNotNil(image)
        // 12 steps at the old 240 ms cadence took almost 3 s.
        XCTAssertLessThan(elapsed, .seconds(2), "elapsed \(elapsed)")
    }

    // MARK: Coordinates

    func testDesktopOriginComesFromCGDisplayBounds() throws {
        let main = CGMainDisplayID()
        XCTAssertEqual(ScrollGeometry.desktopOrigin(of: main), CGDisplayBounds(main).origin)
        XCTAssertEqual(ScrollGeometry.primaryBounds(), CGDisplayBounds(main))
        XCTAssertEqual(ScrollGeometry.desktopOrigin(of: main), .zero, "the primary display is the desktop origin")
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let global = CGRect(x: 120, y: 80, width: 300, height: 200)
        XCTAssertEqual(ScrollGeometry.appKit(fromGlobal: global),
                       CGRect(x: 120, y: screen.frame.maxY - global.maxY, width: 300, height: 200))
        XCTAssertEqual(ScrollGeometry.global(fromAppKit: ScrollGeometry.appKit(fromGlobal: global)), global)
    }

    func testGlobalToAppKitConversionUsesTheDisplayBoundsGiven() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let window = CGRect(x: 100, y: 100, width: 300, height: 200)
        XCTAssertEqual(ScrollGeometry.appKit(fromGlobal: window, primary: primary), CGRect(x: 100, y: 600, width: 300, height: 200))
        // A window on a display above the primary has negative global y and sits above AppKit's top edge.
        let above = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        XCTAssertEqual(ScrollGeometry.appKit(fromGlobal: above, primary: primary).minY, 900)
        // A window on a display to the left has negative x, kept as is.
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        XCTAssertEqual(ScrollGeometry.appKit(fromGlobal: left, primary: primary).origin, CGPoint(x: -1920, y: -180))
        XCTAssertEqual(ScrollGeometry.global(fromAppKit: ScrollGeometry.appKit(fromGlobal: left, primary: primary),
                                             primary: primary), left)
    }

    func testViewCoordinatesAreRelativeToTheDisplayOrigin() {
        let secondary = CGPoint(x: -1920, y: 120)
        let window = CGRect(x: -1800, y: 220, width: 400, height: 300)
        XCTAssertEqual(ScrollGeometry.local(window, origin: secondary), CGRect(x: 120, y: 100, width: 400, height: 300))
        XCTAssertEqual(ScrollGeometry.local(window, origin: .zero), window)
    }

    // MARK: Proof

    func testRenderScrollingCapsuleProof() throws {
        guard let path = ProcessInfo.processInfo.environment["WINSHOT_PROOF_DIR"], !path.isEmpty else {
            throw XCTSkip("WINSHOT_PROOF_DIR is not set")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        WinShotMotion.policy = { false }

        let tall = try page(width: 408, height: 1500)
        func strip(_ offset: Int) throws -> CGImage {
            try XCTUnwrap(tall.cropping(to: CGRect(x: 0, y: offset, width: 408, height: 326)))
        }
        let scrolling = ScrollingCapture(source: ScrollSource(image: { tall }, isVisible: { true }, pointerInside: { true },
                                                              canAutoScroll: { false }, post: { _, _ in }),
                                         rect: CGRect(x: 0, y: 0, width: 408, height: 326), region: try region(),
                                         direction: .down)
        scrolling.buildChrome()
        let panel = try XCTUnwrap(scrolling.panel)
        let side = try XCTUnwrap(scrolling.previewPanel)
        let first = try strip(0)
        let stitcher = ScrollStitcher(first, direction: .down)
        scrolling.preview.begin(first, horizontal: false)
        for offset in stride(from: 179, through: 895, by: 179) {
            let delta = stitcher.displacement(in: try strip(offset))
            scrolling.preview.advance(delta, retracting: stitcher.retractedRows)
        }
        if let raster = stitcher.preview() { scrolling.preview.show(raster) }
        scrolling.dimensions.stringValue = scrolling.preview.dimensions

        func render(_ view: NSView?) throws -> NSImage {
            let view = try XCTUnwrap(view)
            view.layoutSubtreeIfNeeded()
            let data = try VisualProof.bitmap(view, scale: 2)
            return try XCTUnwrap(NSImage(data: data))
        }
        let collapsed = try render(panel.contentView)
        scrolling.start()
        scrolling.status.stringValue = "4 matched · Scroll or choose Done."
        let running = try render(panel.contentView)
        let card = try render(side.contentView)
        scrolling.setHint(.alreadyCaptured)
        let already = try render(panel.contentView)
        let amberCard = try render(side.contentView)
        scrolling.setHint(.slowDown)
        let slow = try render(panel.contentView)
        scrolling.setHint(.none)
        XCTAssertEqual(running.size.height, ScrollCapsule.height)

        let margin: CGFloat = 36, labelHeight: CGFloat = 22
        let rows: [(String, NSImage)] = [("Before Start capture", collapsed), ("Capturing", running),
                                          ("AlreadyCaptured hint (amber)", already), ("SlowDown hint (amber)", slow)]
        let widest = rows.map(\.1.size.width).max() ?? 0
        let rowHeight = ScrollCapsule.height + labelHeight + 22
        let height = max(CGFloat(rows.count) * rowHeight, card.size.height + labelHeight + 22) + margin * 2
        let canvas = ProofCanvas(frame: CGRect(x: 0, y: 0, width: margin * 3 + widest + card.size.width, height: height))
        var y = height - margin
        for (label, image) in rows {
            y -= labelHeight
            canvas.labels.append((label, CGPoint(x: margin, y: y)))
            y -= ScrollCapsule.height
            canvas.images.append((image, CGRect(origin: CGPoint(x: margin, y: y), size: image.size)))
            y -= 22
        }
        let cardX = margin * 2 + widest
        canvas.labels.append(("Preview panel", CGPoint(x: cardX, y: height - margin - labelHeight)))
        canvas.images.append((card, CGRect(origin: CGPoint(x: cardX, y: height - margin - labelHeight - card.size.height),
                                          size: card.size)))
        canvas.labels.append(("Preview caption, AlreadyCaptured", CGPoint(x: cardX + card.size.width + margin,
                                                                         y: height - margin - labelHeight)))
        canvas.frame.size.width += card.size.width + margin
        canvas.images.append((amberCard, CGRect(origin: CGPoint(x: cardX + card.size.width + margin,
                                                                y: height - margin - labelHeight - amberCard.size.height),
                                                size: amberCard.size)))
        let data = try VisualProof.bitmap(canvas, scale: 2)
        try data.write(to: folder.appendingPathComponent("Scrolling-Capsule.png"), options: .atomic)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(pixels.pixelsWide, Int(canvas.bounds.width * 2))
    }
}

/// A dark desk with the rendered surfaces laid on it.
private final class ProofCanvas: NSView {
    var images: [(NSImage, CGRect)] = []
    var labels: [(String, CGPoint)] = []

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.055, green: 0.055, blue: 0.065, alpha: 1).setFill()
        bounds.fill()
        for (text, origin) in labels {
            NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 11),
                                                          .foregroundColor: NSColor(white: 0.55, alpha: 1)])
                .draw(at: origin)
        }
        for (image, frame) in images { image.draw(in: frame) }
    }
}
