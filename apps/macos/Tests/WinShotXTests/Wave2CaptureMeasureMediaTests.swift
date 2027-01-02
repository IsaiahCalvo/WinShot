import AppKit
import AVFoundation
import ScreenCaptureKit
import XCTest
import WinShotStartup
@testable import WinShotX

/// Wave 2 parity with the shipped Windows selector: Measure.
@MainActor
final class Wave2MeasureTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    /// White ground, a black box at (40,30) 60×50, top-left pixel coordinates.
    private func boxImage(_ width: Int = 200, _ height: Int = 150,
                          box: CGRect = CGRect(x: 40, y: 30, width: 60, height: 50)) throws -> CGImage {
        try Wave2.image(width, height) { x, y in box.contains(CGPoint(x: x, y: y)) ? 0 : 255 }
    }

    @MainActor
    private final class Rig {
        let overlay: MeasurementOverlay
        let view: MeasurementView
        let window: NSWindow
        var copied: [String] = []
        var results: [MeasurementOverlay.Result] = []

        init(_ image: CGImage, points: CGSize? = nil, tolerance: Int = 30, windows: [CaptureWindow] = []) throws {
            let screen = try XCTUnwrap(NSScreen.main)
            let display = FrozenDisplay(screen: screen, id: 7, image: image)
            var copy: (String) -> Void = { _ in }
            var done: (MeasurementOverlay.Result) -> Void = { _ in }
            overlay = MeasurementOverlay(tolerance: tolerance, windows: windows) { copy($0) }
            let size = points ?? CGSize(width: image.width, height: image.height)
            view = MeasurementView(frame: CGRect(origin: .zero, size: size), display: display, overlay: overlay)
            overlay.onFinish = { done($0) }
            window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view
            copy = { [unowned self] in copied.append($0) }
            done = { [unowned self] in results.append($0) }
        }

        func close() { window.contentView = nil; window.close() }

        func move(_ x: CGFloat, _ y: CGFloat) throws {
            view.mouseMoved(with: try Wave2.mouse(view, .mouseMoved, CGPoint(x: x, y: y)))
        }

        func click(_ x: CGFloat, _ y: CGFloat, _ flags: NSEvent.ModifierFlags = []) throws {
            let point = CGPoint(x: x, y: y)
            view.mouseDown(with: try Wave2.mouse(view, .leftMouseDown, point, flags))
            view.mouseUp(with: try Wave2.mouse(view, .leftMouseUp, point, flags))
        }

        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], up: Bool = true) throws {
            view.keyDown(with: try Wave2.key(code, flags))
            if up { view.keyUp(with: try Wave2.key(code, flags, type: .keyUp)) }
        }
    }

    func testHoverScansToContrastingEdgesAndScrollWheelChangesTolerance() throws {
        let rig = try Rig(try boxImage())
        defer { rig.close() }
        try rig.move(60, 50)
        XCTAssertEqual(rig.view.measured, CGRect(x: 40, y: 30, width: 60, height: 50))
        try rig.move(70, 10)
        XCTAssertEqual(rig.view.measured, CGRect(x: 0, y: 0, width: 200, height: 30))

        // A 40-level step (summed 120) is an edge at 30, and invisible once the wheel loosens past it.
        let soft = try Rig(try Wave2.image(100, 60) { x, _ in x < 50 ? 100 : 140 })
        defer { soft.close() }
        var saved: [Int] = []
        soft.overlay.toleranceChanged = { saved.append($0) }
        try soft.move(20, 30)
        XCTAssertEqual(soft.view.measured?.width, 50)
        for _ in 0..<7 { soft.view.scrollWheel(with: try Wave2.wheel(1)) }
        XCTAssertEqual(soft.overlay.session.tolerance, 135)
        XCTAssertEqual(soft.view.measured?.width, 100)
        soft.view.scrollWheel(with: try Wave2.wheel(-1))
        XCTAssertEqual(saved.last, 120)
    }

    func testLabelsShowPixelsPointsAndRatio() {
        XCTAssertEqual(MeasureFormat.ratio(1920, 1080), "16 : 9")
        XCTAssertEqual(MeasureFormat.ratio(296, 118), "~2.51 : 1")
        XCTAssertEqual(MeasureFormat.ratio(1919, 1080), "~16 : 9")
        XCTAssertEqual(MeasureFormat.crossLabel(CGSize(width: 296, height: 118), scale: 1), "296 × 118\n~2.51 : 1")
        XCTAssertEqual(MeasureFormat.crossLabel(CGSize(width: 296, height: 118), scale: 2),
                       "296 × 118\n148 × 59 dp\n~2.51 : 1")
        XCTAssertEqual(MeasureFormat.spanLabel(48, scale: 2), "48\n24 dp")
        XCTAssertEqual(MeasureFormat.spanLabel(48, scale: 1), "48")
    }

    func testClickAndCommandCCopyAndCommandShiftCCopiesPixelColor() throws {
        let rig = try Rig(try boxImage())
        defer { rig.close() }
        try rig.move(60, 50)
        try rig.click(60, 50)
        XCTAssertEqual(rig.copied, ["60 × 50 · 6 : 5"])
        try rig.key(8, .command)
        XCTAssertEqual(rig.copied.last, "60 × 50 · 6 : 5")
        try rig.key(8, [.command, .shift])
        XCTAssertEqual(rig.copied.last, "#000000")
        XCTAssertTrue(rig.results.isEmpty)
    }

    func testHoldingHOrVLimitsTheReadingToOneAxisAndKeepsThatSpan() throws {
        let rig = try Rig(try boxImage())
        defer { rig.close() }
        try rig.move(60, 50)
        XCTAssertEqual(rig.view.liveAxes, [.horizontal, .vertical])
        try rig.key(4, up: false)
        try rig.key(4, up: false)
        XCTAssertEqual(rig.view.liveAxes, [.horizontal])
        XCTAssertEqual(rig.view.liveLabel, "60")
        XCTAssertEqual(rig.overlay.session.holds.count, 1, "key repeat is one hold")
        rig.view.keyUp(with: try Wave2.key(4, type: .keyUp))
        XCTAssertEqual(rig.view.liveAxes, [.horizontal, .vertical])
        try rig.key(9, up: false)
        XCTAssertEqual(rig.view.liveLabel, "50")
        XCTAssertEqual(rig.overlay.session.holds.map(\.horizontal), [true, false])
        rig.view.keyUp(with: try Wave2.key(9, type: .keyUp))

        // Shift locks the readout to the longer span.
        rig.view.flagsChanged(with: try Wave2.key(56, .shift, type: .flagsChanged))
        XCTAssertEqual(rig.view.liveAxes, [.horizontal])
        rig.view.flagsChanged(with: try Wave2.key(56, type: .flagsChanged))
        try rig.key(8, .command)
        XCTAssertEqual(rig.copied.last, "60\n50")
    }

    func testGuidesLabelTheGapBetweenAdjacentPairsAndCanBeDragged() throws {
        let rig = try Rig(try boxImage())
        defer { rig.close() }
        for x in [CGFloat(20), 130] {
            try rig.move(x, 100)
            try rig.key(9, .shift)
        }
        try rig.move(100, 120)
        try rig.key(4, .shift)
        XCTAssertEqual(rig.overlay.session.guides(display: 7, vertical: true), [20, 130])
        XCTAssertEqual(rig.overlay.session.guides(display: 7, vertical: false), [120])
        XCTAssertEqual(rig.view.guideGaps.map(\.label), ["110"])

        try rig.move(100, 120)
        rig.view.mouseDown(with: try Wave2.mouse(rig.view, .leftMouseDown, CGPoint(x: 130, y: 60)))
        rig.view.mouseDragged(with: try Wave2.mouse(rig.view, .leftMouseDragged, CGPoint(x: 170, y: 60)))
        rig.view.mouseUp(with: try Wave2.mouse(rig.view, .leftMouseUp, CGPoint(x: 170, y: 60)))
        XCTAssertEqual(rig.overlay.session.guides(display: 7, vertical: true), [20, 170])
        XCTAssertEqual(rig.view.guideGaps.map(\.label), ["150"])
        XCTAssertTrue(rig.copied.isEmpty, "dragging a guide is not a click")
    }

    func testEscapeClearsThenExitsAndBackspaceRestores() throws {
        let rig = try Rig(try boxImage())
        defer { rig.close() }
        try rig.move(60, 50)
        try rig.key(4)
        try rig.move(150, 100)
        try rig.key(9, .shift)
        try rig.key(53)
        XCTAssertTrue(rig.overlay.session.isEmpty)
        XCTAssertTrue(rig.results.isEmpty)
        try rig.key(51)
        XCTAssertEqual(rig.overlay.session.holds.count, 1)
        XCTAssertEqual(rig.overlay.session.guides(display: 7, vertical: true), [150])
        try rig.key(51)
        XCTAssertTrue(rig.overlay.session.guides(display: 7, vertical: true).isEmpty, "Backspace undoes the newest")
        try rig.key(53)
        try rig.key(53)
        XCTAssertEqual(rig.results.count, 1)
        guard case .cancelled = rig.results[0] else { return XCTFail("The second Escape leaves") }
    }

    func testReturnAndThePillCaptureTheRegionWithItsMarkings() throws {
        let rig = try Rig(try boxImage())
        defer { rig.close() }
        try rig.move(60, 50)
        try rig.key(36)
        guard case .capture(let region, let clean) = rig.results.first else { return XCTFail("Return captures") }
        XCTAssertEqual(region, CaptureRegion(displayID: 7, pixels: CGRect(x: 40, y: 30, width: 60, height: 50)))
        XCTAssertEqual([clean.width, clean.height], [60, 50])
        XCTAssertEqual(ScreenColor.sample(clean, x: 20, y: 20)?.hex, "#000000")

        try rig.key(4)
        let pill = try XCTUnwrap(rig.view.livePill)
        try rig.move(pill.midX, pill.midY)
        XCTAssertEqual(rig.view.measured, CGRect(x: 40, y: 30, width: 60, height: 50), "the reading holds on the pill")
        try rig.click(pill.midX, pill.midY)
        guard case .capture(_, let marked) = rig.results.last else { return XCTFail("The pill captures") }
        XCTAssertEqual(ScreenColor.sample(marked, x: 3, y: 20)?.hex, "#E0244A", "the held span is drawn on the capture")
    }

    func testOptionClickReportsContrastBetweenTwoSampledPoints() throws {
        let rig = try Rig(try boxImage())
        defer { rig.close() }
        try rig.move(60, 50)
        try rig.click(60, 50, [.option, .shift])
        XCTAssertEqual(rig.view.contrastCheck, "Shift+Option+click a second point · #000000")
        try rig.move(10, 10)
        XCTAssertEqual(rig.view.contrastCheck, "WCAG 21.0 : 1 · #000000 → #FFFFFF")
        try rig.click(10, 10, [.option, .shift])
        try rig.move(61, 51)
        XCTAssertEqual(rig.view.contrastCheck, "WCAG 21.0 : 1 · #000000 → #FFFFFF", "fixed after the second point")
        XCTAssertTrue(rig.copied.isEmpty)
    }

    func testRightClickMenuOffersMeasureActions() throws {
        let rig = try Rig(try boxImage())
        defer { rig.close() }
        try rig.move(60, 50)
        try rig.key(4)
        for _ in 0..<2 { rig.view.scrollWheel(with: try Wave2.wheel(1)) }
        func item(_ title: String) throws -> NSMenuItem {
            let menu = try XCTUnwrap(rig.view.menu(for: try Wave2.mouse(rig.view, .rightMouseDown, CGPoint(x: 60, y: 50))))
            return try XCTUnwrap(menu.items.first { $0.title == title }, title)
        }
        for title in ["Clear guides and measurements", "Capture this object", "Copy measurement",
                      "Copy pixel color", "Reset tolerance", "Show APCA contrast", "Exit measure mode"] {
            XCTAssertNoThrow(try item(title))
        }
        func run(_ title: String) throws {
            let entry = try item(title)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(entry.action), to: entry.target, from: entry))
        }
        try run("Reset tolerance")
        XCTAssertEqual(rig.overlay.session.tolerance, 30)
        try run("Clear guides and measurements")
        XCTAssertTrue(rig.overlay.session.isEmpty)
        try run("Show APCA contrast")
        XCTAssertTrue(rig.overlay.session.useAPCA)
        XCTAssertNoThrow(try item("Show WCAG contrast"))
    }

    func testMeasureDrawsCrimsonDimensionsAndBlueGuides() throws {
        let rig = try Rig(try boxImage(400, 300, box: CGRect(x: 80, y: 60, width: 200, height: 150)))
        defer { rig.close() }
        try rig.move(350, 250)
        try rig.key(9, .shift)
        try rig.move(180, 140)
        let render = try Wave2.render(rig.view)
        XCTAssertEqual(ScreenColor.sample(render, x: 120, y: 140)?.hex, "#E0244A")
        XCTAssertEqual(ScreenColor.sample(render, x: 180, y: 90)?.hex, "#E0244A")
        XCTAssertEqual(ScreenColor.sample(render, x: 350, y: 20)?.hex, "#0A84FF")
    }
}

/// Capture and All-in-One parity: Space, the wheel ladder, keys, gestures, countdown and backdrop.
@MainActor
final class Wave2CaptureTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    @MainActor
    private final class Rig {
        let view: SelectorView
        let window: NSWindow
        let picks = RegionPicks()
        var results: [Selection] = []
        var copied: [String] = []

        /// A 400×300 display at the desktop origin, one view point per pixel.
        init(command: Command = .region, windows: [CaptureWindow] = [], windowOnly: Bool = false,
             allInOne: Bool = false, color: Bool = false, preferences: SelectorPreferences? = nil,
             chain: [CGRect] = [], image: CGImage? = nil) throws {
            let screen = try XCTUnwrap(NSScreen.screens.first)
            let display = FrozenDisplay(screen: screen, id: 3, image: try image ?? Wave2.image(400, 300) { x, y in
                UInt8((x + y) % 251)
            })
            var finish: (Selection) -> Void = { _ in }
            var preferences = preferences ?? .standard
            if allInOne { preferences.rememberAllInOne = false }
            view = SelectorView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), display: display, color: color,
                                measure: false, windows: windows, windowOnly: windowOnly, allInOne: allInOne,
                                preferences: preferences, command: command, picks: picks) { finish($0) }
            view.elementChain = { _, point in chain.filter { $0.contains(point) } }
            window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view
            finish = { [unowned self] in results.append($0) }
            view.copy = { [unowned self] in copied.append($0) }
        }

        func close() { window.contentView = nil; window.close() }
        func move(_ x: CGFloat, _ y: CGFloat, _ flags: NSEvent.ModifierFlags = []) throws {
            view.mouseMoved(with: try Wave2.mouse(view, .mouseMoved, CGPoint(x: x, y: y), flags))
        }
        func click(_ x: CGFloat, _ y: CGFloat, _ flags: NSEvent.ModifierFlags = [], clicks: Int = 1) throws {
            let point = CGPoint(x: x, y: y)
            view.mouseDown(with: try Wave2.mouse(view, .leftMouseDown, point, flags, clicks: clicks))
            view.mouseUp(with: try Wave2.mouse(view, .leftMouseUp, point, flags, clicks: clicks))
        }
        func drag(_ a: CGPoint, _ b: CGPoint, _ flags: NSEvent.ModifierFlags = [],
                  midway: NSEvent.ModifierFlags? = nil) throws {
            view.mouseDown(with: try Wave2.mouse(view, .leftMouseDown, a, flags))
            view.mouseDragged(with: try Wave2.mouse(view, .leftMouseDragged, b, midway ?? flags))
            view.mouseUp(with: try Wave2.mouse(view, .leftMouseUp, b, midway ?? flags))
        }
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], characters: String = "") throws {
            view.keyDown(with: try Wave2.key(code, flags, characters: characters))
        }
    }

    func testScrollingCapturePicksAScrollablePaneByClick() throws {
        let pane = CGRect(x: 40, y: 40, width: 120, height: 100)
        let rig = try Rig(command: .scrolling, windows: [CaptureWindow(id: 9, frame: CGRect(x: 0, y: 0, width: 400, height: 300))])
        defer { rig.close() }
        rig.view.paneChain = { _, point in pane.contains(point) ? [pane] : [] }
        try rig.move(60, 60)
        XCTAssertEqual(rig.view.hoverTarget, pane)
        try rig.click(60, 60)
        guard case .area(let region, .scrolling) = rig.results.last else { return XCTFail("Pane picked: \(rig.results)") }
        XCTAssertEqual(region.pixels, pane)
    }

    func testAllInOneWindowPickWantsTheConfiguredBackdrop() throws {
        var settings = Settings()
        XCTAssertTrue(WinShotApp.wantsBackdrop(settings, explicit: false, bare: false))
        XCTAssertTrue(WinShotApp.targetCommands.contains(.allInOne))
        settings.windowWallpaper = false
        XCTAssertFalse(WinShotApp.wantsBackdrop(settings, explicit: false, bare: false))
        XCTAssertFalse(WinShotApp.wantsBackdrop(settings, explicit: true, bare: true))
    }

    private let windows = [CaptureWindow(id: 11, frame: CGRect(x: 20, y: 20, width: 200, height: 160), appName: "Editor"),
                           CaptureWindow(id: 12, frame: CGRect(x: 10, y: 10, width: 380, height: 280), appName: "Desk")]
    private let chain = [CGRect(x: 40, y: 40, width: 50, height: 30), CGRect(x: 30, y: 30, width: 120, height: 90)]

    func testSpaceSwitchesBetweenAreaAndWindowCapture() throws {
        let rig = try Rig(windows: windows)
        defer { rig.close() }
        try rig.move(100, 100)
        try rig.key(49, characters: " ")
        XCTAssertTrue(rig.view.picksWindow)
        XCTAssertEqual(rig.view.hoverTarget, windows[0].frame)
        XCTAssertEqual(rig.view.hoverAppName, "Editor")
        try rig.click(100, 100)
        guard case .window(11) = rig.results.last else { return XCTFail("Window mode picks the window") }
        try rig.key(49, characters: " ")
        XCTAssertFalse(rig.view.picksWindow)
        try rig.drag(CGPoint(x: 5, y: 5), CGPoint(x: 55, y: 45))
        guard case .region(let region, _, _) = rig.results.last else { return XCTFail("Area mode drags a region") }
        XCTAssertEqual(region.pixels, CGRect(x: 5, y: 5, width: 50, height: 40))
    }

    func testElementsAreHoveredWithoutAModifierAndTheWheelWalksTheirParents() throws {
        let rig = try Rig(windows: windows, chain: chain)
        defer { rig.close() }
        try rig.move(50, 50)
        XCTAssertEqual(rig.view.hoverTarget, chain[0], "the element under the pointer, no Option needed")
        rig.view.scrollWheel(with: try Wave2.wheel(1))
        XCTAssertEqual(rig.view.hoverTarget, chain[1])
        rig.view.scrollWheel(with: try Wave2.wheel(1))
        XCTAssertEqual(rig.view.hoverTarget, windows[0].frame)
        rig.view.scrollWheel(with: try Wave2.wheel(1))
        rig.view.scrollWheel(with: try Wave2.wheel(1))
        XCTAssertEqual(rig.view.hoverTarget, windows[1].frame, "stops at the widest")
        try rig.move(60, 55)
        XCTAssertEqual(rig.view.hoverTarget, windows[1].frame, "the chosen level holds inside it")
        rig.view.scrollWheel(with: try Wave2.wheel(-1))
        XCTAssertEqual(rig.view.hoverTarget, windows[0].frame)
    }

    func testCandidatesAreSortedSmallestToLargestAndFallBackToWindows() {
        let found = ScreenCapture.elementCandidates(at: CGPoint(x: 50, y: 50), windows: windows) { _, _ in self.chain }
        XCTAssertEqual(found.rects, [chain[0], chain[1], windows[0].frame, windows[1].frame])
        XCTAssertEqual(found.resolved, 0)
        let plain = ScreenCapture.elementCandidates(at: CGPoint(x: 50, y: 50), windows: windows) { _, _ in [] }
        XCTAssertEqual(plain.rects, [windows[0].frame, windows[1].frame])
        XCTAssertEqual(plain.rects[plain.resolved], windows[0].frame, "the topmost window, not the smallest")
    }

    func testControlClickRetargetsToTheElementAndKeepsItAdjustable() throws {
        let rig = try Rig(windows: windows, chain: chain)
        defer { rig.close() }
        try rig.move(50, 50, .control)
        XCTAssertNil(rig.view.hoverTarget, "Control suspends the hover highlight")
        try rig.click(50, 50, .control)
        XCTAssertEqual(rig.view.selectedPixels, chain[0])
        XCTAssertTrue(rig.results.isEmpty)
    }

    func testCrosshairIsAlwaysOnForNewInstallsAndCommandIsKept() throws {
        XCTAssertEqual(SelectorPreferences.standard.crosshair, .always)
        XCTAssertEqual(Settings().selector?.crosshair ?? .always, .always)
        let synced = try JSONDecoder().decode(SelectorPreferences.self, from: Data(#"{"crosshair":"command"}"#.utf8))
        XCTAssertEqual(synced.crosshair, .command)
    }

    func testRecordingAndGIFTakeWindowAndElementTargets() throws {
        for command in [Command.record, .gif] {
            let rig = try Rig(command: command, windows: windows, chain: chain)
            defer { rig.close() }
            try rig.move(50, 50)
            try rig.click(50, 50)
            guard case .area(let region, let mode) = rig.results.last else { return XCTFail("Click frames it") }
            XCTAssertEqual(region.pixels, chain[0])
            XCTAssertEqual(mode, command)
            try rig.key(49, characters: " ")
            try rig.click(100, 100)
            guard case .area(let window, _) = rig.results.last else { return XCTFail("A window frames a recording") }
            XCTAssertEqual(window.pixels, windows[0].frame)
        }
        XCTAssertTrue(WinShotApp.targetCommands.isSuperset(of: [.record, .gif]))
    }

    func testSnapAllColorCopyTextColorAndUndoKeys() throws {
        let image = try Wave2.color(400, 300) { x, y in
            if x == 102 && y == 100 { return (10, 20, 30) }
            return x < 100 ? (255, 0, 0) : (255, 255, 255)
        }
        let framed = try Rig(windows: windows, image: image)
        defer { framed.close() }
        try framed.move(50, 100)
        try framed.key(8, characters: "c")
        XCTAssertEqual(framed.view.message, "Copied average color \(try XCTUnwrap(framed.copied.last))")
        XCTAssertNotEqual(framed.copied.last, "#FF0000", "a framed window is averaged")
        let rig = try Rig(image: image)
        defer { rig.close() }
        try rig.move(50, 100)
        try rig.key(8, characters: "c")
        XCTAssertEqual(rig.copied.last, "#FF0000")
        XCTAssertEqual(rig.view.message, "Copied #FF0000")
        try rig.key(8, [.command, .shift], characters: "c")
        XCTAssertEqual(rig.copied.last, "cmyk(0%, 100%, 100%, 0%)")
        try rig.move(110, 100)
        try rig.key(48, .shift)
        XCTAssertEqual(rig.copied.last, "#0A141E", "the darkest pixel nearby is the text colour")

        var preferences = SelectorPreferences.standard
        preferences.adjustSelection = true
        let adjust = try Rig(windows: windows, preferences: preferences)
        defer { adjust.close() }
        try adjust.drag(CGPoint(x: 27, y: 33), CGPoint(x: 205, y: 170))
        try adjust.key(0, characters: "a")
        XCTAssertEqual(adjust.view.selectedPixels, windows[0].frame)
        try adjust.drag(CGPoint(x: 300, y: 200), CGPoint(x: 330, y: 220))
        let empty = try Rig(preferences: preferences)
        defer { empty.close() }
        try empty.drag(CGPoint(x: 100, y: 100), CGPoint(x: 150, y: 150))
        try empty.key(0, characters: "a")
        XCTAssertEqual(empty.view.message, "Nothing to snap to near this selection.")

        for point in [CGPoint(x: 35, y: 30), CGPoint(x: 300, y: 250)] {
            try framed.move(point.x, point.y)
            try framed.click(point.x, point.y, .shift)
        }
        XCTAssertEqual(framed.picks.items.count, 2)
        try framed.key(6, .command, characters: "z")
        XCTAssertEqual(framed.picks.items.count, 1)
    }

    func testHoldingDSelectsTheWholeDisplayInWindowMode() throws {
        for startsInArea in [false, true] {
            let rig = try Rig(windows: windows, windowOnly: !startsInArea)
            defer { rig.close() }
            try rig.move(100, 100)
            if startsInArea { try rig.key(49, characters: " ") }
            try rig.key(2, characters: "d")
            XCTAssertEqual(rig.view.hoverTarget, CGRect(x: 0, y: 0, width: 400, height: 300))
            rig.view.keyUp(with: try Wave2.key(2, type: .keyUp, characters: "d"))
            XCTAssertEqual(rig.view.hoverTarget, windows[0].frame)
            try rig.key(2, characters: "d")
            try rig.click(100, 100)
            guard case .region(let region, _, _) = rig.results.last else { return XCTFail("Display captured") }
            XCTAssertEqual(region.pixels.size, CGSize(width: 400, height: 300))
            XCTAssertTrue(rig.view.bareRequested)
        }
    }

    func testShiftClickCombinesHoveredTargets() throws {
        let rig = try Rig(windows: windows, chain: chain)
        defer { rig.close() }
        for point in [CGPoint(x: 50, y: 50), CGPoint(x: 100, y: 100)] {
            try rig.move(point.x, point.y)
            try rig.click(point.x, point.y, .shift)
        }
        XCTAssertEqual(rig.picks.items.map(\.region.pixels), [chain[0], chain[1]])
        XCTAssertTrue(rig.results.isEmpty)
        try rig.key(36)
        guard case .regions(let output) = rig.results.last else { return XCTFail("Both captured") }
        XCTAssertEqual(output.count, 2)
    }

    func testOptionLatchesTheMagnifierAndShiftLocksASquare() throws {
        let rig = try Rig()
        defer { rig.close() }
        XCTAssertTrue(rig.view.magnifierOn)
        let option = try Wave2.key(58, .option, type: .flagsChanged)
        let released = try Wave2.key(58, type: .flagsChanged)
        rig.view.flagsChanged(with: option)
        rig.view.flagsChanged(with: released)
        XCTAssertFalse(rig.view.magnifierOn, "one tap latches it off")
        rig.view.flagsChanged(with: option)
        rig.view.flagsChanged(with: released)
        XCTAssertTrue(rig.view.magnifierOn)

        var preferences = SelectorPreferences.standard
        preferences.adjustSelection = true
        let adjust = try Rig(preferences: preferences)
        defer { adjust.close() }
        try adjust.drag(CGPoint(x: 20, y: 20), CGPoint(x: 120, y: 60), [], midway: .shift)
        XCTAssertEqual(adjust.view.selectedPixels, CGRect(x: 20, y: 20, width: 100, height: 100))
    }

    func testDoubleClickConfirmsAreaAndAllInOneAndEdgeClickHints() throws {
        var preferences = SelectorPreferences.standard
        preferences.adjustSelection = true
        // Area with adjustSelection: drag leaves pending selection, edge click hints, double-click confirms
        do {
            let rig = try Rig(command: .region, allInOne: false, preferences: preferences)
            defer { rig.close() }
            try rig.drag(CGPoint(x: 100, y: 120), CGPoint(x: 200, y: 200))
            XCTAssertTrue(rig.results.isEmpty)
            try rig.move(100, 160)
            try rig.click(100, 160)
            XCTAssertEqual(rig.view.message, "Nothing on screen to line that edge up with.")
            try rig.click(150, 160, clicks: 2)
            XCTAssertEqual(rig.results.count, 1, "Area")
        }
        // All-in-One: dragging ALWAYS auto-confirms (A-P0-2), while a restored selection confirms on double-click
        do {
            let rig = try Rig(command: .allInOne, allInOne: true, preferences: preferences)
            defer { rig.close() }
            try rig.drag(CGPoint(x: 100, y: 120), CGPoint(x: 200, y: 200))
            XCTAssertEqual(rig.results.count, 1, "All-in-One drag auto-confirms")
        }
        do {
            let rig = try Rig(command: .allInOne, allInOne: true, preferences: preferences)
            defer { rig.close() }
            rig.view.showProofSelection()
            try rig.click(rig.view.bounds.midX, rig.view.bounds.midY, clicks: 2)
            XCTAssertEqual(rig.results.count, 1, "All-in-One double-click confirms pending selection")
        }
        let elements = [CGRect(x: 90, y: 100, width: 130, height: 120)]
        let rig = try Rig(windows: [CaptureWindow(id: 1, frame: CGRect(x: 0, y: 0, width: 400, height: 300))],
                          preferences: preferences, chain: elements)
        defer { rig.close() }
        try rig.drag(CGPoint(x: 100, y: 120), CGPoint(x: 200, y: 200))
        try rig.move(100, 160)
        try rig.click(100, 160)
        XCTAssertEqual(rig.view.selectedPixels?.minX, 90, "the edge snaps to the element, not only the window")
    }

    func testCountdownRingSweepsCentersOnTheRegionAndCancelsOnEscape() async throws {
        XCTAssertEqual(CountdownRing.progress(total: 3, remaining: 3, fraction: 0), 0)
        XCTAssertEqual(CountdownRing.progress(total: 3, remaining: 2, fraction: 0.5), 0.5, accuracy: 0.001)
        let screen = try XCTUnwrap(NSScreen.main)
        let region = CGRect(x: screen.frame.minX + 100, y: screen.frame.minY + 120, width: 300, height: 200)
        let ring = CountdownRing(seconds: 5, over: region)
        XCTAssertEqual(ring.panel.frame.size, CGSize(width: 150, height: 150))
        XCTAssertEqual(ring.panel.frame.midX, region.midX, accuracy: 1)
        XCTAssertEqual(ring.panel.frame.midY, region.midY, accuracy: 1)
        XCTAssertTrue(ring.panel.ignoresMouseEvents)
        let task = Task { await ring.run() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(ring.panel.isVisible)
        ring.cancel()
        let elapsed = await task.value
        XCTAssertFalse(elapsed)
        XCTAssertFalse(ring.panel.isVisible)
    }

    func testWindowBackdropAddsPaddingAndASoftShadow() throws {
        XCTAssertEqual(Settings().windowCaptureAppearance.padding, 48)
        let white = try Wave2.image(100, 80) { _, _ in 255 }
        let result = try WindowCaptureAppearance(wallpaper: false, padding: 48).render(white, scale: 1, wallpaperURL: nil)
        XCTAssertEqual([result.width, result.height], [196, 176])
        let context = try XCTUnwrap(Images.context(result.width, result.height))
        context.draw(result, in: CGRect(x: 0, y: 0, width: result.width, height: result.height))
        let data = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        func alpha(_ x: Int, _ y: Int) -> Int { Int(data[y * context.bytesPerRow + x * 4 + 3]) }
        XCTAssertGreaterThan(alpha(98, 48 + 80 + 6), 20, "shadow below the window")
        XCTAssertGreaterThan(alpha(98, 48 + 80 + 6), alpha(98, 48 - 6), "cast downwards")
        XCTAssertLessThan(alpha(0, 0), 10)
        XCTAssertTrue(WinShotApp.wantsBackdrop(Settings(), explicit: false, bare: false))
        XCTAssertFalse(WinShotApp.wantsBackdrop(Settings(), explicit: false, bare: true))
        var off = Settings()
        off.windowWallpaper = false
        XCTAssertFalse(WinShotApp.wantsBackdrop(off, explicit: false, bare: false))
        XCTAssertTrue(WinShotApp.wantsBackdrop(off, explicit: true, bare: false))
    }
}

/// Screen colour picker parity.
@MainActor
final class Wave2ColorTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    private func view(_ results: @escaping (Selection) -> Void, confirmed: @escaping (Bool, Bool) -> Void = { _, _ in })
        throws -> (SelectorView, NSWindow) {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let image = try Wave2.color(200, 150) { _, _ in (255, 0, 0) }
        let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 200, height: 150),
                                display: FrozenDisplay(screen: screen, id: 4, image: image), color: true,
                                measure: false, windows: [], windowOnly: false, finish: results)
        view.confirmed = confirmed
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.mouseMoved(with: try Wave2.mouse(view, .mouseMoved, CGPoint(x: 100, y: 75)))
        return (view, window)
    }

    func testCommandShiftCPicksAndAsksForCMYK() throws {
        var picked: ScreenColor?
        var cmyk = false
        let (view, window) = try view({ if case .color(let color) = $0 { picked = color } }) { cmyk = $1 }
        defer { window.close() }
        view.keyDown(with: try Wave2.key(8, [.command, .shift], characters: "c"))
        XCTAssertEqual(picked?.hex, "#FF0000")
        XCTAssertTrue(cmyk)
    }

    func testOptionTogglesTheZoomDuringAPick() throws {
        let (view, window) = try view { _ in }
        defer { window.close() }
        let zoomed = try VisualProof.bitmap(view)
        view.flagsChanged(with: try Wave2.key(58, .option, type: .flagsChanged))
        view.flagsChanged(with: try Wave2.key(58, type: .flagsChanged))
        XCTAssertNotEqual(try VisualProof.bitmap(view), zoomed)
    }

    func testPickerSaysCopiedOpensOnThePickedScreenAndSurvivesACancelledRepick() throws {
        let screen = try XCTUnwrap(NSScreen.screens.last)
        var repicks = 0
        let color = ScreenColor(red: 255, green: 0, blue: 0)
        let picker = ColorPickerPanel(color: color, recent: [color], copy: { _ in }, copied: "#FF0000", screen: screen) {
            repicks += 1
        }
        let window = try XCTUnwrap(picker.window)
        defer { window.close() }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let all = views(try XCTUnwrap(window.contentView))
        XCTAssertTrue(all.compactMap { ($0 as? NSTextField)?.stringValue }.contains("Copied #FF0000"))
        XCTAssertTrue(screen.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)))
        window.orderFrontRegardless()
        try XCTUnwrap(all.compactMap { $0 as? ChromeButton }.first { $0.title == "New" }).performClick(nil)
        XCTAssertEqual(repicks, 1)
        XCTAssertFalse(window.isVisible)
        XCTAssertNotNil(window.contentView, "the result is kept for an abandoned pick")
    }
}

/// Scrolling capture: explicit start, live preview, pause, pacing, pointer gate, axis and time limit.
@MainActor
final class Wave2ScrollTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    /// A page taller (or wider) than its 200×160 viewport, scrolled by the capture or the test.
    @MainActor
    private final class Page {
        var offset = 0
        var grabs = 0
        var posts: [Int32] = []
        var inside = true
        let across: Bool
        private let content: CGImage

        init(across: Bool = false, start: Int = 0) throws {
            self.across = across
            offset = start
            content = try Wave2.image(across ? 1400 : 200, across ? 160 : 1400) { x, y in
                var hash = UInt32(truncatingIfNeeded: (x / 3) &* 73_856_093 ^ (y / 3) &* 19_349_663)
                hash ^= hash >> 13
                return UInt8(truncatingIfNeeded: hash &* 0x5bd1e995 >> 7)
            }
        }

        var source: ScrollSource {
            ScrollSource(image: { [unowned self] in
                grabs += 1
                return content.cropping(to: CGRect(x: across ? offset : 0, y: across ? 0 : offset, width: 200, height: 160))!
            }, isVisible: { true }, pointerInside: { [unowned self] in inside }, canAutoScroll: { true },
            post: { [unowned self] vertical, horizontal in
                let step = across ? horizontal : vertical
                posts.append(step)
                offset = max(0, min(1200, offset - Int(step)))
            })
        }
    }

    private var region: CGRect {
        let screen = NSScreen.screens[0].visibleFrame
        return CGRect(x: screen.minX + 300, y: screen.minY + 300, width: 200, height: 160)
    }

    private func capture(_ page: Page, direction: ScrollDirection? = .down, limit: Duration = .seconds(600)) -> ScrollingCapture {
        ScrollingCapture(source: page.source, rect: CGRect(x: 0, y: 0, width: 200, height: 160), region: region,
                         direction: direction, limit: limit)
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<150 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }

    func testNothingIsCapturedUntilStartAndTheChromeFramesTheRegion() async throws {
        let page = try Page()
        let session = capture(page)
        let run = Task { try await session.run() }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(page.grabs, 0)
        XCTAssertEqual(session.buttons.filter { !$0.value.isHidden }.keys.sorted(), ["cancel", "start"])
        let panel = try XCTUnwrap(session.panel)
        XCTAssertLessThanOrEqual(panel.frame.maxY, region.minY)
        let preview = try XCTUnwrap(session.previewPanel)
        XCTAssertEqual(preview.frame.minX, region.maxX + 14, accuracy: 1)
        XCTAssertFalse(preview.frame.intersects(region))
        let outline = NSApp.windows.compactMap { $0.contentView?.layer?.sublayers }.joined()
            .compactMap { $0 as? CAShapeLayer }.first { $0.name == "region-outline" }
        XCTAssertEqual(outline?.strokeColor, ShippedChrome.accent.cgColor)
        session.cancel()
        let output = try await run.value
        XCTAssertNil(output)
        XCTAssertNil(session.previewPanel)
    }

    func testThePreviewGrowsWithTheStitchAndDoneKeepsIt() async throws {
        let page = try Page()
        let session = capture(page)
        let run = Task { try await session.run() }
        try await Task.sleep(for: .milliseconds(100))
        session.start()
        XCTAssertEqual(session.buttons.filter { !$0.value.isHidden }.keys.sorted(), ["auto", "cancel", "done", "pause"])
        try await until { session.preview.extent == 160 }
        page.offset = 60
        try await until { session.preview.extent == 220 }
        page.offset = 120
        try await until { session.preview.extent == 280 }
        session.done()
        let image = try await run.value
        XCTAssertEqual(image?.height, 280)
    }

    func testPauseHoldsBothScrollingAndCapture() async throws {
        let page = try Page()
        let session = capture(page)
        let run = Task { try await session.run() }
        try await Task.sleep(for: .milliseconds(100))
        session.start(auto: true)
        try await until { !page.posts.isEmpty }
        session.togglePause()
        try await Task.sleep(for: .milliseconds(500))
        let held = (page.grabs, page.posts.count)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(page.grabs, held.0)
        XCTAssertEqual(page.posts.count, held.1)
        session.togglePause()
        try await until { page.posts.count > held.1 }
        session.cancel()
        _ = try await run.value
    }

    func testRapidRestartAndUnscrollablePane() async throws {
        let page = try Page(start: 1200)
        for _ in 0..<5 {
            let session = capture(page)
            let run = Task { try await session.run() }
            try await until { session.panel != nil }
            session.start(auto: true)
            XCTAssertNil(session.buttons["speed"])
            session.cancel()
            let result = try await run.value
            XCTAssertNil(result)
            XCTAssertNil(session.panel)
            XCTAssertNil(session.previewPanel)
        }
        let session = capture(page)
        let run = Task { try await session.run() }
        try await until { session.panel != nil }
        session.start(auto: true)
        try await until { !session.automatic }
        XCTAssertEqual(session.status.stringValue, "No movement · Try manual scrolling")
        session.done()
        let image = try await run.value
        XCTAssertEqual(image?.height, 160)
    }

    func testAutoScrollWaitsForThePointerAndStartsCalibrated() async throws {
        let page = try Page()
        page.inside = false
        let session = capture(page)
        let run = Task { try await session.run() }
        try await Task.sleep(for: .milliseconds(100))
        session.start(auto: true)
        try await until { session.status.stringValue == "Move the pointer over the region to keep scrolling" }
        XCTAssertTrue(page.posts.isEmpty)
        page.inside = true
        try await until { !page.posts.isEmpty }
        XCTAssertEqual(page.posts.first.map { abs($0) }, Int32(ScrollCalibration(extent: 160).step))
        session.cancel()
        _ = try await run.value
    }

    func testRunningOutOfTimeDeliversTheCaptureInsteadOfDroppingIt() async throws {
        let page = try Page()
        let session = capture(page, limit: .seconds(3))
        let run = Task { try await session.run() }
        try await Task.sleep(for: .milliseconds(100))
        session.start()
        try await until { session.preview.extent == 160 }
        page.offset = 60
        let image = try await run.value
        XCTAssertEqual(image?.height, 220)
    }

    func testTheAxisIsReadFromTheFirstMovementAndUpwardCaptureWorks() async throws {
        for (across, direction, moves) in [(true, ScrollDirection?.none, [0, 60]), (false, .none, [0, 60]),
                                           (false, .some(.up), [400, 340])] {
            let page = try Page(across: across, start: moves[0])
            let session = capture(page, direction: direction)
            let run = Task { try await session.run() }
            try await Task.sleep(for: .milliseconds(100))
            session.start()
            try await until { session.preview.extent == (across ? 200 : 160) || page.grabs > 1 }
            page.offset = moves[1]
            try await until { session.preview.extent == (across ? 260 : 220) }
            session.done()
            let image = try await run.value
            XCTAssertEqual(image.map { across ? $0.width : $0.height }, across ? 260 : 220)
        }
    }
}

@MainActor
final class Wave2RecordingSetupTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)

    func testArrowsMoveCommandResizesAndBracketsGrow() {
        let r = CGRect(x: 100, y: 100, width: 200, height: 100)
        func nudge(_ key: UInt16, shift: Bool = false, resize: Bool = false) -> CGRect? {
            RecordingSetupGeometry.nudged(r, key: key, shift: shift, resize: resize, bounds: bounds)
        }
        XCTAssertEqual(nudge(123), r.offsetBy(dx: -1, dy: 0))
        XCTAssertEqual(nudge(126, shift: true), r.offsetBy(dx: 0, dy: 10))
        // Command resizes from the bottom-right corner, so the top edge stays put.
        XCTAssertEqual(nudge(125, resize: true), CGRect(x: 100, y: 99, width: 200, height: 101))
        XCTAssertEqual(nudge(33), r.insetBy(dx: 1, dy: 1))
        XCTAssertEqual(nudge(30, shift: true), r.insetBy(dx: -10, dy: -10))
        XCTAssertNil(nudge(0))
        XCTAssertEqual(RecordingSetupGeometry.nudged(CGRect(x: 0, y: 0, width: 50, height: 50), key: 123,
                                                     shift: true, resize: false, bounds: bounds),
                       CGRect(x: 0, y: 0, width: 50, height: 50))
    }

    func testAspectPresetReshapesAboutTheCentreAndStaysOnScreen() {
        let wide = CGRect(x: 100, y: 200, width: 400, height: 100)
        XCTAssertEqual(RecordingSetupGeometry.apply(1, to: wide, in: bounds), CGRect(x: 100, y: 50, width: 400, height: 400))
        let tall = RecordingSetupGeometry.apply(9.0 / 16, to: CGRect(x: 0, y: 0, width: 700, height: 300), in: bounds)
        XCTAssertEqual(tall.width / tall.height, 9.0 / 16, accuracy: 0.01)
        XCTAssertTrue(bounds.contains(tall))
    }

    func testSourceRectFollowsTheEditedRegion() {
        let source = CGRect(x: 10, y: 20, width: 100, height: 80)
        let old = CGRect(x: 10, y: 500, width: 100, height: 80)
        let new = CGRect(x: 30, y: 480, width: 150, height: 90)
        XCTAssertEqual(RecordingSetupGeometry.sourceRect(source, from: old, to: new),
                       CGRect(x: 30, y: 30, width: 150, height: 90))
    }

    func testRegionDragsByHandleAndBodyAndDoubleClickStarts() throws {
        var starts = 0
        let view = RecordingRegionView(screen: bounds, region: CGRect(x: 100, y: 100, width: 200, height: 100))
        view.confirm = { starts += 1 }
        func drag(_ from: CGPoint, _ to: CGPoint) throws {
            view.mouseDown(with: try Wave2.mouse(view, .leftMouseDown, from, []))
            view.mouseDragged(with: try Wave2.mouse(view, .leftMouseDragged, to, []))
            view.mouseUp(with: try Wave2.mouse(view, .leftMouseUp, to, []))
        }
        try drag(CGPoint(x: 300, y: 200), CGPoint(x: 350, y: 240))
        XCTAssertEqual(view.region, CGRect(x: 100, y: 100, width: 250, height: 140))
        try drag(CGPoint(x: 200, y: 150), CGPoint(x: 220, y: 130))
        XCTAssertEqual(view.region, CGRect(x: 120, y: 80, width: 250, height: 140))
        try drag(CGPoint(x: 500, y: 300), CGPoint(x: 600, y: 400))
        XCTAssertEqual(view.region, CGRect(x: 500, y: 300, width: 100, height: 100))
        view.mouseDown(with: try Wave2.mouse(view, .leftMouseDown, CGPoint(x: 550, y: 350), [], clicks: 2))
        XCTAssertEqual(starts, 1)
    }

    func testRegionKeysRatioLockAndSnap() throws {
        let view = RecordingRegionView(screen: bounds, region: CGRect(x: 100, y: 100, width: 200, height: 100))
        view.ratio = 2
        view.mouseDown(with: try Wave2.mouse(view, .leftMouseDown, CGPoint(x: 300, y: 200), []))
        view.mouseDragged(with: try Wave2.mouse(view, .leftMouseDragged, CGPoint(x: 500, y: 210), []))
        view.mouseUp(with: try Wave2.mouse(view, .leftMouseUp, CGPoint(x: 500, y: 210), []))
        XCTAssertEqual(view.region, CGRect(x: 100, y: 100, width: 400, height: 200))
        view.ratio = nil
        view.snapRects = { [CGRect(x: 90, y: 90, width: 430, height: 230)] }
        XCTAssertTrue(view.handle(try Wave2.key(0, [], characters: "a")))
        XCTAssertEqual(view.region, CGRect(x: 90, y: 90, width: 430, height: 230))
        XCTAssertTrue(view.handle(try Wave2.key(123, [])))
        XCTAssertEqual(view.region.minX, 89)
    }

    func testChoosingAnAspectResizesTheRegionOnScreen() throws {
        let choice = RecordingChoice(pixels: CGSize(width: 800, height: 400), defaults: .standard, preferGIF: false,
                                     region: CGRect(x: 200, y: 300, width: 400, height: 200),
                                     screen: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        defer { choice.close() }
        let editor = try XCTUnwrap(choice.editor)
        XCTAssertEqual(editor.region, CGRect(x: 200, y: 300, width: 400, height: 200))
        choice.select(ratio: 1)
        XCTAssertEqual(editor.region, CGRect(x: 200, y: 200, width: 400, height: 400))
        XCTAssertEqual(choice.dimensionsText, "800 × 800 px")
    }

    func testSavedAspectIsVisibleAsSoonAsSetupOpens() throws {
        var defaults = RecordingOptions.standard
        defaults.ratio = 1
        let choice = RecordingChoice(pixels: CGSize(width: 400, height: 200), defaults: defaults, preferGIF: false,
                                     region: CGRect(x: 200, y: 300, width: 400, height: 200),
                                     screen: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        defer { choice.close() }
        XCTAssertEqual(try XCTUnwrap(choice.editor).region, CGRect(x: 200, y: 200, width: 400, height: 400))
    }

    func testKeystrokeNames() {
        let named: [(UInt16, String)] = [(36, "Return"), (76, "Return"), (53, "Esc"), (48, "Tab"), (49, "Space"),
            (123, "←"), (124, "→"), (125, "↓"), (126, "↑"), (122, "F1"), (111, "F12"), (51, "Delete"),
            (117, "Forward Delete"), (115, "Home"), (119, "End"), (116, "PgUp"), (121, "PgDn")]
        for (code, name) in named { XCTAssertEqual(KeystrokeName.name(keyCode: code, characters: "x"), name) }
        XCTAssertEqual(KeystrokeName.name(keyCode: 0, characters: "a"), "A")
        XCTAssertEqual(KeystrokeName.name(keyCode: 44, characters: "/"), "/")
        XCTAssertNil(KeystrokeName.name(keyCode: 0, characters: ""))
    }

    func testLiveOverlayShowsRipplesAndKeys() throws {
        let overlay = RecordingLiveOverlay(area: CGRect(x: 100, y: 100, width: 300, height: 200))
        defer { overlay.close() }
        XCTAssertTrue(overlay.panel.ignoresMouseEvents)
        overlay.click(CGPoint(x: 150, y: 150))
        overlay.keys(try XCTUnwrap(Wave2.image(220, 54, gray: { _, _ in 0 })), position: .bottomCenter)
        let names = overlay.layerNames
        XCTAssertTrue(names.contains("ripple"))
        XCTAssertTrue(names.contains("keys"))
    }

    func testControlBarSitsUnderTheRegionAndShowsSaving() {
        let work = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let size = CGSize(width: 238, height: 40)
        XCTAssertEqual(RecordingPlacement.origin(near: CGRect(x: 400, y: 300, width: 400, height: 200), size: size, in: work),
                       CGPoint(x: 481, y: 248))
        XCTAssertEqual(RecordingPlacement.origin(near: CGRect(x: 400, y: 10, width: 400, height: 200), size: size, in: work),
                       CGPoint(x: 481, y: 222))
        XCTAssertEqual(RecordingPlacement.origin(near: work, size: size, in: work), CGPoint(x: 681, y: 12))
        let panel = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:01"), pause: {}, restart: {},
                                              stop: {}, discard: {})
        RecordingPanel.showSaving(on: panel)
        let bar = panel.contentView as? RecordingControlBarView
        XCTAssertEqual(bar?.isSaving, true)
        XCTAssertEqual(bar?.savingStateText, "Saving…")
        XCTAssertEqual(bar?.accessibilityLabel(), "Saving the recording")
        XCTAssertEqual(bar?.actionableButtons.allSatisfy(\.isHidden), true)
    }

    func testRecordingSurvivesMissingInputMonitoringAndAsksBeforeLosingATake() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1",
                          "Requires a desktop session with Screen Recording access.")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = WinShotApp(startup: StartupContext(enabled: false), store: LocalStore(directory: directory),
                             pasteboard: NSPasteboard(name: .init("winshot-test-\(UUID().uuidString)")))
        app.listenAccess = { false }
        var asked: [String] = []
        var answer = false
        app.confirmTakeLoss = { asked.append($0); return answer }
        let content = try await ScreenCapture.shareable()
        let filter = ScreenCapture.filter(try XCTUnwrap(content.displays.first), content: content)
        var options = RecordingOptions.standard
        options.shortcutOverlay = true
        let before = Set(NSApp.windows)
        try await app.startRecord(filter: filter, rect: CGRect(x: 0, y: 0, width: 200, height: 120),
                                  options: options, gif: false, screenRegion: CGRect(x: 100, y: 100, width: 200, height: 120))
        XCTAssertTrue(app.isRecording)
        let hud = try XCTUnwrap(NSApp.windows.first {
            !before.contains($0) && $0.isVisible && $0.title == "Recording"
        })
        func press(_ title: String) throws {
            let buttons = hud.contentView?.subviews.compactMap { $0 as? ChromeButton } ?? []
            try XCTUnwrap(buttons.first { $0.title == title }).performClick(nil)
        }
        try press("Restart")
        try await Task.sleep(for: .milliseconds(200))
        try press("Discard")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked, ["Restart", "Discard"])
        XCTAssertTrue(app.isRecording)
        answer = true
        try press("Discard")
        for _ in 0..<100 where app.isRecording { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(app.isRecording)
    }

    func testRecordingLeavesOutWinShotWindowsThatDidNotExistYet() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1",
                          "Requires a desktop session with Screen Recording access.")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalStore(directory: directory)
        var settings = Settings()
        settings.keepHistory = false
        settings.showRecordingControls = false
        settings.recordingAfter = []
        try store.write(settings, as: "settings.json")
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store)
        let screen = try XCTUnwrap(NSScreen.main)
        let id = try XCTUnwrap(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).uint32Value
        let content = try await ScreenCapture.shareable()
        let display = try XCTUnwrap(content.displays.first { $0.displayID == id })
        // What the filter looks like when WinShot had no window to be listed by.
        let stale = SCContentFilter(display: display, excludingWindows: [])
        let region = CGRect(x: screen.frame.minX + 200, y: screen.frame.minY + 200, width: 240, height: 160)
        var options = RecordingOptions.standard
        options.clicks = true
        try await app.startRecord(filter: stale, rect: CGRect(x: 200, y: screen.frame.height - 360, width: 240, height: 160),
                                  options: options, gif: false, screenRegion: region, display: id)
        let panel = NSPanel(contentRect: region, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.backgroundColor = .red
        panel.hidesOnDeactivate = false
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(700))
        try await app.endRecord(discard: false, gif: false)
        let recordings = directory.appendingPathComponent("Recordings")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: recordings, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "mp4" })
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        let length = try await AVURLAsset(url: file).load(.duration)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = try await generator.image(at: CMTime(seconds: length.seconds - 0.1, preferredTimescale: 600)).image
        XCTAssertGreaterThan(length.seconds, 0.6)
        let middle = try XCTUnwrap(ScreenColor.sample(frame, x: frame.width / 2, y: frame.height / 2))
        XCTAssertFalse(middle.red > 200 && middle.green < 80 && middle.blue < 80, "A WinShot window was recorded.")
    }

    func testRecordedRegionIsMarkedEvenWithoutDimming() {
        let dimming = RecordingDimming()
        let area = CGRect(x: 100, y: 100, width: 300, height: 200)
        dimming.show(outside: area, shade: 0, outline: RecordingDimming.marker)
        defer { dimming.close(immediate: true) }
        let outlines = NSApp.windows.filter(\.isVisible)
            .flatMap { $0.contentView?.layer?.sublayers ?? [] }.filter { $0.name == "region-outline" }
        XCTAssertFalse(outlines.isEmpty)
    }
}

@MainActor
final class Wave2MediaTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("wave2-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    /// Forty frames at 20 FPS whose grey level names the frame, with one keyframe at the start.
    private func movie(_ name: String = "Clip.mp4") async throws -> URL {
        let url = folder.appendingPathComponent(name)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 1000, AVVideoAllowFrameReorderingKey: false]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 96
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<40 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 160, 96, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(20 + index * 5), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 20)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func gif(_ frames: Int = 6) throws -> URL {
        let url = folder.appendingPathComponent("Loop.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "com.compuserve.gif" as CFString, frames, nil))
        for index in 0..<frames {
            let frame = try Wave2.image(64, 40, gray: { _, _ in UInt8(30 + index * 30) })
            CGImageDestinationAddImage(destination, frame, [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: 0.1
            ]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        (root as? T).map { [$0] } ?? [] + root.subviews.flatMap { views($0, type) }
    }

    private func popup(_ root: NSView, _ label: String) throws -> NSPopUpButton {
        try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.accessibilityLabel() == label }, label)
    }

    private func text(_ root: NSView, _ contains: String) throws -> NSTextField {
        try XCTUnwrap(views(root, NSTextField.self).first { $0.stringValue.contains(contains) }, contains)
    }

    private func open(_ url: URL, gif: Bool, choose: @escaping @MainActor (NSSavePanel) -> URL? = { _ in nil })
        async throws -> (MediaEditor, NSView, MediaTimeline) {
        let editor = MediaEditor(url: url, gif: gif, settingsStore: LocalStore(directory: folder),
                                 chooseDestination: choose) { XCTFail($0.localizedDescription) }
        let root = try XCTUnwrap(editor.window?.contentView)
        let timeline = try XCTUnwrap(views(root, MediaTimeline.self).first)
        for _ in 0..<150 where timeline.duration == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
        return (editor, root, timeline)
    }

    private func press(_ title: String, in root: NSView) throws {
        try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == title }, title).performClick(nil)
    }

    private func waitForExport(_ root: NSView) async throws {
        let cancel = try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == "Cancel export" })
        for _ in 0..<400 where !cancel.isHidden { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(cancel.isHidden)
    }

    private func shade(_ url: URL, at seconds: Double) async throws -> Double {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        return Double(try XCTUnwrap(ScreenColor.sample(image, x: 80, y: 48)).red)
    }

    func testTimecodesShowMilliseconds() {
        XCTAssertEqual(MediaEditor.clock(1.25), "0:01.250")
        XCTAssertEqual(MediaEditor.clock(75.0004), "1:15.000")
        XCTAssertEqual(MediaEditor.clock(0), "0:00.000")
    }

    func testTrimIsFrameAccurateBetweenKeyframesAndReportsProgress() async throws {
        let source = try await movie()
        let (editor, root, timeline) = try await open(source, gif: false)
        defer { editor.close() }
        timeline.trim?(0.55, true)
        timeline.trim?(1.55, false)
        XCTAssertNotNil(try text(root, "In 0:00.550"))
        let bar = try XCTUnwrap(views(root, NSProgressIndicator.self).first { $0.accessibilityLabel() == "Export progress" })
        XCTAssertTrue(bar.isHidden)
        try press("Trim only", in: root)
        XCTAssertFalse(bar.isHidden)
        try await waitForExport(root)
        XCTAssertTrue(bar.isHidden)
        XCTAssertEqual(bar.doubleValue, 1, accuracy: 0.001)
        let output = folder.appendingPathComponent("Clip-trimmed.mp4")
        let duration = try await AVURLAsset(url: output).load(.duration).seconds
        XCTAssertEqual(duration, 1, accuracy: 0.051)
        // Frame 11 starts at 0.55 s; a keyframe cut would have started back at frame 0.
        let first = try await shade(output, at: 0)
        let wanted = try await shade(source, at: 0.56)
        let start = try await shade(source, at: 0)
        XCTAssertEqual(first, wanted, accuracy: 4)
        XCTAssertGreaterThan(wanted - start, 30)
    }

    func testBesideTheOriginalSavesWithoutAskingAndNeverOverwrites() async throws {
        let source = try await movie()
        let (editor, root, _) = try await open(source, gif: false) { _ in XCTFail("No dialog expected"); return nil }
        defer { editor.close() }
        try press("Convert", in: root)
        try await waitForExport(root)
        try press("Convert", in: root)
        try await waitForExport(root)
        for name in ["Clip-trimmed.mp4", "Clip-trimmed 2.mp4"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path), name)
        }
    }

    func testAFileThatAppearsDuringADirectSaveIsKept() async throws {
        let source = try await movie()
        let (editor, root, _) = try await open(source, gif: false) { _ in XCTFail("No dialog expected"); return nil }
        defer { editor.close() }
        try press("Convert", in: root)
        // The export has not had a turn yet, so this lands while it is running.
        let arrived = folder.appendingPathComponent("Clip-trimmed.mp4")
        try Data("theirs".utf8).write(to: arrived)
        try await waitForExport(root)
        XCTAssertEqual(try Data(contentsOf: arrived), Data("theirs".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Clip-trimmed 2.mp4").path))
    }

    func testReplaceConfirmedInTheSavePanelOverwritesTheFile() async throws {
        let source = try await movie()
        let target = folder.appendingPathComponent("Existing.mp4")
        try Data("old".utf8).write(to: target)
        let (editor, root, _) = try await open(source, gif: false) { _ in target }
        defer { editor.close() }
        try popup(root, "Save to").selectItem(withTitle: "Save as…")
        try press("Convert", in: root)
        try await waitForExport(root)
        let duration = try await AVURLAsset(url: target).load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.1)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".winshot-export-") })
    }

    func testGIFExportAlsoReplacesAConfirmedFile() async throws {
        let target = folder.appendingPathComponent("Existing.gif")
        try Data("old".utf8).write(to: target)
        let (editor, root, _) = try await open(try gif(), gif: true) { _ in target }
        defer { editor.close() }
        try press("Save GIF", in: root)
        try await waitForExport(root)
        // Six 0.1 s frames resampled at 20 FPS.
        XCTAssertEqual(try GIFSource(url: target).count, 12)
    }

    func testEstimateAndBitrateFollowResolutionQualityAndFPS() async throws {
        let high = MediaTools.videoBitrate(quality: 0, width: 1280, height: 720, fps: 30)
        XCTAssertEqual(high, 4_000_000)
        XCTAssertEqual(MediaTools.videoBitrate(quality: 2, width: 1280, height: 720, fps: 30), 1_000_000)
        XCTAssertEqual(MediaTools.videoBitrate(quality: 0, width: 640, height: 360, fps: 30), 1_000_000)
        XCTAssertEqual(MediaTools.videoBitrate(quality: 0, width: 1280, height: 720, fps: 15), 2_000_000)
        let (editor, root, _) = try await open(try await movie(), gif: false)
        defer { editor.close() }
        let summary = try text(root, "Duration")
        let before = summary.stringValue
        let quality = try popup(root, "Quality")
        quality.selectItem(withTitle: "Low")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(quality.action), to: quality.target, from: quality))
        XCTAssertNotEqual(summary.stringValue, before)
    }

    func testShiftArrowStepsFiveVideoFrames() async throws {
        let (editor, root, timeline) = try await open(try await movie(), gif: false)
        defer { editor.close() }
        editor.window?.keyDown(with: try Wave2.key(124, [.shift]))
        XCTAssertEqual(timeline.playhead, 0.5, accuracy: 0.001)
        XCTAssertNotNil(try text(root, "0:00.500 / 0:02.000"))
        editor.window?.keyDown(with: try Wave2.key(123, []))
        XCTAssertEqual(timeline.playhead, 0.45, accuracy: 0.001)
    }

    func testGIFEditorCountsFramesTrimsByFrameAndUsesPresets() async throws {
        let (editor, root, timeline) = try await open(try gif(), gif: true)
        defer { editor.close() }
        XCTAssertEqual(try popup(root, "Size").itemTitles, ["Original", "1280", "960", "800", "640", "480"])
        XCTAssertEqual(try popup(root, "FPS").itemTitles, ["Source", "5", "10", "12", "15", "20", "24", "25", "30", "50"])
        XCTAssertEqual(try popup(root, "Speed").itemTitles, ["0.5×", "0.75×", "1×", "1.25×", "1.5×", "2×"])
        XCTAssertEqual(try popup(root, "Quality").itemTitles, ["High", "Medium", "Low"])
        XCTAssertFalse(views(root, NSTextField.self).contains { $0.isEditable && !$0.isHidden && ["Resize", "FPS", "Speed"].contains($0.accessibilityLabel() ?? "") })
        let counter = try text(root, "Frame 1 / 6")
        let window = try XCTUnwrap(editor.window)
        window.keyDown(with: try Wave2.key(124, []))
        XCTAssertEqual(counter.stringValue, "Frame 2 / 6")
        window.keyDown(with: try Wave2.key(34, [], characters: "i"))
        window.keyDown(with: try Wave2.key(124, []))
        window.keyDown(with: try Wave2.key(124, []))
        window.keyDown(with: try Wave2.key(31, [], characters: "o"))
        XCTAssertEqual(timeline.lower, 0.1, accuracy: 0.001)
        let fields = views(root, NSTextField.self)
        let inField = try XCTUnwrap(fields.first { $0.accessibilityLabel() == "In frame" })
        let outField = try XCTUnwrap(fields.first { $0.accessibilityLabel() == "Out frame" })
        XCTAssertEqual(inField.stringValue, "2")
        XCTAssertEqual(outField.stringValue, "4")
        window.keyDown(with: try Wave2.key(115, []))
        XCTAssertEqual(counter.stringValue, "Frame 2 / 6")
        window.keyDown(with: try Wave2.key(119, []))
        XCTAssertEqual(counter.stringValue, "Frame 4 / 6")
        outField.stringValue = "5"
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(outField.action), to: outField.target, from: outField))
        XCTAssertEqual(timeline.upper, 0.4, accuracy: 0.001)
        XCTAssertNotNil(try text(root, "640 × 400  ·  20 FPS"))
    }
}

/// Event and image fixtures shared by the Wave 2 suites.
@MainActor
/// Faults the proof pictures showed.
final class Wave2ProofFindingTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    @MainActor
    func testMeasureDrawsNoLoupeWhenTheMagnifierSettingIsOff() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let image = try Wave2.image(400, 300) { _, _ in 255 }
        func shot(magnifier: Bool) throws -> Data {
            let overlay = MeasurementOverlay(tolerance: 30, magnifier: magnifier) { _ in }
            let view = MeasurementView(frame: CGRect(x: 0, y: 0, width: 400, height: 300),
                                       display: FrozenDisplay(screen: screen, id: 1, image: image), overlay: overlay)
            let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            view.mouseMoved(with: try Wave2.mouse(view, .mouseMoved, CGPoint(x: 100, y: 80)))
            return try VisualProof.bitmap(view, scale: 1)
        }
        XCTAssertNotEqual(try shot(magnifier: true), try shot(magnifier: false))
    }

    @MainActor
    func testStitchedPreviewHasNoLinesBetweenItsSlices() throws {
        let page = try Wave2.image(204, 359) { x, y in
            if (80..<124).contains(x) { return 255 }
            let hash = UInt64(y * 131 + x * 17 + 9) &* 0x9E3779B97F4A7C15
            return UInt8(truncatingIfNeeded: hash ^ (hash >> 29))
        }
        func strip(_ y: Int) throws -> CGImage {
            try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: y, width: 204, height: 100)))
        }
        let preview = ScrollPreviewView(frame: CGRect(x: 0, y: 0, width: 204, height: 252))
        let first = try strip(0)
        let stitcher = ScrollStitcher(first, direction: .down)
        preview.begin(first, horizontal: false)
        for i in 1...7 {
            XCTAssertEqual(try stitcher.track(strip(i * 37)), .moved(37))
            preview.advance(37)
            preview.show(try XCTUnwrap(stitcher.preview()))
        }
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try VisualProof.bitmap(preview, scale: 1)))
        // 359 rows of page shown 252 tall, centred: stay inside the picture and off its edges.
        let dirty = (2..<250).filter { (rep.colorAt(x: 102, y: $0)?.redComponent ?? 0) < 0.99 }
        XCTAssertEqual(dirty, [])
    }

    @MainActor
    func testCropToolShowsItsBarWithAShapeSelected() throws {
        let window = AnnotationEditor.makeWindow()
        defer { window.close() }
        let source = try Wave2.image(400, 300) { _, _ in 255 }
        let editor = AnnotationEditor(project: Project(source: source, marks: [
            Mark(fields: ["type": "rectangle", "rect": [80, 60, 160, 90], "color": "#E34B62", "thickness": 4])
        ]), window: window, pin: { _ in }, report: { _ in })
        let canvas = try XCTUnwrap(window.scroller.documentView as? EditorCanvas)
        window.contentView?.layoutSubtreeIfNeeded()
        let edge = canvas.displayRect(CGRect(x: 80, y: 100, width: 0, height: 0)).origin
        canvas.mouseDown(with: try Wave2.mouse(canvas, .leftMouseDown, edge))
        canvas.mouseUp(with: try Wave2.mouse(canvas, .leftMouseUp, edge))
        XCTAssertEqual(canvas.selected, [0])
        canvas.currentTool = .crop
        XCTAssertTrue(canvas.selected.isEmpty)
        func titles(_ view: NSView) -> [String] {
            ((view as? NSButton).map { [$0.title] } ?? []) + view.subviews.flatMap(titles)
        }
        XCTAssertTrue(titles(try XCTUnwrap(window.contentView)).contains("Apply crop"))
        withExtendedLifetime(editor) {}
    }
}

enum Wave2 {
    static func image(_ width: Int, _ height: Int, gray: (Int, Int) -> UInt8) throws -> CGImage {
        try color(width, height) { x, y in let value = gray(x, y); return (value, value, value) }
    }

    static func color(_ width: Int, _ height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        let data = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        for y in 0..<height {
            for x in 0..<width {
                let at = y * context.bytesPerRow + x * 4
                (data[at], data[at + 1], data[at + 2]) = pixel(x, y)
                data[at + 3] = 255
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    static func mouse(_ view: NSView, _ type: NSEvent.EventType, _ point: CGPoint,
                      _ flags: NSEvent.ModifierFlags = [], clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: flags,
            timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0,
            clickCount: clicks, pressure: 1))
    }

    static func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], type: NSEvent.EventType = .keyDown,
                    characters: String = "") throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
    }

    /// One wheel notch; positive is "away from the user".
    static func wheel(_ notches: Int32) throws -> NSEvent {
        // The live session's Shift state can turn a vertical notch into a horizontal one.
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
                                          wheel1: notches, wheel2: 0, wheel3: 0))
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    static func render(_ view: NSView, scale: CGFloat = 1) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(Int(view.bounds.width * scale), Int(view.bounds.height * scale)))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: 0, y: view.bounds.height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        view.draw(view.bounds)
        return try XCTUnwrap(context.makeImage())
    }
}
