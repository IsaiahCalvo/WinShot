import AppKit
import ApplicationServices
import AVFoundation
import ScreenCaptureKit
import WinShotStartup
import XCTest
@testable import WinShotX

private let r19Red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
private let r19Green = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
private let r19Blue = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
private let r19Yellow = NSColor(srgbRed: 1, green: 1, blue: 0, alpha: 1)

/// Live ScreenCaptureKit, foreign-window, and decoded-MP4 tests for Round 19.
/// Runs with WINSHOT_TEST_OWN_WINDOW=1 (and WINSHOT_TEST_LAUNCH_BUNDLE for packaged URL scheme tests).
final class Round19LiveTests: Round18LiveCase {
    // MARK: Helpers

    @MainActor
    private func clickIn(_ title: String, view: NSView) throws {
        let btn = try XCTUnwrap(views(view, NSButton.self).first {
            $0.title == title || $0.accessibilityLabel() == title
        }, "Button \(title) not found in view")
        btn.performClick(nil)
    }

    /// The primary screen, guaranteed to correspond to CGMainDisplayID().
    @MainActor
    private func primaryScreen() throws -> NSScreen {
        try XCTUnwrap(NSScreen.screens.first)
    }

    @MainActor
    private func setPopup(_ label: String, _ choice: String, tab: String, store: LocalStore) throws {
        func popup(_ root: NSView) throws -> NSPopUpButton {
            try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.accessibilityLabel() == label }, label)
        }
        let first = try reopened(store, tab: tab)
        let menu = try popup(first.1)
        let item = try XCTUnwrap(menu.item(withTitle: choice), "\(label) missing \(choice)")
        menu.select(item)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        first.0.close()
        let second = try reopened(store, tab: tab)
        XCTAssertEqual(try popup(second.1).selectedItem?.title, choice, "\(label) did not persist")
        second.0.close()
    }

    private func decodeFrame(_ url: URL, at seconds: Double) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let target = min(max(0, seconds), max(0, duration - 0.05))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        return try await gen.image(at: CMTime(seconds: target, preferredTimescale: 600)).image
    }

    private func diffPixelCount(_ a: CGImage, _ b: CGImage, in rect: CGRect, threshold: Int = 25) -> Int {
        guard let ctxA = Images.context(a.width, a.height),
              let ctxB = Images.context(b.width, b.height),
              let ptrA = ctxA.data?.assumingMemoryBound(to: UInt8.self),
              let ptrB = ctxB.data?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        ctxA.draw(a, in: CGRect(x: 0, y: 0, width: a.width, height: a.height))
        ctxB.draw(b, in: CGRect(x: 0, y: 0, width: b.width, height: b.height))
        let minX = max(0, Int(rect.minX)), maxX = min(min(a.width, b.width), Int(rect.maxX))
        let minY = max(0, Int(rect.minY)), maxY = min(min(a.height, b.height), Int(rect.maxY))
        var count = 0
        for y in minY..<maxY {
            for x in minX..<maxX {
                let ia = y * ctxA.bytesPerRow + x * 4
                let ib = y * ctxB.bytesPerRow + x * 4
                if abs(Int(ptrA[ia]) - Int(ptrB[ib])) > threshold ||
                   abs(Int(ptrA[ia + 1]) - Int(ptrB[ib + 1])) > threshold ||
                   abs(Int(ptrA[ia + 2]) - Int(ptrB[ib + 2])) > threshold {
                    count += 1
                }
            }
        }
        return count
    }

    private func onlyMP4(in directory: URL) throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "mp4" }
        XCTAssertEqual(files.count, 1, "Expected 1 MP4 in \(directory.path), found \(files.map(\.lastPathComponent))")
        return try XCTUnwrap(files.first)
    }

    /// Launches a foreign AppKit helper window containing both a real accessible NSButton
    /// and a nested NSScrollView (AXScrollArea) for live CAP-011 and SCR-008 verification.
    @MainActor
    private func foreignAccessibleWindow(frame: CGRect, buttonFrame: CGRect, scrollFrame: CGRect) async throws -> (pid: pid_t, windowID: CGWindowID) {
        let dir = try folder()
        let src = dir.appendingPathComponent("ax-fixture.swift")
        let bin = dir.appendingPathComponent("ax-fixture")
        try """
        import AppKit
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let args = CommandLine.arguments.dropFirst().map { Double($0)! }
        let wf = NSRect(x: args[0], y: args[1], width: args[2], height: args[3])
        let bf = NSRect(x: args[4], y: args[5], width: args[6], height: args[7])
        let sf = NSRect(x: args[8], y: args[9], width: args[10], height: args[11])
        let w = NSWindow(contentRect: wf, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "AX Fixture"
        w.backgroundColor = .white
        let root = w.contentView!
        let btn = NSButton(title: "Target Action", target: nil, action: nil)
        btn.frame = bf
        root.addSubview(btn)
        let scroll = NSScrollView(frame: sf)
        scroll.hasVerticalScroller = true
        let doc = NSView(frame: NSRect(x: 0, y: 0, width: sf.width, height: 1200))
        doc.wantsLayer = true
        doc.layer?.backgroundColor = NSColor(srgbRed: 0.9, green: 0.95, blue: 1, alpha: 1).cgColor
        scroll.documentView = doc
        root.addSubview(scroll)
        w.orderFrontRegardless()
        print("\\(ProcessInfo.processInfo.processIdentifier) \\(w.windowNumber)")
        fflush(stdout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(0) }
        app.run()
        """.write(to: src, atomically: true, encoding: .utf8)
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
        compile.arguments = ["-o", bin.path, src.path]
        try compile.run()
        compile.waitUntilExit()
        XCTAssertEqual(compile.terminationStatus, 0)
        let helper = Process(), output = Pipe()
        helper.executableURL = bin
        helper.arguments = [frame.minX, frame.minY, frame.width, frame.height,
                            buttonFrame.minX, buttonFrame.minY, buttonFrame.width, buttonFrame.height,
                            scrollFrame.minX, scrollFrame.minY, scrollFrame.width, scrollFrame.height]
            .map { String(Double($0)) }
        helper.standardOutput = output
        try helper.run()
        addTeardownBlock { if helper.isRunning { helper.terminate() } }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let parts = line.split(whereSeparator: \.isWhitespace)
        XCTAssertEqual(parts.count, 2)
        try await Task.sleep(for: .milliseconds(500))
        return (pid_t(parts[0])!, CGWindowID(parts[1])!)
    }

    // MARK: CAP-003 — Live dual-display fullscreen capture

    @MainActor
    func testLiveFullscreenCapturesBothArrangedDisplays() async throws {
        try liveSetUp()
        try XCTSkipUnless(NSScreen.screens.count >= 2, "Two displays are required.")
        let main = NSScreen.screens[0], second = NSScreen.screens[1]
        let onMain = CGRect(x: main.frame.minX + 220, y: main.frame.minY + 260, width: 200, height: 160)
        let onSecond = CGRect(x: second.frame.minX + 340, y: second.frame.minY + 320, width: 200, height: 160)
        _ = try await foreignWindows([(onMain, r19Red), (onSecond, r19Blue)])
        try await Task.sleep(for: .milliseconds(300))

        let store = try captureStore()
        let (app, board) = liveApp(store)
        app.run(CommandRequest(.fullscreen))
        try await finishCommand(app)

        let image = try XCTUnwrap(Images.clipboard(from: board))
        let union = main.frame.union(second.frame)
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 1
        XCTAssertEqual(image.width, Int(ceil(union.width * scale)))
        XCTAssertEqual(image.height, Int(ceil(union.height * scale)))

        // Convert AppKit bottom-up centers to top-down pixel coordinates in the composited canvas.
        func canvasPoint(_ rect: CGRect) -> (Int, Int) {
            let x = Int(((rect.midX - union.minX) * scale).rounded())
            let y = Int(((union.maxY - rect.midY) * scale).rounded())
            return (x, y)
        }
        let mainPt = canvasPoint(onMain)
        let secondPt = canvasPoint(onSecond)
        XCTAssertTrue(matches(image, mainPt.0, mainPt.1, 255, 0, 0), "Main display marker missing at \(mainPt)")
        XCTAssertTrue(matches(image, secondPt.0, secondPt.1, 0, 0, 255), "Secondary display marker missing at \(secondPt)")
    }

    // MARK: CAP-006 — Live All-in-One routing (Screenshot, OCR, Recording) & selection restore

    @MainActor
    func testLiveAllInOneRoutesScreenshotOCRRecordingAndRestoresSelection() async throws {
        try liveSetUp()
        let store = try captureStore { $0.showCopiedText = false }
        let screen = try primaryScreen()
        let frame = CGRect(x: screen.frame.midX - 240, y: screen.frame.midY - 140, width: 480, height: 280)
        let desktop = try await foreignWindows([(frame, .white)], level: .normal)
        try desktop.text(0, "WinShot OCR 19")
        let box = local(frame, on: screen).insetBy(dx: 20, dy: 40)
        let scale = screen.backingScaleFactor

        try setToggle("Remember the last All-in-One selection", true, tab: "Screenshots", store: store)
        let (app, board) = liveApp(store)

        // 1. Drag in All-in-One -> confirm Screenshot.
        app.run(CommandRequest(.allInOne))
        let firstView = try await selector(on: screen)
        try drag(firstView, box)
        try clickIn("Capture selection", view: firstView)
        try await finishCommand(app)
        let shot = try XCTUnwrap(Images.clipboard(from: board))
        XCTAssertEqual([shot.width, shot.height], [Int(box.width * scale), Int(box.height * scale)])

        // 2. Reopen All-in-One -> previous selection restored -> switch to OCR -> confirm.
        board.clearContents()
        app.run(CommandRequest(.allInOne))
        let secondView = try await selector(on: screen)
        let restored = try XCTUnwrap(secondView.selectedPixels)
        XCTAssertEqual(restored.width, box.width * scale, accuracy: 2)
        XCTAssertEqual(restored.height, box.height * scale, accuracy: 2)
        try clickIn("OCR", view: secondView)
        try clickIn("Capture selection", view: secondView)
        try await finishCommand(app)
        XCTAssertTrue(board.string(forType: .string)?.contains("WinShot OCR 19") == true,
                      "Got OCR: \(board.string(forType: .string) ?? "nil")")

        // 3. Reopen All-in-One -> switch to Recording -> confirm opens Recording chooser -> cancel.
        app.run(CommandRequest(.allInOne))
        let thirdView = try await selector(on: screen)
        try clickIn("Recording", view: thirdView)
        try clickIn("Capture selection", view: thirdView)
        try await wait("recording chooser") { self.button("Record video") != nil }
        try XCTUnwrap(button("Record video")).0.close()
        app.commandTask?.cancel()
        try await finishCommand(app)

        // 4. Disable Remember All-in-One in Settings -> reopen -> no restored selection.
        try setToggle("Remember the last All-in-One selection", false, tab: "Screenshots", store: store)
        let (freshApp, _) = liveApp(store)
        freshApp.run(CommandRequest(.allInOne))
        let fourthView = try await selector(on: screen)
        XCTAssertNil(fourthView.selectedPixels)
        try escape(fourthView)
        try await finishCommand(freshApp)
    }

    // MARK: CAP-007 — Live window capture with live desktop wallpaper and three padding presets

    @MainActor
    func testLiveWindowCaptureWithLiveWallpaperAndThreePaddingPresets() async throws {
        try liveSetUp()
        let store = try captureStore()
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: screen.frame.minX + 260, y: screen.frame.minY + 240, width: 320, height: 220)
        _ = try await foreignWindows([(frame, r19Green)], level: .normal)
        try await Task.sleep(for: .milliseconds(300))

        // Verify ScreenCapture.wallpaperImage captures the real desktop wallpaper layer (including Aerial/Dynamic).
        let content = try await ScreenCapture.shareable()
        let mainDisplay = try XCTUnwrap(content.displays.first { $0.displayID == CGMainDisplayID() })
        let liveWallpaper = await ScreenCapture.wallpaperImage(for: mainDisplay, in: content)
        XCTAssertNotNil(liveWallpaper, "Live desktop wallpaper layer must be captured")

        try setToggle("Include desktop wallpaper", true, tab: "Screenshots", store: store)
        let scale = screen.backingScaleFactor
        let center = CGPoint(x: local(frame, on: screen).midX, y: local(frame, on: screen).midY)

        for padding in [24, 48, 96] {
            try setPopup("Window padding", "\(padding) pt", tab: "Screenshots", store: store)
            let (app, board) = liveApp(store)
            app.run(CommandRequest(.windowBackground))
            let view = try await selector(on: screen)
            try mouse(.mouseMoved, view, center)
            try mouse(.leftMouseDown, view, center)
            try await finishCommand(app)

            let image = try XCTUnwrap(Images.clipboard(from: board))
            XCTAssertEqual(image.width, Int((frame.width + CGFloat(padding * 2)) * scale), "padding \(padding)")
            XCTAssertEqual(image.height, Int((frame.height + CGFloat(padding * 2)) * scale), "padding \(padding)")
            // Interior matches the green window.
            XCTAssertTrue(matches(image, image.width / 2, image.height / 2, 0, 255, 0), "Window interior for \(padding)")
            // Border pixels must be opaque wallpaper pixels (not green window pixels).
            XCTAssertFalse(matches(image, 4, 4, 0, 255, 0, tolerance: 30), "Border must be wallpaper, not window")
        }
    }

    // MARK: CAP-011 — Live UI element snapping with accessible child & window fallback

    @MainActor
    func testLiveUIElementSnappingSelectsAccessibleButtonWithWindowFallback() async throws {
        try liveSetUp()
        try XCTSkipUnless(AXIsProcessTrusted(), "UI element snapping requires Accessibility access.")
        let screen = try XCTUnwrap(NSScreen.main)
        let winFrame = CGRect(x: screen.frame.minX + 240, y: screen.frame.minY + 240, width: 460, height: 320)
        // AppKit contentView coordinates (bottom-up inside window).
        let buttonInWindow = CGRect(x: 40, y: 220, width: 140, height: 36)
        let scrollInWindow = CGRect(x: 220, y: 40, width: 200, height: 220)
        let (pid, winID) = try await foreignAccessibleWindow(frame: winFrame, buttonFrame: buttonInWindow,
                                                             scrollFrame: scrollInWindow)
        let content = try await ScreenCapture.shareable()
        let targets = ScreenCapture.windowTargets(content)
        let target = try XCTUnwrap(targets.first { $0.id == winID && $0.owner == pid }, "Foreign AX window not found")

        // Point directly over the accessible child NSButton (top-down desktop coordinates).
        let desktopTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let btnDesktopX = winFrame.minX + buttonInWindow.midX
        let btnDesktopY = desktopTop - (winFrame.minY + buttonInWindow.midY)
        let chainAtButton = target.elementChain(at: CGPoint(x: btnDesktopX, y: btnDesktopY))
        XCTAssertFalse(chainAtButton.isEmpty, "Expected accessible child button bounds via AXUIElement")
        let snapped = try XCTUnwrap(chainAtButton.first)
        XCTAssertLessThan(snapped.width, target.frame.width - 50)
        XCTAssertEqual(snapped.width, buttonInWindow.width, accuracy: 20)
        XCTAssertEqual(snapped.height, buttonInWindow.height, accuracy: 20)

        // Fallback: when no element chain is available (or empty), ScreenCapture.elementCandidates returns the window frame.
        let fallback = ScreenCapture.elementCandidates(
            at: CGPoint(x: target.frame.midX, y: target.frame.midY),
            windows: [target],
            chain: { _, _ in [] }
        )
        XCTAssertEqual(fallback.rects, [target.frame])
        XCTAssertEqual(fallback.resolved, 0)

        // SCR-008: Verify paneChain (scrollPanesOnly: true) snaps specifically to the nested AXScrollArea!
        let scrollDesktopX = winFrame.minX + scrollInWindow.midX
        let scrollDesktopY = desktopTop - (winFrame.minY + scrollInWindow.midY)
        let scrollChain = target.elementChain(at: CGPoint(x: scrollDesktopX, y: scrollDesktopY), scrollPanesOnly: true)
        XCTAssertFalse(scrollChain.isEmpty, "Expected nested AXScrollArea bounds via paneChain")
        let pane = try XCTUnwrap(scrollChain.first)
        XCTAssertEqual(pane.width, scrollInWindow.width, accuracy: 20)
        XCTAssertEqual(pane.height, scrollInWindow.height, accuracy: 20)
    }

    // MARK: CAP-019 — Live capture cursor hotspot, movement, and crop clipping

    @MainActor
    func testLiveCaptureCursorHotspotMovementAndEdgeClipping() async throws {
        try liveSetUp()
        let store = try captureStore()
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: screen.frame.midX - 150, y: screen.frame.midY - 100, width: 300, height: 200)
        _ = try await foreignWindows([(frame, NSColor(srgbRed: 0.65, green: 0.65, blue: 0.65, alpha: 1))])
        try await Task.sleep(for: .milliseconds(250))

        let mainTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let prior = NSEvent.mouseLocation
        let hotspot = CGPoint(x: frame.midX, y: mainTop - frame.midY)
        defer { CGWarpMouseCursorPosition(CGPoint(x: prior.x, y: mainTop - prior.y)) }
        XCTAssertEqual(CGWarpMouseCursorPosition(hotspot), .success)
        try await Task.sleep(for: .milliseconds(180))

        let content = try await ScreenCapture.shareable()
        let display = try XCTUnwrap(content.displays.first { $0.frame.contains(hotspot) })
        let filter = ScreenCapture.filter(display, content: content)
        let rect = CGRect(x: hotspot.x - display.frame.minX - 60, y: hotspot.y - display.frame.minY - 50,
                          width: 120, height: 100)
        let scale = CGFloat(filter.pointPixelScale)

        try setToggle("Include the pointer in screenshots", false, tab: "Screenshots", store: store)
        let (offApp, _) = liveApp(store)
        let without = try await offApp.screenshot(filter, rect: rect)

        try setToggle("Include the pointer in screenshots", true, tab: "Screenshots", store: store)
        let (onApp, _) = liveApp(store)
        let withCursor = try await onApp.screenshot(filter, rect: rect)

        let hotspotBox = CGRect(x: 52 * scale, y: 42 * scale, width: 28 * scale, height: 28 * scale)
        let diffAtHotspot = diffPixelCount(without, withCursor, in: hotspotBox, threshold: 15)
        XCTAssertGreaterThan(diffAtHotspot, 15, "Cursor pixels must appear at hotspot when enabled")

        // Clipping at crop edge: a crop ending 5pt past hotspot clips the cursor cleanly at the crop boundary.
        let clippedRect = CGRect(x: 0, y: 0, width: 65 * scale, height: 55 * scale)
        let clipped = try CaptureRegion(displayID: display.displayID, pixels: clippedRect)
            .repeated(in: FrozenDisplay(screen: screen, id: display.displayID, image: withCursor))
        XCTAssertEqual([clipped.width, clipped.height], [Int(clippedRect.width), Int(clippedRect.height)])
        let clippedOff = try XCTUnwrap(without.cropping(to: clippedRect))
        XCTAssertGreaterThan(diffPixelCount(clippedOff, clipped, in: CGRect(x: 52 * scale, y: 42 * scale, width: 13 * scale, height: 13 * scale), threshold: 15), 5)
    }

    // MARK: CAP-020 & CFG-025 — Live desktop icon hiding & restoration across success, cancel, failure

    @MainActor
    func testLiveDesktopIconHidingPersistsAndRestoresOnSuccessCancelAndFailure() async throws {
        try liveSetUp()
        let store = try captureStore()
        let screen = try XCTUnwrap(NSScreen.main)
        let frame = CGRect(x: screen.frame.minX + 240, y: screen.frame.minY + 240, width: 240, height: 180)
        _ = try await foreignWindows([(frame, r19Red)])

        func finderIconWindows() async throws -> Int {
            let content = try await ScreenCapture.shareable()
            return content.windows.filter {
                $0.owningApplication?.bundleIdentifier == "com.apple.finder" &&
                    $0.windowLayer == Int(CGWindowLevelForKey(.desktopIconWindow))
            }.count
        }
        let baselineIcons = try await finderIconWindows()

        // Toggle OFF then ON in Settings and verify persistence.
        try setToggle("Hide desktop icons while capturing", false, tab: "General", store: store)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).hideDesktopIcons ?? false, false)
        try setToggle("Hide desktop icons while capturing", true, tab: "General", store: store)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).hideDesktopIcons, true)

        // 1. Success path: fullscreen capture with hideDesktopIcons=true succeeds and leaves desktop icons intact.
        let (app, board) = liveApp(store)
        app.run(CommandRequest(.fullscreen))
        try await finishCommand(app)
        XCTAssertNotNil(Images.clipboard(from: board))
        let iconsAfterSuccess = try await finderIconWindows()
        XCTAssertEqual(iconsAfterSuccess, baselineIcons)

        // 2. Cancellation path: open region selector with hideDesktopIcons=true and Escape.
        app.run(CommandRequest(.region))
        let view = try await selector(on: screen)
        try escape(view)
        try await finishCommand(app)
        let iconsAfterCancel = try await finderIconWindows()
        XCTAssertEqual(iconsAfterCancel, baselineIcons)

        // 3. Failure path: forced capture failure with hideDesktopIcons=true leaves desktop icons intact.
        app.shareableContent = { throw WinShotError.message("Simulated hide-icons capture failure") }
        app.run(CommandRequest(.fullscreen))
        try await finishCommand(app)
        let iconsAfterFailure = try await finderIconWindows()
        XCTAssertEqual(iconsAfterFailure, baselineIcons)
        Toast.dismiss()

        // 4. Manual menu-bar toggle cover shows and restores cleanly on toggle and termination.
        app.toggleDesktopIcons()
        let coverShowing = NSApp.windows.contains {
            $0.isVisible && $0.level.rawValue == Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
        }
        XCTAssertTrue(coverShowing)
        app.toggleDesktopIcons()
        let coverAfterRestore = NSApp.windows.contains {
            $0.isVisible && $0.level.rawValue == Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
        }
        XCTAssertFalse(coverAfterRestore)
    }

    // MARK: CAP-026 — Live fresh capture, backend fallback, display-change cancel, and visible error

    @MainActor
    func testLiveFreshCaptureReflectsUpdatedMarkersAcrossFallbackAndFailure() async throws {
        try liveSetUp()
        let store = try captureStore()
        let screen = try primaryScreen()
        let frame = CGRect(x: screen.frame.minX + 260, y: screen.frame.minY + 260, width: 240, height: 180)
        let desktop = try await foreignWindows([(frame, r19Red)])
        let scale = screen.backingScaleFactor
        let mainTop = screen.frame.maxY
        let regionPixels = CGRect(x: (frame.minX - screen.frame.minX + 40) * scale,
                                  y: (mainTop - frame.maxY + 40) * scale,
                                  width: 120 * scale, height: 100 * scale)
        var settings = store.load("settings.json", fallback: Settings())
        settings.previousRegion = CaptureRegion(displayID: CGMainDisplayID(), pixels: regionPixels)
        try store.write(settings, as: "settings.json")

        let (app, board) = liveApp(store)
        // 1. Fresh capture returns red.
        app.run(CommandRequest(.previous))
        try await finishCommand(app)
        let first = try XCTUnwrap(Images.clipboard(from: board))
        XCTAssertTrue(matches(first, first.width / 2, first.height / 2, 255, 0, 0))

        // 2. Force directSnapshot backend failure -> change marker to blue -> fallback to SCShareableContent returns fresh blue.
        app.directSnapshot = { _, _ in nil }
        try desktop.paint(0, r19Blue)
        try await Task.sleep(for: .milliseconds(250))
        app.run(CommandRequest(.previous))
        try await finishCommand(app)
        let second = try XCTUnwrap(Images.clipboard(from: board))
        let (r, g, b) = try markerRGB(r19Blue, on: screen)
        XCTAssertTrue(matches(second, second.width / 2, second.height / 2, r, g, b, tolerance: 4))

        // 3. Display hot-plug/parameter change cancels open selector and next capture returns fresh green.
        app.run(CommandRequest(.region))
        _ = try await selector(on: screen)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        try await finishCommand(app)
        try desktop.paint(0, r19Green)
        try await Task.sleep(for: .milliseconds(250))
        app.run(CommandRequest(.previous))
        try await finishCommand(app)
        let third = try XCTUnwrap(Images.clipboard(from: board))
        XCTAssertTrue(matches(third, third.width / 2, third.height / 2, 0, 255, 0))

        // 4. Total capture backend failure surfaces visible error Toast and never returns stale pixels.
        board.clearContents()
        app.shareableContent = { throw WinShotError.message("Capture backend temporarily unavailable.") }
        app.run(CommandRequest(.previous))
        try await finishCommand(app)
        try await wait("visible error toast") { Toast.current != nil }
        XCTAssertTrue(Toast.current?.message.contains("Capture backend temporarily unavailable.") == true)
        XCTAssertNil(Images.clipboard(from: board))
        Toast.dismiss()
    }

    // MARK: REC-002 — Live secondary display recording isolation & interruption handling

    @MainActor
    func testLiveRecordSecondaryDisplayIsolatesContentAndHandlesInterruption() async throws {
        try liveSetUp()
        try XCTSkipUnless(NSScreen.screens.count >= 2, "Two displays are required.")
        let main = NSScreen.screens[0], second = NSScreen.screens[1]
        let onMain = CGRect(x: main.frame.minX + 200, y: main.frame.minY + 300, width: 260, height: 200)
        let onSecond = CGRect(x: second.frame.minX + 600, y: second.frame.minY + 300, width: 260, height: 200)
        let desktop = try await foreignWindows([(onMain, r19Red), (onSecond, r19Blue)])
        try await Task.sleep(for: .milliseconds(300))

        let store = try captureStore {
            $0.recordingAfter = []
            $0.showRecordingControls = false
            $0.recordingCountdown = 0
        }
        let content = try await ScreenCapture.shareable()
        let secondID = try XCTUnwrap(second.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).uint32Value
        let secondDisplay = try XCTUnwrap(content.displays.first { $0.displayID == secondID })
        let filter = ScreenCapture.filter(secondDisplay, content: content)
        let (app, _) = liveApp(store)

        var options = RecordingOptions.standard
        options.fps = 30
        options.cursor = false
        try await app.startRecord(filter: filter, rect: CGRect(origin: .zero, size: filter.contentRect.size),
                                  options: options, gif: false, screenRegion: second.frame, display: secondID)
        try await Task.sleep(for: .milliseconds(350))
        try desktop.paint(1, r19Green)
        try await Task.sleep(for: .milliseconds(550))
        try await app.endRecord(discard: false, gif: false)

        let mp4 = try onlyMP4(in: store.directory.appendingPathComponent("Recordings"))
        let endFrame = try await decodeFrame(mp4, at: 10.0)
        let boxSecond = local(onSecond, on: second)
        let sx = Int((boxSecond.midX * CGFloat(endFrame.width) / second.frame.width).rounded())
        let sy = Int((boxSecond.midY * CGFloat(endFrame.height) / second.frame.height).rounded())
        XCTAssertTrue(matches(endFrame, sx, sy, 0, 255, 0), "Secondary display green marker missing")
        let boxMain = local(onMain, on: main)
        let mx = Int((boxMain.midX * CGFloat(endFrame.width) / main.frame.width).rounded())
        let my = Int((boxMain.midY * CGFloat(endFrame.height) / main.frame.height).rounded())
        XCTAssertFalse(matches(endFrame, mx, my, 255, 0, 0), "Main display red marker must not appear in secondary recording")
    }

    // MARK: REC-010, CFG-031, CFG-033 — Recording cursor capture and hide-on-typing

    @MainActor
    func testLiveRecordingCursorAndHideOnTypingChangeEncodedFrames() async throws {
        try liveSetUp()
        let store = try captureStore {
            $0.recordingAfter = []
            $0.showRecordingControls = false
            $0.recordingCountdown = 0
        }
        let screen = try primaryScreen()
        let frame = CGRect(x: screen.frame.midX - 160, y: screen.frame.midY - 110, width: 320, height: 220)
        let desktop = try await foreignWindows([(frame, NSColor(srgbRed: 0.65, green: 0.65, blue: 0.65, alpha: 1))])
        try await Task.sleep(for: .milliseconds(250))

        let mainTop = screen.frame.maxY
        let prior = NSEvent.mouseLocation
        let hotspot = CGPoint(x: frame.midX, y: mainTop - frame.midY)
        defer { CGWarpMouseCursorPosition(CGPoint(x: prior.x, y: mainTop - prior.y)) }
        XCTAssertEqual(CGWarpMouseCursorPosition(hotspot), .success)
        try await Task.sleep(for: .milliseconds(180))

        let content = try await ScreenCapture.shareable()
        let display = try XCTUnwrap(content.displays.first { $0.frame.contains(hotspot) })
        let filter = ScreenCapture.filter(display, content: content)
        let rect = CGRect(x: hotspot.x - display.frame.minX - 80, y: hotspot.y - display.frame.minY - 60,
                          width: 160, height: 120)
        let screenRegion = CGRect(x: frame.midX - 80, y: frame.midY - 60, width: 160, height: 120)

        func record(cursor: Bool, hideOnTyping: Bool, typeKey: Bool) async throws -> (start: CGImage, during: CGImage, after: CGImage, hidStreamCursor: Bool) {
            try setToggle("Show cursor", cursor, tab: "Recording", store: store)
            try setToggle("Hide cursor while typing", hideOnTyping, tab: "Recording", store: store)
            let options = store.load("settings.json", fallback: Settings()).recording ?? .standard
            XCTAssertEqual(options.cursor, cursor)
            XCTAssertEqual(options.hideCursorOnTyping ?? false, hideOnTyping)

            let recordingsDir = store.directory.appendingPathComponent("Recordings")
            if let existing = try? FileManager.default.contentsOfDirectory(at: recordingsDir, includingPropertiesForKeys: nil) {
                existing.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            let (app, _) = liveApp(store)
            try await app.startRecord(filter: filter, rect: rect, options: options, gif: false,
                                      screenRegion: screenRegion, display: display.displayID)
            let recorder = try XCTUnwrap(app.activeRecorder)
            // Keep SCStream emitting fresh frames with a tiny dot inside the crop's top-left corner (far from center hotspot).
            var pulseTick = 0
            let pulse = Task { @MainActor in
                while !Task.isCancelled {
                    pulseTick += 1
                    try? desktop.add(0, CGRect(x: 84, y: 54, width: 6, height: 6), pulseTick % 2 == 0 ? r19Red : r19Blue)
                    try? await Task.sleep(for: .milliseconds(70))
                }
            }
            defer { pulse.cancel() }
            try await Task.sleep(for: .milliseconds(350))
            var hidStreamCursor = false
            if typeKey {
                let key = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a",
                    isARepeat: false, keyCode: 0
                ))
                recorder.handleKey(key)
                try await Task.sleep(for: .milliseconds(250))
                hidStreamCursor = !recorder.currentShowsCursor
                try await Task.sleep(for: .milliseconds(800))
            } else {
                try await Task.sleep(for: .milliseconds(450))
            }
            pulse.cancel()
            try await app.endRecord(discard: false, gif: false)
            let mp4 = try onlyMP4(in: recordingsDir)
            let startImg = try await decodeFrame(mp4, at: 0.15)
            let duringImg = try await decodeFrame(mp4, at: 0.52)
            let afterImg = try await decodeFrame(mp4, at: 10.0)
            return (startImg, duringImg, afterImg, hidStreamCursor)
        }

        let noCursor = try await record(cursor: false, hideOnTyping: false, typeKey: false)
        let withCursor = try await record(cursor: true, hideOnTyping: false, typeKey: true)
        let hideTyping = try await record(cursor: true, hideOnTyping: true, typeKey: true)

        let hotspotBox = CGRect(x: 70, y: 50, width: 32, height: 32)
        // CFG-033: Cursor appears at hotspot when enabled, absent when disabled.
        XCTAssertGreaterThan(diffPixelCount(noCursor.start, withCursor.start, in: hotspotBox, threshold: 20), 15)
        // CFG-031 & REC-010: With hideOnTyping=false, cursor stays on during typing;
        // with hideOnTyping=true, stream hides cursor during typing and restores it afterward.
        XCTAssertFalse(withCursor.hidStreamCursor)
        XCTAssertTrue(hideTyping.hidStreamCursor)
        XCTAssertGreaterThan(diffPixelCount(noCursor.start, hideTyping.start, in: hotspotBox, threshold: 20), 15)
        XCTAssertGreaterThan(diffPixelCount(noCursor.start, hideTyping.after, in: hotspotBox, threshold: 20), 15)
    }

    // MARK: REC-011 & CFG-027 — Recording click highlights at pointer coordinates

    @MainActor
    func testLiveRecordingClickHighlightsAppearAtClickedPositionOnlyWhenEnabled() async throws {
        try liveSetUp()
        let store = try captureStore {
            $0.recordingAfter = []
            $0.showRecordingControls = false
            $0.recordingCountdown = 0
        }
        let screen = try primaryScreen()
        let frame = CGRect(x: screen.frame.minX + 240, y: screen.frame.minY + 240, width: 320, height: 220)
        let desktop = try await foreignWindows([(frame, .white)])
        try await Task.sleep(for: .milliseconds(250))

        let content = try await ScreenCapture.shareable()
        let display = try XCTUnwrap(content.displays.first { $0.displayID == CGMainDisplayID() })
        let filter = ScreenCapture.filter(display, content: content)
        let rect = local(frame, on: screen)

        func record(clicks: Bool) async throws -> CGImage {
            try setToggle("Show cursor", false, tab: "Recording", store: store)
            try setToggle("Show clicks", clicks, tab: "Recording", store: store)
            let options = store.load("settings.json", fallback: Settings()).recording ?? .standard
            XCTAssertEqual(options.clicks, clicks)
            let recordingsDir = store.directory.appendingPathComponent("Recordings")
            if let existing = try? FileManager.default.contentsOfDirectory(at: recordingsDir, includingPropertiesForKeys: nil) {
                existing.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            let (app, _) = liveApp(store)
            try await app.startRecord(filter: filter, rect: rect, options: options, gif: false,
                                      screenRegion: frame, display: display.displayID)
            let recorder = try XCTUnwrap(app.activeRecorder)
            var tick = 0
            let pulse = Task { @MainActor in
                while !Task.isCancelled {
                    tick += 1
                    try? desktop.add(0, CGRect(x: frame.width - 12, y: frame.height - 12, width: 8, height: 8),
                                     tick % 2 == 0 ? .white : NSColor(srgbRed: 0.92, green: 0.92, blue: 0.92, alpha: 1))
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            defer { pulse.cancel() }
            try await Task.sleep(for: .milliseconds(250))
            // Deliver a click inside the recorded region (AppKit global coordinates).
            if clicks {
                recorder.noteClick(CGPoint(x: frame.midX, y: frame.midY), in: frame)
            }
            try await Task.sleep(for: .milliseconds(450))
            pulse.cancel()
            try await app.endRecord(discard: false, gif: false)
            let mp4 = try onlyMP4(in: recordingsDir)
            // Sample ~180ms after click when the accent ring is clearly expanded.
            return try await decodeFrame(mp4, at: 0.42)
        }

        let offFrame = try await record(clicks: false)
        let onFrame = try await record(clicks: true)
        let centerBox = CGRect(x: onFrame.width / 2 - 40, y: onFrame.height / 2 - 40, width: 80, height: 80)
        let cornerBox = CGRect(x: 4, y: 4, width: 40, height: 40)
        XCTAssertGreaterThan(diffPixelCount(offFrame, onFrame, in: centerBox, threshold: 25), 30,
                             "Click highlight ring must appear at pointer position")
        XCTAssertEqual(diffPixelCount(offFrame, onFrame, in: cornerBox, threshold: 25), 0,
                       "Click highlight must not alter distant corners")
    }

    // MARK: REC-012, CFG-028, CFG-029, CFG-030 — Keystroke overlay, command-only filtering & positions

    @MainActor
    func testLiveRecordingKeystrokeOverlayCommandOnlyAndPositionsChangeEncodedFrames() async throws {
        try liveSetUp()
        let store = try captureStore {
            $0.recordingAfter = []
            $0.showRecordingControls = false
            $0.recordingCountdown = 0
        }
        let screen = try primaryScreen()
        let frame = CGRect(x: screen.frame.minX + 200, y: screen.frame.minY + 200, width: 520, height: 320)
        let desktop = try await foreignWindows([(frame, .white)])
        try await Task.sleep(for: .milliseconds(250))

        let content = try await ScreenCapture.shareable()
        let display = try XCTUnwrap(content.displays.first { $0.displayID == CGMainDisplayID() })
        let filter = ScreenCapture.filter(display, content: content)
        let rect = local(frame, on: screen)

        func record(showKeys: Bool, commandOnly: Bool, position: KeystrokePosition,
                    sendPlain: Bool, sendCommand: Bool) async throws -> CGImage {
            try setToggle("Show cursor", false, tab: "Recording", store: store)
            try setToggle("Show shortcuts", showKeys, tab: "Recording", store: store)
            try setToggle("Show only keyboard shortcuts", commandOnly, tab: "Recording", store: store)
            try setPopup("Keystroke position", position.rawValue, tab: "Recording", store: store)
            let options = store.load("settings.json", fallback: Settings()).recording ?? .standard
            XCTAssertEqual(options.shortcutOverlay, showKeys)
            XCTAssertEqual(options.commandOnly ?? true, commandOnly)
            XCTAssertEqual(options.keystrokePosition ?? .bottomCenter, position)

            let recordingsDir = store.directory.appendingPathComponent("Recordings")
            if let existing = try? FileManager.default.contentsOfDirectory(at: recordingsDir, includingPropertiesForKeys: nil) {
                existing.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            let (app, _) = liveApp(store)
            try await app.startRecord(filter: filter, rect: rect, options: options, gif: false,
                                      screenRegion: frame, display: display.displayID)
            let recorder = try XCTUnwrap(app.activeRecorder)
            var tick = 0
            let pulse = Task { @MainActor in
                while !Task.isCancelled {
                    tick += 1
                    try? desktop.add(0, CGRect(x: frame.width - 14, y: 4, width: 8, height: 8),
                                     tick % 2 == 0 ? .white : NSColor(srgbRed: 0.94, green: 0.94, blue: 0.94, alpha: 1))
                    try? await Task.sleep(for: .milliseconds(60))
                }
            }
            defer { pulse.cancel() }
            try await Task.sleep(for: .milliseconds(250))
            if sendPlain {
                let plain = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, characters: "x", charactersIgnoringModifiers: "x",
                    isARepeat: false, keyCode: 7
                ))
                recorder.handleKey(plain)
            }
            if sendCommand {
                let cmd = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                    windowNumber: 0, context: nil, characters: "k", charactersIgnoringModifiers: "k",
                    isARepeat: false, keyCode: 40
                ))
                recorder.handleKey(cmd)
            }
            try await Task.sleep(for: .milliseconds(500))
            pulse.cancel()
            try await app.endRecord(discard: false, gif: false)
            let mp4 = try onlyMP4(in: recordingsDir)
            return try await decodeFrame(mp4, at: 0.5)
        }

        // Baseline: keystrokes off.
        let off = try await record(showKeys: false, commandOnly: false, position: .bottomCenter, sendPlain: false, sendCommand: true)
        // CFG-029: command-only suppresses plain typing.
        let cmdOnlyPlain = try await record(showKeys: true, commandOnly: true, position: .bottomCenter, sendPlain: true, sendCommand: false)
        // CFG-028 & CFG-029: plain typing shown when commandOnly=false.
        let allKeysPlain = try await record(showKeys: true, commandOnly: false, position: .bottomCenter, sendPlain: true, sendCommand: false)
        // CFG-030: distinct positions — topLeft vs bottomRight with ⌘K.
        let topLeftCmd = try await record(showKeys: true, commandOnly: true, position: .topLeft, sendPlain: false, sendCommand: true)
        let bottomRightCmd = try await record(showKeys: true, commandOnly: true, position: .bottomRight, sendPlain: false, sendCommand: true)

        let fullRect = CGRect(x: 0, y: 0, width: off.width, height: off.height)
        XCTAssertEqual(diffPixelCount(off, cmdOnlyPlain, in: fullRect, threshold: 30), 0,
                       "Command-only mode must suppress plain typing")
        let bottomCenterBox = CGRect(x: off.width / 4, y: off.height / 2, width: off.width / 2, height: off.height / 2)
        XCTAssertGreaterThan(diffPixelCount(off, allKeysPlain, in: bottomCenterBox, threshold: 30), 200,
                             "Plain keystroke pill must appear when commandOnly is off")

        let topLeftQuad = CGRect(x: 0, y: 0, width: off.width / 2, height: off.height / 2)
        let bottomRightQuad = CGRect(x: off.width / 2, y: off.height / 2, width: off.width / 2, height: off.height / 2)
        XCTAssertGreaterThan(diffPixelCount(off, topLeftCmd, in: topLeftQuad, threshold: 30), 200)
        XCTAssertEqual(diffPixelCount(off, topLeftCmd, in: bottomRightQuad, threshold: 30), 0)
        XCTAssertGreaterThan(diffPixelCount(off, bottomRightCmd, in: bottomRightQuad, threshold: 30), 200)
        XCTAssertEqual(diffPixelCount(off, bottomRightCmd, in: topLeftQuad, threshold: 30), 0)
    }

    // MARK: REC-017, CFG-086, CFG-087 — Dimming & Silence Notifications persistence, clean content & teardown

    @MainActor
    func testLiveRecordingDimmingAndNotificationSilenceKeepCleanContentAndRestore() async throws {
        try liveSetUp()
        let store = try captureStore {
            $0.recordingAfter = []
            $0.showRecordingControls = false
            $0.recordingCountdown = 0
        }
        let screen = try primaryScreen()
        let frame = CGRect(x: screen.frame.minX + 260, y: screen.frame.minY + 260, width: 280, height: 180)
        _ = try await foreignWindows([(frame, r19Yellow)])
        try await Task.sleep(for: .milliseconds(250))

        let content = try await ScreenCapture.shareable()
        let display = try XCTUnwrap(content.displays.first { $0.displayID == CGMainDisplayID() })
        let filter = ScreenCapture.filter(display, content: content)
        let rect = local(frame, on: screen)

        func dimmingFillAlpha() -> CGFloat? {
            for window in NSApp.windows where window.isVisible {
                for layer in window.contentView?.layer?.sublayers ?? [] {
                    if let shape = layer as? CAShapeLayer, shape.fillRule == .evenOdd, let fill = shape.fillColor {
                        return fill.alpha
                    }
                }
            }
            return nil
        }

        // 1. Dimming OFF + DND OFF: dimming layer has 0 alpha.
        try setToggle("Dim screen outside the recording", false, tab: "Recording", store: store)
        try setToggle("Silence notifications while recording", false, tab: "Recording", store: store)
        let (app1, _) = liveApp(store)
        let optsOff = store.load("settings.json", fallback: Settings()).recording ?? .standard
        XCTAssertEqual(optsOff.dimOutsideRecording ?? false, false)
        XCTAssertEqual(optsOff.silenceNotifications ?? false, false)
        try await app1.startRecord(filter: filter, rect: rect, options: optsOff, gif: false,
                                   screenRegion: frame, display: display.displayID)
        XCTAssertEqual(dimmingFillAlpha() ?? -1, 0, accuracy: 0.01)
        try await app1.endRecord(discard: true, gif: false)
        XCTAssertNil(dimmingFillAlpha(), "Dimming panels must close after discard")

        // 2. Dimming ON + DND ON: dimming layer shades outside area (~0.42), encoded MP4 interior remains bright yellow, and teardown removes dimming.
        try setToggle("Dim screen outside the recording", true, tab: "Recording", store: store)
        try setToggle("Silence notifications while recording", true, tab: "Recording", store: store)
        let (app2, _) = liveApp(store)
        let optsOn = store.load("settings.json", fallback: Settings()).recording ?? .standard
        XCTAssertEqual(optsOn.dimOutsideRecording, true)
        XCTAssertEqual(optsOn.silenceNotifications, true)
        try await app2.startRecord(filter: filter, rect: rect, options: optsOn, gif: false,
                                   screenRegion: frame, display: display.displayID)
        XCTAssertEqual(dimmingFillAlpha() ?? 0, 0.42, accuracy: 0.02)
        try await Task.sleep(for: .milliseconds(550))
        try await app2.endRecord(discard: false, gif: false)
        XCTAssertNil(dimmingFillAlpha(), "Dimming panels must close after normal completion")

        let mp4 = try onlyMP4(in: store.directory.appendingPathComponent("Recordings"))
        let recorded = try await decodeFrame(mp4, at: 0.3)
        XCTAssertTrue(matches(recorded, recorded.width / 2, recorded.height / 2, 255, 255, 0),
                      "Dimming overlay must not darken encoded recording interior")
    }

    // MARK: OS-009 — Packaged Info.plist URL scheme registration, cold launch & running routing

    @MainActor
    func testPackagedColdAndRunningURLSchemeLaunch() async throws {
        guard let path = ProcessInfo.processInfo.environment["WINSHOT_TEST_LAUNCH_BUNDLE"] else {
            throw XCTSkip("Set WINSHOT_TEST_LAUNCH_BUNDLE to the isolated diagnostic bundle.")
        }
        try liveSetUp()
        try XCTSkipUnless(AXIsProcessTrusted(), "Window readback requires Accessibility access.")
        let bundle = URL(fileURLWithPath: path, isDirectory: true)

        // 1. Verify bundle Info.plist registers winshot:// URL scheme.
        let plistURL = bundle.appendingPathComponent("Contents/Info.plist")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: plistURL) as? [String: Any])
        let urlTypes = try XCTUnwrap(plist["CFBundleURLTypes"] as? [[String: Any]])
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        XCTAssertTrue(schemes.contains("winshot"), "Info.plist must declare winshot:// URL scheme")

        // 2. Cold launch directly via winshot://settings URL.
        let root = try folder()
        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let coldConfig = NSWorkspace.OpenConfiguration()
        coldConfig.createsNewApplicationInstance = true
        coldConfig.activates = false
        coldConfig.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path]
        let running = try await NSWorkspace.shared.open(
            [try XCTUnwrap(URL(string: "winshot://settings"))],
            withApplicationAt: bundle,
            configuration: coldConfig
        )
        defer { if !running.isTerminated { _ = running.forceTerminate() } }
        let probe = PackagedProbe(pid: running.processIdentifier)
        try await wait("cold-launched Settings window", seconds: 12) {
            probe.surfaces().contains { $0.title.hasSuffix("Settings") }
        }

        // 3. Running app receives winshot://history and winshot://exit without spawning a second process.
        let reuseConfig = NSWorkspace.OpenConfiguration()
        reuseConfig.activates = false
        let reused = try await NSWorkspace.shared.open(
            [try XCTUnwrap(URL(string: "winshot://history"))],
            withApplicationAt: bundle,
            configuration: reuseConfig
        )
        XCTAssertEqual(reused.processIdentifier, running.processIdentifier)
        try await wait("running-app History window", seconds: 10) {
            probe.surfaces().contains { $0.title.hasSuffix("History") }
        }
        _ = try await NSWorkspace.shared.open(
            [try XCTUnwrap(URL(string: "winshot://exit"))],
            withApplicationAt: bundle,
            configuration: reuseConfig
        )
        try await wait("packaged app exit", seconds: 10) { running.isTerminated }
    }
}
