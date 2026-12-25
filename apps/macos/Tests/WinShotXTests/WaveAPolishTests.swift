import AppKit
import XCTest
@testable import WinShotX

/// Wave A polish: display picker card, window-capture fallback backdrop, colour results window
/// and the display-clock countdown ring.
@MainActor
final class WaveAPolishTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }

    private let twoDisplays = [
        DisplayPickerDescriptor(width: 2560, height: 1440, isPrimary: true),
        DisplayPickerDescriptor(width: 1920, height: 1080)
    ]

    private func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { views($0, type) }
    }

    private func key(_ code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                       context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                                       keyCode: code))
    }

    private func pixels(_ png: Data) throws -> NSBitmapImageRep {
        try XCTUnwrap(NSBitmapImageRep(data: png))
    }

    private func rgb(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> (Int, Int, Int) {
        let color = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return (Int((color.redComponent * 255).rounded()), Int((color.greenComponent * 255).rounded()),
                Int((color.blueComponent * 255).rounded()))
    }

    // MARK: Display picker

    func testDisplayPickerLabelsAndButtonTitles() {
        XCTAssertEqual(DisplayPickerModel.label(index: 0, display: twoDisplays[0]), "Display 1 · primary · 2560×1440")
        XCTAssertEqual(DisplayPickerModel.label(index: 1, display: twoDisplays[1]), "Display 2 · 1920×1080")
        let capture = DisplayPickerModel(displays: twoDisplays, intent: .capture)
        XCTAssertEqual(capture.title, "Choose displays to capture")
        XCTAssertEqual(capture.confirmTitle, "Capture")
        XCTAssertEqual(capture.allTitle, "Capture all displays")
        let record = DisplayPickerModel(displays: twoDisplays, intent: .record)
        XCTAssertEqual(record.title, "Choose displays to record")
        XCTAssertEqual(record.confirmTitle, "Record")
        XCTAssertEqual(record.allTitle, "Record all displays")
    }

    func testDisplayPickerStartsEmptyAndTogglesMultipleDisplays() {
        let model = DisplayPickerModel(displays: twoDisplays, intent: .capture)
        var outcomes: [DisplayPickerModel.Outcome] = []
        model.onFinish = { outcomes.append($0) }
        XCTAssertTrue(model.selected.isEmpty)
        XCTAssertFalse(model.canConfirm)
        model.confirm()
        XCTAssertTrue(outcomes.isEmpty, "nothing chosen yet, so Return does nothing")
        model.toggle(1)
        model.toggle(0)
        XCTAssertEqual(model.selected, [0, 1])
        model.toggle(0)
        XCTAssertEqual(model.selected, [1])
        model.toggle(1)
        XCTAssertFalse(model.canConfirm)
        model.toggle(0)
        model.toggle(1)
        model.confirm()
        model.chooseAll()
        model.cancel()
        XCTAssertEqual(outcomes, [.chosen([0, 1]), .chosen([0, 1]), .cancelled])
    }

    func testSingleChoicePickerStartsOnThePrimaryAndReplacesTheChoice() throws {
        let model = DisplayPickerModel(displays: [twoDisplays[1], twoDisplays[0]], intent: .record, allowsMultiple: false)
        XCTAssertEqual(model.selected, [1], "the primary display")
        model.toggle(0)
        XCTAssertEqual(model.selected, [0])
        let card = DisplayPickerCardView(model: model)
        XCTAssertNil(card.allButton, "a one-display caller has no capture-all button")
        XCTAssertEqual(card.rows.count, 2)
    }

    func testDisplayPickerCardRowsToggleAndKeysConfirmOrCancel() throws {
        let model = DisplayPickerModel(displays: twoDisplays, intent: .record)
        let card = DisplayPickerCardView(model: model)
        var outcomes: [DisplayPickerModel.Outcome] = []
        model.onFinish = { outcomes.append($0) }
        XCTAssertEqual(card.rows.map(\.title), ["Display 1 · primary · 2560×1440", "Display 2 · 1920×1080"])
        XCTAssertEqual(card.allButton?.title, "Record all displays")
        XCTAssertEqual(card.confirmButton.title, "Record")
        XCTAssertEqual(card.cancelButton.title, "Cancel")
        XCTAssertEqual(card.titleLabel.stringValue, "Choose displays to record")
        XCTAssertFalse(card.confirmButton.isEnabled)
        XCTAssertTrue(try card.handleKey(key(36)) , "Return is handled")
        XCTAssertTrue(outcomes.isEmpty)
        card.rows[1].performClick(nil)
        XCTAssertEqual(model.selected, [1])
        XCTAssertTrue(card.confirmButton.isEnabled)
        XCTAssertEqual(card.rows[1].face, ShippedChrome.primary)
        XCTAssertEqual(card.rows[0].face, ShippedChrome.raised)
        card.rows[1].performClick(nil)
        XCTAssertEqual(card.rows[1].face, ShippedChrome.raised)
        card.rows[0].performClick(nil)
        XCTAssertTrue(try card.handleKey(key(36)))
        XCTAssertFalse(try card.handleKey(key(0)))
        XCTAssertTrue(try card.handleKey(key(53)))
        card.allButton?.performClick(nil)
        XCTAssertEqual(outcomes, [.chosen([0]), .cancelled, .chosen([0, 1])])
        let panel = DisplayPickerPresenter.panel(for: card)
        defer { panel.dismissSurface() }
        XCTAssertTrue(panel.styleMask.contains(.borderless))
        XCTAssertFalse(panel.hasTitleBar(), "frameless")
        XCTAssertEqual(panel.frame.size, card.frame.size)
    }

    func testChoosingOneDisplaySkipsTheCard() async throws {
        let only = try await ScreenCapture.chooseDisplays([DisplayPickerDescriptor(width: 100, height: 50, isPrimary: true)],
                                                          forRecording: false)
        XCTAssertEqual(only, [0])
    }

    // MARK: Window capture fallback backdrop

    func testWallpaperWithoutAnImageFillsThePaddingWithTheDiagonalGradient() throws {
        let window = try XCTUnwrap(Images.context(200, 120)).makeImageFilled(red: 255, green: 255, blue: 255)
        let result = try WindowCaptureAppearance(wallpaper: true, padding: 48)
            .render(window, scale: 1, wallpaperURL: nil, wallpaperImage: nil)
        XCTAssertEqual(result.width, 296)
        XCTAssertEqual(result.height, 216)
        let topLeft = try XCTUnwrap(ScreenColor.sample(result, x: 0, y: 0))
        let bottomRight = try XCTUnwrap(ScreenColor.sample(result, x: result.width - 1, y: result.height - 1))
        let topRight = try XCTUnwrap(ScreenColor.sample(result, x: result.width - 1, y: 0))
        let bottomLeft = try XCTUnwrap(ScreenColor.sample(result, x: 0, y: result.height - 1))
        func near(_ color: ScreenColor, _ red: Int, _ green: Int, _ blue: Int) -> Bool {
            abs(Int(color.red) - red) <= 3 && abs(Int(color.green) - green) <= 3 && abs(Int(color.blue) - blue) <= 3
        }
        XCTAssertTrue(near(topLeft, 0x32, 0x32, 0x36), "Elevated at the top-left: \(topLeft.hex)")
        XCTAssertTrue(near(bottomRight, 0x1C, 0x1C, 0x1E), "WindowBg at the bottom-right: \(bottomRight.hex)")
        XCTAssertNotEqual(topLeft, bottomRight)
        XCTAssertGreaterThan(topLeft.red, bottomRight.red)
        // The 45° line runs top-left to bottom-right, so the other two corners sit between.
        XCTAssertGreaterThan(topRight.red, bottomRight.red)
        XCTAssertLessThan(topRight.red, topLeft.red)
        XCTAssertGreaterThan(bottomLeft.red, bottomRight.red)
        XCTAssertLessThan(bottomLeft.red, topLeft.red)
        // Opaque, never the transparent border it used to leave.
        let rep = NSBitmapImageRep(cgImage: result)
        XCTAssertEqual(try XCTUnwrap(rep.colorAt(x: 4, y: 4)).alphaComponent, 1, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(rep.colorAt(x: 290, y: 210)).alphaComponent, 1, accuracy: 0.001)
    }

    func testPlainPaddingWithoutWallpaperStaysTransparent() throws {
        let window = try XCTUnwrap(Images.context(40, 40)).makeImageFilled(red: 255, green: 255, blue: 255)
        let result = try WindowCaptureAppearance(wallpaper: false, padding: 24)
            .render(window, scale: 1, wallpaperURL: nil)
        let rep = NSBitmapImageRep(cgImage: result)
        XCTAssertEqual(try XCTUnwrap(rep.colorAt(x: 1, y: 1)).alphaComponent, 0, accuracy: 0.001)
    }

    // MARK: Colour results

    private let blue = ScreenColor(red: 34, green: 98, blue: 236)
    private let paper = ScreenColor(red: 239, green: 243, blue: 251)
    private let ink = ScreenColor(red: 26, green: 27, blue: 32)

    func testColourResultsWindowTitleNewButtonAndSelectedSwatch() throws {
        let picker = ColorPickerPanel(color: paper, recent: [blue, paper, ink], copy: { _ in }, pick: {})
        defer { picker.close() }
        let window = try XCTUnwrap(picker.window)
        XCTAssertEqual(window.title, "WinShot Color Picker")
        let root = try XCTUnwrap(window.contentView)
        let new = try XCTUnwrap(views(root, ColorNewButton.self).first)
        XCTAssertEqual(new.title, "New")
        XCTAssertEqual(new.face, ShippedChrome.primary, "accent-filled")
        XCTAssertEqual(new.ink, .white)
        XCTAssertEqual(new.frame.size, CGSize(width: 63, height: 24))
        let chips = views(root, ColorRecentSwatch.self)
        XCTAssertEqual(chips.map(\.color), [blue, paper, ink])
        XCTAssertEqual(chips.map(\.checked), [false, true, false])
        XCTAssertEqual(chips.map(\.frame.size), Array(repeating: CGSize(width: 26, height: 24), count: 3))
        chips[2].performClick(nil)
        XCTAssertEqual(chips.map(\.checked), [false, false, true])
    }

    func testCheckmarkInkAdaptsToTheSwatch() {
        XCTAssertEqual(ColorRecentSwatch.checkInk(for: paper), ShippedChrome.color(0xFF0B0D12))
        XCTAssertEqual(ColorRecentSwatch.checkInk(for: ink), .white)
        XCTAssertEqual(ColorRecentSwatch.checkInk(for: blue), .white)
    }

    func testSelectedSwatchDrawsARingInItsOwnColourAndUnselectedDoesNot() throws {
        let swatch = ColorRecentSwatch(blue) {}
        swatch.frame = CGRect(x: 0, y: 0, width: 26, height: 24)
        func render() throws -> NSBitmapImageRep { try pixels(VisualProof.bitmap(swatch, scale: 4)) }
        let plain = try render()
        // Ring radius 10 pt sits at 40 px from the 4× centre (52, 48): the right edge is x = 92.
        XCTAssertEqual(try XCTUnwrap(plain.colorAt(x: 92, y: 48)).alphaComponent, 0, accuracy: 0.01)
        swatch.checked = true
        let ringed = try render()
        let ring = try XCTUnwrap(ringed.colorAt(x: 92, y: 48)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(ring.alphaComponent, 0.8)
        XCTAssertEqual(ring.blueComponent, 236.0 / 255, accuracy: 0.08)
        XCTAssertEqual(ring.redComponent, 34.0 / 255, accuracy: 0.08)
    }

    // MARK: Countdown ring

    func testCountdownRingRunsOnTheDisplayClockNotASleepLoop() async throws {
        let old = WinShotMotion.policy
        WinShotMotion.policy = { true }
        defer { WinShotMotion.policy = old }
        let ring = CountdownRing(seconds: 1)
        let outcome = Task { await ring.run() }
        var sawClock = false
        var sawFraction = false
        for _ in 0..<100 where !(sawClock && sawFraction) {
            sawClock = sawClock || ring.isAnimating
            if let view = ring.panel.contentView as? CountdownRingView, view.fraction > 0 { sawFraction = true }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(sawClock, "a WinShotMotion.Tween (the shared DisplayClock) paces the ring")
        XCTAssertTrue(sawFraction, "the ring advances between whole seconds")
        let elapsed = await outcome.value
        XCTAssertTrue(elapsed)
        XCTAssertFalse(ring.isAnimating)
        XCTAssertEqual(WinShotMotion.Tween.activeCount, 0)
    }

    func testCountdownRingStopsAtOnceOnCancel() async throws {
        let old = WinShotMotion.policy
        WinShotMotion.policy = { true }
        defer { WinShotMotion.policy = old }
        let ring = CountdownRing(seconds: 3)
        let started = ContinuousClock.now
        let outcome = Task { await ring.run() }
        try await Task.sleep(for: .milliseconds(80))
        ring.cancel()
        let elapsed = await outcome.value
        XCTAssertFalse(elapsed)
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
    }

    func testCountdownRingSourceHasNoSixteenMillisecondSleepLoop() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WinShotX/Capture/CountdownRing.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(source.contains("milliseconds(16)"))
        XCTAssertTrue(source.contains("WinShotMotion.Tween"))
    }

    func testCountdownDigitIsLiftedForOpticalCentring() {
        XCTAssertEqual(CountdownRingView.digitLift, 3)
    }

    // MARK: Proofs

    private func proofFolder() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["WINSHOT_PROOF_DIR"], !path.isEmpty else {
            throw XCTSkip("WINSHOT_PROOF_DIR is not set")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func testRenderDisplayPickerProof() throws {
        let folder = try proofFolder()
        let model = DisplayPickerModel(displays: twoDisplays + [DisplayPickerDescriptor(width: 1440, height: 900)],
                                       intent: .capture)
        let card = DisplayPickerCardView(model: model)
        model.toggle(1)
        // Sit the card on the dark desktop it floats over, so the rounded corners and border show.
        let stage = ShippedChrome.surface(ShippedChrome.color(0xFF0E0E10))
        stage.frame = CGRect(origin: .zero, size: CGSize(width: card.frame.width + 40, height: card.frame.height + 40))
        card.frame.origin = CGPoint(x: 20, y: 20)
        stage.addSubview(card)
        let png = try VisualProof.bitmap(stage, scale: 2)
        try png.write(to: folder.appendingPathComponent("DisplayPicker.png"), options: .atomic)
        let rep = try pixels(png)
        XCTAssertEqual(rep.pixelsWide, Int(stage.frame.width) * 2)
        XCTAssertEqual(model.selected, [1])
        // The selected row is accent blue, an unselected one raised grey.
        let selectedRow = card.rows[1].convert(CGPoint(x: 8, y: 15), to: stage)
        let plainRow = card.rows[0].convert(CGPoint(x: 8, y: 15), to: stage)
        func sample(_ point: CGPoint) throws -> (Int, Int, Int) {
            try rgb(rep, Int(point.x * 2), Int((stage.frame.height - point.y) * 2))
        }
        let on = try sample(selectedRow), off = try sample(plainRow)
        XCTAssertGreaterThan(on.2, 180)
        XCTAssertLessThan(off.2, 80)
    }

    func testRenderColorResultsProof() throws {
        let folder = try proofFolder()
        let recent = [
            blue, ScreenColor(red: 227, green: 75, blue: 98), ScreenColor(red: 19, green: 167, blue: 125),
            ScreenColor(red: 110, green: 70, blue: 194), ScreenColor(red: 255, green: 171, blue: 66),
            ScreenColor(red: 25, green: 45, blue: 90), paper, ink
        ]
        let picker = ColorPickerPanel(color: recent[2], recent: recent, copy: { _ in }, copied: "#13A77D", pick: {})
        defer { picker.close() }
        let window = try XCTUnwrap(picker.window)
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let png = try VisualProof.bitmap(root, scale: 2)
        try png.write(to: folder.appendingPathComponent("ColorResults.png"), options: .atomic)
        let rep = try pixels(png)
        XCTAssertEqual(rep.pixelsWide, Int(root.bounds.width) * 2)
        // The window background is WindowBg.
        let corner = try rgb(rep, 2, rep.pixelsHigh - 2)
        XCTAssertEqual(corner.0, 0x1C, accuracy: 14)
    }
}

private func XCTAssertEqual(_ value: Int, _ expected: Int, accuracy: Int, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertLessThanOrEqual(abs(value - expected), accuracy, file: file, line: line)
}

private extension NSWindow {
    func hasTitleBar() -> Bool { styleMask.contains(.titled) }
}

private extension CGContext {
    /// An opaque solid image of this context's size.
    func makeImageFilled(red: UInt8, green: UInt8, blue: UInt8) -> CGImage {
        setFillColor(CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1))
        fill(CGRect(x: 0, y: 0, width: width, height: height))
        return makeImage()!
    }
}
