import AppKit
import ScreenCaptureKit
import WinShotStartup
import XCTest
@testable import WinShotX

private let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
private let green = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
private let blue = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)

final class Round18CaptureTests: Round18LiveCase {
    /// A drag on a patterned desktop must return exactly the selected physical
    /// pixels, on both displays.
    @MainActor
    func testRegionCommandReturnsExactlyTheDraggedPhysicalPixels() async throws {
        try liveSetUp()
        let store = try captureStore()
        for screen in NSScreen.screens {
            let scale = screen.backingScaleFactor
            let frame = CGRect(x: screen.frame.minX + 300, y: screen.frame.minY + 300, width: 400, height: 300)
            let target = CGRect(x: 100, y: 80, width: 161, height: 91)
            let desktop = try await foreignWindows([(frame, NSColor(srgbRed: 1, green: 1, blue: 0, alpha: 1))])
            try desktop.add(0, target, red)
            try desktop.add(0, target.insetBy(dx: 2, dy: 2), green)
            try await Task.sleep(for: .milliseconds(300))
            let (app, board) = liveApp(store)
            app.run(CommandRequest(.region))
            let view = try await selector(on: screen)
            let window = local(frame, on: screen)
            try drag(view, target.offsetBy(dx: window.minX, dy: window.minY))
            try await finishCommand(app)
            let image = try XCTUnwrap(Images.clipboard(from: board))
            let width = Int(target.width * scale), height = Int(target.height * scale)
            XCTAssertEqual([image.width, image.height], [width, height])
            for x in [0, 1, width / 2, width - 2, width - 1] {
                for y in [0, 1, height - 2, height - 1] {
                    XCTAssertTrue(matches(image, x, y, 255, 0, 0), "Red edge at \(x), \(y)")
                }
            }
            for y in [0, height / 2, height - 1] {
                XCTAssertTrue(matches(image, 0, y, 255, 0, 0) && matches(image, width - 1, y, 255, 0, 0))
            }
            for (x, y) in [(3, 3), (width - 4, 3), (3, height - 4), (width - 4, height - 4), (width / 2, height / 2)] {
                XCTAssertTrue(matches(image, x, y, 0, 255, 0), "Green fill at \(x), \(y)")
            }
        }
    }

    /// The persisted freeze setting keeps the frame taken when the selector opened.
    @MainActor
    func testFrozenSelectorSuppliesTheFrameFromBeforeTheDesktopChanged() async throws {
        try liveSetUp()
        let store = try captureStore()
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: screen.frame.midX - 200, y: screen.frame.midY - 150, width: 400, height: 300)
        let desktop = try await foreignWindows([(frame, red)])
        let selection = local(frame, on: screen).insetBy(dx: 60, dy: 50)
        for freeze in [true, false] {
            try setToggle("Freeze the screen while selecting a region", freeze, tab: "Screenshots", store: store)
            try desktop.paint(0, red)
            try await Task.sleep(for: .milliseconds(250))
            let (app, board) = liveApp(store)
            app.run(CommandRequest(.region))
            let view = try await selector(on: screen)
            try desktop.paint(0, blue)
            try await Task.sleep(for: .milliseconds(600))
            // The desktop under the overlay really did change.
            let live = try await ScreenCapture.shareable()
            let shown = try XCTUnwrap(live.windows.first { $0.windowID == desktop.ids[0] })
            let now = try await ScreenCapture.snapshot(SCContentFilter(desktopIndependentWindow: shown))
            let (r, g, b) = try markerRGB(blue, on: screen)
            XCTAssertTrue(matches(now, now.width / 2, now.height / 2, r, g, b, tolerance: 4))
            try drag(view, selection)
            try await finishCommand(app)
            let image = try XCTUnwrap(Images.clipboard(from: board))
            XCTAssertEqual(image.width, Int(selection.width * screen.backingScaleFactor))
            XCTAssertTrue(freeze ? matches(image, image.width / 2, image.height / 2, 255, 0, 0)
                                 : matches(image, image.width / 2, image.height / 2, r, g, b, tolerance: 4),
                          "freeze=\(freeze) \(String(describing: ScreenColor.sample(image, x: 5, y: 5)))")
        }
    }

    /// The region self-timer captures what is on screen when the countdown ends.
    @MainActor
    func testRegionSelfTimerCapturesTheScreenAtExpiry() async throws {
        try liveSetUp()
        let store = try captureStore { $0.timer = 2 }
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: screen.frame.minX + 260, y: screen.frame.minY + 260, width: 400, height: 300)
        let desktop = try await foreignWindows([(frame, red)])
        let selection = local(frame, on: screen).insetBy(dx: 40, dy: 30)
        try await Task.sleep(for: .milliseconds(250))
        let (app, board) = liveApp(store)
        app.run(CommandRequest(.regionTimer))
        let view = try await selector(on: screen)
        let started = ContinuousClock.now
        try drag(view, selection)
        func countdown() -> Bool {
            NSApp.windows.contains { $0.isVisible && $0.contentView is CountdownRingView }
        }
        try await wait("the countdown") { countdown() }
        XCTAssertNil(Images.clipboard(from: board))
        try desktop.paint(0, green)
        try await finishCommand(app)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .seconds(2))
        XCTAssertFalse(countdown())
        let image = try XCTUnwrap(Images.clipboard(from: board))
        XCTAssertEqual([image.width, image.height],
                       [Int(selection.width * screen.backingScaleFactor), Int(selection.height * screen.backingScaleFactor)])
        for (x, y) in [(2, 2), (image.width / 2, image.height / 2), (image.width - 3, image.height - 3)] {
            XCTAssertTrue(matches(image, x, y, 0, 255, 0), "Pixel at expiry \(x), \(y)")
        }
    }

    /// Choosing the second display must return that display and nothing from the first.
    @MainActor
    func testDisplayCommandCapturesOnlyTheChosenSecondaryDisplay() async throws {
        try liveSetUp()
        try XCTSkipUnless(NSScreen.screens.count >= 2, "Two displays are required.")
        let store = try captureStore()
        let main = NSScreen.screens[0], second = NSScreen.screens[1]
        func marker(_ screen: NSScreen, x: CGFloat) -> CGRect {
            CGRect(x: screen.frame.minX + x, y: screen.frame.minY + 300, width: 240, height: 180)
        }
        let onMain = marker(main, x: 200), onSecond = marker(second, x: 900)
        _ = try await foreignWindows([(onMain, red), (onSecond, blue)])
        try await Task.sleep(for: .milliseconds(350))
        let displays = try await ScreenCapture.shareable().displays
        let id = try XCTUnwrap(second.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).uint32Value
        let index = try XCTUnwrap(displays.firstIndex { $0.displayID == id })
        let (app, board) = liveApp(store)
        app.run(CommandRequest(.display))
        func picker() -> DisplayPickerCardView? {
            NSApp.windows.first { $0.isVisible && $0.contentView is DisplayPickerCardView }?.contentView as? DisplayPickerCardView
        }
        try await wait("the display chooser") { picker() != nil }
        let chooser = try XCTUnwrap(picker())
        XCTAssertEqual(chooser.rows.count, displays.count)
        try XCTUnwrap(chooser.rows.dropFirst(index).first).performClick(nil)
        XCTAssertTrue(chooser.confirmButton.isEnabled)
        chooser.confirmButton.performClick(nil)
        try await finishCommand(app)
        let image = try XCTUnwrap(Images.clipboard(from: board))
        let scale = second.backingScaleFactor
        XCTAssertEqual([image.width, image.height], [Int(second.frame.width * scale), Int(second.frame.height * scale)])
        func center(_ rect: CGRect, on screen: NSScreen) -> (Int, Int) {
            let box = local(rect, on: screen)
            return (Int(box.midX * scale), Int(box.midY * scale))
        }
        let present = center(onSecond, on: second)
        XCTAssertTrue(matches(image, present.0, present.1, 0, 0, 255), "The chosen display's marker")
        let absent = center(onMain, on: main)
        XCTAssertFalse(matches(image, absent.0, absent.1, 255, 0, 0), "The other display's marker must be absent")
    }

    /// Hover follows eligible window bounds, and the chosen window is delivered
    /// whole, without the app window that overlaps it.
    @MainActor
    func testWindowSnappingFollowsForeignBoundsAndCapturesTheChosenWindow() async throws {
        try liveSetUp()
        // Wallpaper framing is on by default; this checks the bare window pixels.
        let store = try captureStore { $0.windowWallpaper = false }
        let screen = try XCTUnwrap(NSScreen.main)
        let back = CGRect(x: screen.frame.minX + 200, y: screen.frame.minY + 250, width: 420, height: 320)
        let front = CGRect(x: screen.frame.minX + 480, y: screen.frame.minY + 180, width: 360, height: 260)
        let ids = try await foreignWindows([(back, green), (front, blue)], level: .normal).ids
        let own = CGRect(x: back.minX - 40, y: back.maxY - 90, width: 180, height: 140)
        _ = fixture(own, color: red, level: .normal)
        try await Task.sleep(for: .milliseconds(300))
        let targets = ScreenCapture.windowTargets(try await ScreenCapture.shareable())
        XCTAssertEqual(targets.prefix(2).map(\.id), [ids[1], ids[0]], "Front to back eligible windows")
        let backLocal = local(back, on: screen), frontLocal = local(front, on: screen), ownLocal = local(own, on: screen)

        // Each hover uses its own selector. A background test runner does not become
        // the active app, and the selector closes itself after a second without that.
        for command in [Command.window, .region] {
            func select(_ point: CGPoint, _ expected: CGRect, _ label: String, confirm: Bool) async throws -> NSPasteboard {
                let (app, board) = liveApp(store)
                app.run(CommandRequest(command))
                let view = try await selector(on: screen)
                try mouse(.mouseMoved, view, point)
                try await wait("\(command) \(label) highlight, got \(String(describing: view.hoverPresentation))", seconds: 0.7) {
                    guard let box = view.hoverPresentation else { return false }
                    return abs(box.minX - expected.minX) < 0.5 && abs(box.minY - expected.minY) < 0.5
                        && abs(box.width - expected.width) < 0.5 && abs(box.height - expected.height) < 0.5
                }
                if confirm {
                    try mouse(.leftMouseDown, view, point)
                    if view.window != nil { try mouse(.leftMouseUp, view, point) }
                } else {
                    try escape(view)
                }
                try await finishCommand(app)
                return board
            }
            _ = try await select(CGPoint(x: backLocal.minX + 40, y: backLocal.maxY - 30), backLocal, "back", confirm: false)
            let shared = backLocal.intersection(frontLocal)
            _ = try await select(CGPoint(x: shared.midX, y: shared.midY), frontLocal, "overlap", confirm: false)
            _ = try await select(CGPoint(x: frontLocal.maxX - 20, y: frontLocal.maxY - 20), frontLocal, "front", confirm: false)
            // The app's own window is not a target, so the window below it is.
            let under = ownLocal.intersection(backLocal)
            let board = try await select(CGPoint(x: under.midX, y: under.midY), backLocal, "under own window", confirm: true)
            let image = try XCTUnwrap(Images.clipboard(from: board))
            let scale = screen.backingScaleFactor
            XCTAssertEqual([image.width, image.height], [Int(back.width * scale), Int(back.height * scale)])
            if command == .window {
                // Desktop-independent window pixels: the overlapping windows are absent.
                for x in stride(from: 30, to: image.width - 30, by: 45) {
                    for y in stride(from: 30, to: image.height - 30, by: 40) {
                        XCTAssertTrue(matches(image, x, y, 0, 255, 0), "Chosen window pixel \(x), \(y)")
                    }
                }
            }
        }
    }

    /// The eyedropper reads the current desktop on each display, not its own overlay.
    @MainActor
    func testScreenEyedropperSamplesLivePixelsOnEveryDisplay() async throws {
        try liveSetUp()
        let store = try captureStore()
        let original = try XCTUnwrap(CGEvent(source: nil)).location
        defer { CGWarpMouseCursorPosition(original) }
        for screen in NSScreen.screens {
            // The live sampler refreshes only the display under the hardware pointer.
            let bounds = CGDisplayBounds(screen.displayID)
            CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.midY))
            let frame = CGRect(x: screen.frame.midX - 150, y: screen.frame.midY - 120, width: 300, height: 240)
            let desktop = try await foreignWindows([(frame, red)])
            try await Task.sleep(for: .milliseconds(200))
            let (app, board) = liveApp(store)
            app.run(CommandRequest(.color))
            let view = try await selector(on: screen)
            try desktop.paint(0, blue)
            try await Task.sleep(for: .milliseconds(500))
            let box = local(frame, on: screen)
            let point = CGPoint(x: box.midX, y: box.midY)
            try mouse(.mouseMoved, view, point)
            try await Task.sleep(for: .milliseconds(300))
            try mouse(.leftMouseDown, view, point)
            try mouse(.leftMouseUp, view, point)
            try await finishCommand(app)
            let hex = try XCTUnwrap(board.string(forType: .string))
            let value = try XCTUnwrap(Int(hex.dropFirst(), radix: 16))
            let (r, g, b) = try markerRGB(blue, on: screen)
            XCTAssertEqual(value >> 16, r, accuracy: 4, "\(hex) on \(screen.frame)")
            XCTAssertEqual((value >> 8) & 0xff, g, accuracy: 4, "\(hex) on \(screen.frame)")
            XCTAssertEqual(value & 0xff, b, accuracy: 4, "\(hex) on \(screen.frame)")
            try desktop.paint(0, red)
        }
    }

    /// Blank and missing-language targets give different feedback and leave the
    /// clipboard alone. The readable control proves the same route does copy.
    @MainActor
    func testOCRCommandReportsBlankAndMissingLanguageAndKeepsTheClipboard() async throws {
        try liveSetUp()
        let store = try captureStore { $0.showCopiedText = false }
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: screen.frame.midX - 260, y: screen.frame.midY - 130, width: 520, height: 260)
        let desktop = try await foreignWindows([(frame, .white)])
        let alerts = watchAlerts()
        let selection = local(frame, on: screen).insetBy(dx: 20, dy: 40)

        func recognize(language: String?, text: Bool) async throws -> NSPasteboard {
            var settings = store.load("settings.json", fallback: Settings())
            settings.ocrLanguage = language
            try store.write(settings, as: "settings.json")
            try desktop.clear(0)
            if text { try desktop.text(0, "Readable fixture text") }
            try await Task.sleep(for: .milliseconds(300))
            let (app, board) = liveApp(store)
            board.clearContents()
            board.setString("keep this selection", forType: .string)
            let before = board.changeCount
            app.run(CommandRequest(.ocr))
            let view = try await selector(on: screen)
            try drag(view, selection)
            try await finishCommand(app)
            try await Task.sleep(for: .milliseconds(200))
            if board.string(forType: .string) == "keep this selection" { XCTAssertEqual(board.changeCount, before) }
            return board
        }

        var board = try await recognize(language: nil, text: false)
        XCTAssertEqual(board.string(forType: .string), "keep this selection")
        XCTAssertEqual(Toast.current?.title, "Nothing found")
        Toast.dismiss()
        board = try await recognize(language: "zz-ZZ", text: true)
        XCTAssertEqual(board.string(forType: .string), "keep this selection")
        XCTAssertTrue(Toast.current?.message.contains("OCR language zz-ZZ is unavailable.") == true,
                      Toast.current?.message ?? "no banner")
        Toast.dismiss()
        board = try await recognize(language: nil, text: true)
        XCTAssertEqual(board.string(forType: .string), "Readable fixture text")
        XCTAssertNil(Toast.current)
        XCTAssertEqual(alerts.messages, [])
    }

    /// The fixture moves its own content, which is what a person's manual scroll
    /// looks like to the capture. Auto-scroll posts input events and is not driven here.
    @MainActor
    func testManualScrollingCaptureRecoversKeepsPartialOutputAndFollowsOutputChoices() async throws {
        try liveSetUp()
        let alerts = watchAlerts()
        let store = try captureStore { $0.after = [.copy, .save, .thumbnail, .edit]; $0.keepHistory = true }
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: screen.frame.midX - 240, y: screen.frame.midY - 200, width: 480, height: 400)
        let desktop = try await foreignWindows([(frame, .white)], level: .normal)
        try desktop.scroll(0, to: 0)
        let area = local(frame, on: screen).insetBy(dx: 40, dy: 40)
        let scale = screen.backingScaleFactor
        let (app, board) = liveApp(store)
        addTeardownBlock { @MainActor in app.commandTask?.cancel() }

        func status() -> String {
            NSApp.windows.filter { $0.isVisible && $0.title == "Scrolling Capture" }
                .flatMap { views($0.contentView!, NSTextField.self).map(\.stringValue) }.joined()
        }
        func scroll(to offset: Int, expecting text: String) async throws {
            try desktop.scroll(0, to: offset)
            try await wait("'\(text)' at \(offset); status is '\(status())'", seconds: 8) { status().contains(text) }
        }

        app.application(NSApp, open: [try XCTUnwrap(URL(string: "winshot://scrolling"))])
        try drag(try await selector(on: screen), area)
        try await wait("the scrolling panel; banner: \(Toast.current?.message ?? "none")") { self.button("Start capture") != nil }
        XCTAssertNotNil(button("Auto-Scroll"))
        XCTAssertNotNil(button("Cancel · Esc"))
        try await click("Start capture")
        XCTAssertEqual(status(), "Scroll manually or choose an arrow and Auto-Scroll.")
        // The first frame is grabbed after Start. Scroll only once it is held.
        try await wait("the first frame") {
            NSApp.windows.compactMap(\.contentView)
                .contains { self.views($0, ScrollPreviewView.self).contains { $0.extent > 0 } }
        }
        try await scroll(to: 72, expecting: "1 matched")
        try await scroll(to: 144, expecting: "2 matched")
        try await scroll(to: 3000, expecting: "Lost overlap")
        XCTAssertNotNil(button("Save Partial"))
        try await scroll(to: 216, expecting: "3 matched")
        XCTAssertNotNil(button("Done · Enter"))
        XCTAssertNil(button("Save Partial"))
        try await scroll(to: 6000, expecting: "Lost overlap")
        XCTAssertNil(Images.clipboard(from: board))
        try await click("Save Partial")
        try await finishCommand(app)
        XCTAssertEqual(alerts.messages, [])

        let image = try XCTUnwrap(Images.clipboard(from: board))
        XCTAssertEqual([image.width, image.height], [Int(area.width * scale), Int((area.height + 216) * scale)])
        // Every row of the stitched image is the document row it claims to be. The
        // selection starts 40 points into the fixture page, whose rows are 12 points.
        var wrong = 0, checked = 0
        for line in (40 + 11) / 12..<(40 + Int(area.height) + 216) / 12 {
            let y = line * 12 + 6 - 40
            for x in stride(from: 40, to: Int(area.width), by: 40) {
                var seed = UInt64(line * 131 + (x + 40) / 40 * 17 + 7) &* 0x9E3779B97F4A7C15
                seed ^= seed >> 29
                checked += 1
                if !matches(image, x * Int(scale) + 4, y * Int(scale), Int(seed & 255), Int((seed >> 8) & 255),
                            Int((seed >> 16) & 255), tolerance: 4) { wrong += 1 }
            }
        }
        XCTAssertGreaterThan(checked, 300)
        XCTAssertEqual(wrong, 0, "stitched rows that do not match the document, of \(checked)")

        let history = store.load("history.json", fallback: [HistoryItem]())
        XCTAssertEqual(history.map(\.kind), ["scrolling"])
        let saved = try FileManager.default.contentsOfDirectory(
            at: store.directory.appendingPathComponent("Saved"), includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(try XCTUnwrap(Images.decode(try Data(contentsOf: try XCTUnwrap(saved.first)))).height, image.height)
        try await wait("the Quick Access card and the editor") {
            let shown = NSApp.windows.filter(\.isVisible).map { String(describing: type(of: $0)) }
            return shown.contains("QuickAccessPanel") && shown.contains("EditorWindow")
        }
    }
}
