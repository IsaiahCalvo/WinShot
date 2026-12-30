import AppKit
import AVFoundation
import ScreenCaptureKit
import WinShotStartup
import XCTest
@testable import WinShotX

final class CaptureSessionTests: Round18LiveCase {
    @MainActor
    func testScrollingUsesPickerExclusionsAndWindowBackingScale() {
        let display = CGRect(x: -1440, y: -100, width: 1440, height: 900)
        func entry(_ id: Int, _ frame: CGRect, _ layer: Int, _ owner: String) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: 1,
             kCGWindowBounds as String: frame.dictionaryRepresentation,
             kCGWindowAlpha as String: 1, kCGWindowLayer as String: layer,
             kCGWindowOwnerName as String: owner, kCGWindowName as String: "Grammarly"]
        }
        let entries = [
            entry(1, CGRect(x: -36, y: -100, width: 36, height: 900), 5, "Superhuman Go"),
            entry(2, display.divided(atDistance: 450, from: .minYEdge).slice, 2147483628, "Vorssaint"),
            entry(3, display, 0, "Document")
        ]
        XCTAssertEqual(ScrollingCapture.windows(entries, excluding: 0, displays: [display]).map(\.0), [3])
        let box = CGRect(x: -240.5, y: 75.5, width: 240, height: 300)
        XCTAssertEqual(ScreenCapture.ScrollSnapshot.windowPixels(box, in: display, scale: 2),
                       CGRect(x: 2399, y: 351, width: 480, height: 600))
    }

    @MainActor
    func testGIFReturnAndResizeSurviveFocusChangeWithoutRequestingInputs() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let region = CGRect(x: screen.frame.midX - 160, y: screen.frame.midY - 100, width: 320, height: 200)
        var options = RecordingOptions.standard
        options.microphone = true
        options.camera = true
        options.systemAudio = true
        let choice = RecordingChoice(pixels: CGSize(width: 640, height: 400), defaults: options, preferGIF: true,
                                     region: region, screen: screen.frame, microphones: [], cameras: [])
        let task = Task { try await choice.run(near: region) }
        defer { task.cancel(); choice.close() }
        try await wait("recording setup") { choice.panel.isVisible }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertTrue(choice.panel.isVisible)
        let editor = try XCTUnwrap(choice.editor)
        editor.set(region.insetBy(dx: 10, dy: 10))
        XCTAssertEqual(choice.dimensionsText, "600 × 360 px")
        let gif = try XCTUnwrap(button("Record GIF")?.1)
        XCTAssertTrue(gif.keyEquivalentModifierMask.isEmpty)
        XCTAssertEqual(button("Record video")?.1.keyEquivalentModifierMask, .option)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: editor.window?.windowNumber ?? 0, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        let panel = try XCTUnwrap(editor.window as? RecordingPanel)
        guard panel.onKey?(key) == true else { return XCTFail("Return did not confirm the region") }
        let (chosen, isGIF) = try await task.value
        XCTAssertTrue(isGIF)
        XCTAssertFalse(chosen.microphone || chosen.camera || chosen.systemAudio)
        var provider = CapturePermissions.Provider.live
        provider.state = { _ in XCTFail("Unexpected recording input permission check"); return .denied }
        try await CapturePermissions.ensureRecordingInputs(options: chosen, provider: provider)
        XCTAssertFalse(panel.isVisible || choice.panel.isVisible)
    }

    @MainActor
    func testUnsettledAutoScrollStopsBeforeNextWheelEventAndPermissionDenialKeepsManualMode() async throws {
        _ = NSApplication.shared
        let region = try XCTUnwrap(NSScreen.main).frame.insetBy(dx: 100, dy: 100)
        var permitted = false, frame = false, steps = 0
        let images = try [0.2, 0.7].map { shade -> CGImage in
            let context = try XCTUnwrap(Images.context(160, 128))
            context.setFillColor(gray: shade, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 128))
            return try XCTUnwrap(context.makeImage())
        }
        let source = ScrollSource(image: { frame.toggle(); return images[frame ? 1 : 0] },
                                  isVisible: { true }, pointerInside: { true }, canAutoScroll: { permitted },
                                  post: { _, _ in steps += 1 })
        let session = ScrollingCapture(source: source, rect: region, region: region, direction: nil)
        let task = Task { try await session.run() }
        defer { task.cancel() }
        try await wait("scrolling setup") { session.panel != nil }
        session.start(auto: true)
        XCTAssertFalse(session.automatic)
        XCTAssertTrue(session.previewCaption.stringValue.contains("manually"))
        permitted = true
        session.toggleAuto()
        try await wait("manual fallback") { !session.automatic }
        XCTAssertEqual(steps, 1)
        session.cancel()
        let result = try await task.value
        XCTAssertNil(result)
    }

    @MainActor
    func testLiveRecordingAndGIFPublishAfterStillFramesAndPause() async throws {
        try liveSetUp()
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let frame = CGRect(x: screen.frame.midX - 200, y: screen.frame.midY - 140, width: 400, height: 280)
        let area = local(frame, on: screen).insetBy(dx: 40, dy: 40)
        let desktop = try await foreignWindows([(frame, .red)])
        let alerts = watchAlerts()
        // Use real system audio and, when explicitly enabled, the authorized microphone.
        let mic = ProcessInfo.processInfo.environment["WINSHOT_TEST_MICROPHONE"] == "1"
        if mic { try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized) }
        for gif in [false, true] {
            let store = try captureStore {
                $0.recording = .standard
                $0.recording?.cursor = false
                $0.recording?.systemAudio = true
                $0.recording?.microphone = mic
                $0.recording?.fps = 30
                $0.recordingCountdown = 0
                $0.recordingAfter = [.copy, .thumbnail]
                $0.gifWidth = 320
                $0.gifFPS = 10
                $0.showRecordingControls = true
                $0.showRecordingTimer = true
            }
            let (app, board) = liveApp(store)
            defer { app.commandTask?.cancel() }
            try desktop.paint(0, .red)
            if gif {
                app.runCommand("record-gif")
            } else {
                let menu = NSMenu()
                app.menuNeedsUpdate(menu)
                let index = menu.indexOfItem(withTitle: "Record screen")
                guard index >= 0 else { return XCTFail("Missing recording menu item") }
                menu.performActionForItem(at: index)
            }
            try drag(try await selector(on: screen), area)
            try await wait("setup") { self.button("Record video") != nil }
            let setup = try XCTUnwrap(button("Record video")?.0)
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            XCTAssertTrue(setup.isVisible)
            try await click(gif ? "Record GIF" : "Record video")
            try await wait("recording HUD") { self.button("Stop") != nil }
            let hud = try XCTUnwrap(button("Stop")?.0)
            let timer = try XCTUnwrap(views(try XCTUnwrap(hud.contentView), NSTextField.self)
                .first { $0.accessibilityLabel() == "Elapsed time" })
            try await Task.sleep(for: .milliseconds(1250))
            XCTAssertEqual(timer.stringValue, "00:01")
            try await click("Pause or resume")
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(timer.stringValue, "00:01")
            try await click("Pause or resume")
            try desktop.paint(0, NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
            try await Task.sleep(for: .milliseconds(1200))
            XCTAssertEqual(timer.stringValue, "00:02")
            try await click("Stop")
            try await wait("published media") { !app.isRecording }
            XCTAssertFalse(hud.isVisible)
            XCTAssertFalse(NSApp.windows.contains { $0.isVisible && $0 is RecordingPanel })
            XCTAssertTrue(NSApp.windows.contains { $0.isVisible && $0.title == "Quick Access" })
            let url = try XCTUnwrap((board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first)
            XCTAssertEqual(url.pathExtension, gif ? "gif" : "mp4")
            let first: CGImage, last: CGImage
            if gif {
                let source = try GIFSource(url: url)
                print("Live GIF", source.count, source.duration)
                XCTAssertGreaterThan(source.count, 15)
                XCTAssertEqual(source.duration, 2.45, accuracy: 0.4)
                first = try source.frame(0)
                last = try source.frame(source.count - 1)
                XCTAssertEqual([first.width, first.height], [320, 200])
            } else {
                let asset = AVURLAsset(url: url)
                let audio = try await asset.loadTracks(withMediaType: .audio)
                XCTAssertEqual(audio.count, 1)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                let size = try await XCTUnwrap(tracks.first).load(.naturalSize)
                let duration = try await asset.load(.duration)
                print("Live MP4", size, duration.seconds)
                XCTAssertEqual(size, CGSize(width: area.width * screen.backingScaleFactor,
                                            height: area.height * screen.backingScaleFactor))
                XCTAssertEqual(duration.seconds, 2.45, accuracy: 0.4)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
                first = try await generator.image(at: .zero).image
                last = try await generator.image(at: CMTimeMultiplyByFloat64(duration, multiplier: 0.9)).image
            }
            XCTAssertTrue(matches(first, 40, 40, 255, 0, 0))
            let green = try XCTUnwrap(ScreenColor.sample(last, x: 40, y: 40))
            XCTAssertGreaterThan(Int(green.green) - Int(green.red), 100)
            XCTAssertGreaterThan(Int(green.green) - Int(green.blue), 100)
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        XCTAssertEqual(alerts.messages, [])
    }

    @MainActor
    func testLiveAllInOneRestartDiscardAndRetinaDimensions() async throws {
        try liveSetUp()
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let store = try captureStore {
            $0.recording = .standard
            $0.recording?.scaleHiDPI = true
            $0.recordingAfter = []
            $0.recordingCountdown = 0
            $0.showRecordingControls = true
        }
        let (app, _) = liveApp(store)
        defer { app.commandTask?.cancel() }
        let prompts = watchAlerts()
        var confirmed: [String] = []
        app.confirmTakeLoss = { confirmed.append($0); return true }
        let frame = CGRect(x: screen.frame.midX - 200, y: screen.frame.midY - 140, width: 400, height: 280)
        _ = try await foreignWindows([(frame, .blue)])
        app.runCommand("all-in-one")
        let view = try await selector(on: screen)
        try XCTUnwrap(view.dockButtons.first { $0.title == "Recording" }).performClick(nil)
        try drag(view, local(frame, on: screen).insetBy(dx: 40, dy: 40))
        try await wait("recording options") { self.button("Record video") != nil }
        let root = try XCTUnwrap(button("Record video")?.0.contentView)
        XCTAssertTrue(views(root, NSTextField.self).contains { $0.stringValue == "320 × 200 px" })
        try await click("Record video")
        try await wait("initial take") { app.isRecording }
        let first = try XCTUnwrap(app.activeRecorder)
        XCTAssertEqual(first.outputSize, CGSize(width: 320, height: 200))
        try await Task.sleep(for: .milliseconds(550))
        try await click("Restart")
        try await wait("replacement take") { app.isRecording && app.activeRecorder !== first }
        try await Task.sleep(for: .milliseconds(450))
        try await click("Discard")
        try await wait("discard") { !app.isRecording }
        try await wait("HUD teardown") { !NSApp.windows.contains { $0.isVisible && $0 is RecordingPanel } }
        XCTAssertEqual(confirmed, ["Restart", "Discard"])
        XCTAssertEqual(prompts.messages, [])
        let files = store.directory.appendingPathComponent("Recordings")
        let movies = try FileManager.default.contentsOfDirectory(atPath: files.path).filter { $0.hasSuffix(".mp4") }
        XCTAssertEqual(movies.count, 1, "Discard keeps the pre-restart take recoverable")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: files.appendingPathComponent("Pending").path).isEmpty)
    }

    @MainActor
    func testLiveScrollViewManualAutoAndCancel() async throws {
        try liveSetUp()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1"
                          && AXIsProcessTrusted() && CGPreflightPostEventAccess(),
                          "The wheel test moves the pointer and needs Accessibility access.")
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let frame = CGRect(x: screen.frame.midX - 240, y: screen.frame.midY - 200, width: 480, height: 400)
        let area = local(frame, on: screen).insetBy(dx: 40, dy: 40)
        let desktop = try await foreignWindows([(frame, .white)], level: .normal)
        let scale = Int(screen.backingScaleFactor)
        let original = try XCTUnwrap(CGEvent(source: nil)).location
        defer { CGWarpMouseCursorPosition(original) }
        let alerts = watchAlerts()
        var manual: CGImage?
        for mode in ["cancel", "manual", "auto"] {
            try desktop.pane(0, to: 0)
            let store = try captureStore { $0.after = [.save, .thumbnail] }
            let (app, _) = liveApp(store)
            defer { app.commandTask?.cancel() }
            app.run(CommandRequest(.scrolling))
            try drag(try await selector(on: screen), area)
            try await click("Start capture")
            let hud = try XCTUnwrap(button("Done · Enter")?.0)
            let panel = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0 is ScrollPreviewPanel })
            let preview = try XCTUnwrap(views(try XCTUnwrap(panel.contentView), ScrollPreviewView.self).first)
            try await wait("first frame") { preview.extent > 0 }
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertEqual(preview.extent, 320 * scale)
            if mode == "cancel" {
                try await click("Cancel · Esc")
            } else {
                if mode == "auto" {
                    CGWarpMouseCursorPosition(CGPoint(x: area.midX, y: area.midY))
                    try await click("Auto-Scroll")
                    try await wait("auto-scroll to the last row", seconds: 12) { preview.extent >= 800 * scale }
                } else {
                    for offset in stride(from: 80, through: 480, by: 80) {
                        try desktop.pane(0, to: offset)
                        try await wait("manual scroll to \(offset)") { preview.extent == (320 + offset) * scale }
                    }
                }
                try await click("Done · Enter")
            }
            try await finishCommand(app)
            XCTAssertFalse(hud.isVisible)
            XCTAssertFalse(panel.isVisible)
            XCTAssertFalse(NSApp.windows.contains { $0.isVisible && $0 is RecordingPanel })
            let directory = store.directory.appendingPathComponent("Saved")
            let output = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            if mode == "cancel" { XCTAssertTrue(output.isEmpty); continue }
            XCTAssertEqual(output.count, 1)
            let file = try XCTUnwrap(output.first)
            XCTAssertEqual(file.pathExtension, "png")
            let image = try XCTUnwrap(Images.decode(Data(contentsOf: file)))
            print("Live scroll", mode, image.width, image.height)
            XCTAssertEqual([image.width, image.height], [400 * scale, 800 * scale])
            XCTAssertTrue(NSApp.windows.contains { $0.isVisible && $0.title == "Quick Access" })
            for y in 0..<800 {
                let line = (y + 40) / 12
                var seed = UInt64(line * 131 + 17 + 7) &* 0x9E3779B97F4A7C15
                seed ^= seed >> 29
                guard matches(image, 8, y * scale, Int(seed & 255), Int((seed >> 8) & 255),
                              Int((seed >> 16) & 255), tolerance: 4) else {
                    return XCTFail("Incorrect \(mode) document row \(y)")
                }
            }
            if let manual {
                let a = try XCTUnwrap(manual.dataProvider?.data) as Data
                let b = try XCTUnwrap(image.dataProvider?.data) as Data
                // Display color conversion can dither each channel by a few levels.
                XCTAssertEqual(a.count, b.count)
                XCTAssertTrue(zip(a, b).allSatisfy { abs(Int($0) - Int($1)) <= 4 })
            }
            else { manual = image }
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        XCTAssertEqual(alerts.messages, [])
    }
}
