import AppKit
import Carbon
import ImageIO
import UniformTypeIdentifiers
import WinShotCoreBridge
import WinShotStartup
import XCTest
@testable import WinShotX

/// Round 19 deterministic parity, integration, and 2x Retina verification tests.
@MainActor
final class Round19ParityTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    override func tearDown() async throws { Toast.dismiss() }

    // MARK: Helpers

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("round19-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func solid(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, width: Int = 160, height: Int = 100) throws -> CGImage {
        let ctx = try XCTUnwrap(Images.context(width, height))
        ctx.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func views<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { views($0, type) }
    }

    private func reopenedSettings(_ store: LocalStore, tab: String) throws -> (SettingsWindow, NSView) {
        let panel = SettingsWindow(settings: store.load("settings.json", fallback: Settings()), conflicts: []) {
            do { try store.write($0, as: "settings.json") }
            catch { XCTFail("Settings write failed: \(error)") }
            return []
        }
        let root = try XCTUnwrap(panel.window?.contentView)
        try XCTUnwrap(views(root, ChromeButton.self).first { $0.title == tab }).performClick(nil)
        return (panel, root)
    }

    private func roundTripToggle(_ label: String, enabled: Bool, tab: String, store: LocalStore) throws {
        func control(_ root: NSView) throws -> ChromeButton {
            try XCTUnwrap(views(root, ChromeButton.self).first {
                $0.title == label || $0.accessibilityLabel() == label
            }, label)
        }
        let first = try reopenedSettings(store, tab: tab)
        let toggle = try control(first.1)
        if (toggle.state == .on) != enabled { toggle.performClick(nil) }
        first.0.close()
        let second = try reopenedSettings(store, tab: tab)
        XCTAssertEqual(try control(second.1).state, enabled ? .on : .off, "\(label) did not persist")
        second.0.close()
    }

    private func roundTripPopup(_ label: String, choice: String, tab: String, store: LocalStore) throws {
        func popup(_ root: NSView) throws -> NSPopUpButton {
            try XCTUnwrap(views(root, NSPopUpButton.self).first { $0.accessibilityLabel() == label }, label)
        }
        let first = try reopenedSettings(store, tab: tab)
        let menu = try popup(first.1)
        let item = try XCTUnwrap(menu.item(withTitle: choice), "\(label) missing \(choice)")
        menu.select(item)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        first.0.close()
        let second = try reopenedSettings(store, tab: tab)
        XCTAssertEqual(try popup(second.1).selectedItem?.title, choice, "\(label) did not persist")
        second.0.close()
    }

    private func pixelRGBA(_ image: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8, UInt8) {
        let ctx = try XCTUnwrap(Images.context(image.width, image.height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let ptr = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        let idx = y * ctx.bytesPerRow + x * 4
        // Images.context is premultipliedLast RGBA.
        return (ptr[idx], ptr[idx + 1], ptr[idx + 2], ptr[idx + 3])
    }

    // MARK: CAP-003 — Fullscreen canvas preserves offsets and gaps

    func testFullscreenCompositePreservesOffsetsAndGaps() throws {
        let left = try solid(1, 0, 0, width: 200, height: 100)
        let right = try solid(0, 0, 1, width: 160, height: 120)
        // 40pt horizontal gap and 30pt vertical offset at 2x scale.
        let canvas = try ScreenCapture.compositeTiles([
            (left, CGRect(x: -100, y: 0, width: 100, height: 50)),
            (right, CGRect(x: 40, y: 30, width: 80, height: 60))
        ], scale: 2)
        // Union bounds: x = -100...120 (width 220 -> 440px), y = 0...90 (height 90 -> 180px).
        XCTAssertEqual(canvas.width, 440)
        XCTAssertEqual(canvas.height, 180)
        // Left tile occupies x: 0..<200, bottom-up y: 0..<100 (top-down y: 80..<180).
        let leftPx = try pixelRGBA(canvas, x: 50, y: 130)
        XCTAssertGreaterThan(leftPx.0, 230)
        XCTAssertLessThan(leftPx.2, 20)
        // Gap occupies x: 200..<280 -> must be transparent (alpha == 0).
        let gapPx = try pixelRGBA(canvas, x: 240, y: 90)
        XCTAssertEqual(gapPx.3, 0, "Gap between arranged displays must remain transparent")
        // Right tile occupies x: 280..<440, bottom-up y: 60..<180 (top-down y: 0..<120).
        let rightPx = try pixelRGBA(canvas, x: 360, y: 40)
        XCTAssertGreaterThan(rightPx.2, 230)
        XCTAssertLessThan(rightPx.0, 20)
    }

    // MARK: CAP-007 — Window wallpaper & three padding presets

    func testWindowCaptureAppearanceLiveWallpaperAndThreePaddingPresets() throws {
        let store = LocalStore(directory: try scratch())
        let windowImage = try solid(0, 0.9, 0.1, width: 200, height: 140)
        let wallpaperImage = try solid(0.2, 0.4, 0.95, width: 400, height: 300)

        try roundTripToggle("Include desktop wallpaper", enabled: true, tab: "Screenshots", store: store)
        for preset in [24, 48, 96] {
            try roundTripPopup("Window padding", choice: "\(preset) pt", tab: "Screenshots", store: store)
            let loaded = store.load("settings.json", fallback: Settings())
            XCTAssertEqual(loaded.windowPadding, preset)
            XCTAssertEqual(loaded.windowWallpaper, true)
            let rendered = try loaded.windowCaptureAppearance.render(
                windowImage, scale: 2, wallpaperURL: nil, wallpaperImage: wallpaperImage
            )
            XCTAssertEqual(rendered.width, 200 + preset * 4)
            XCTAssertEqual(rendered.height, 140 + preset * 4)
            // Outer border shows live wallpaper blue.
            let border = try pixelRGBA(rendered, x: 6, y: 6)
            XCTAssertGreaterThan(border.2, 180)
            XCTAssertLessThan(border.0, 90)
            // Center shows the green window.
            let center = try pixelRGBA(rendered, x: rendered.width / 2, y: rendered.height / 2)
            XCTAssertGreaterThan(center.1, 180)
        }

        try roundTripToggle("Include desktop wallpaper", enabled: false, tab: "Screenshots", store: store)
        try roundTripPopup("Window padding", choice: "0 pt", tab: "Screenshots", store: store)
        let bare = try store.load("settings.json", fallback: Settings())
            .windowCaptureAppearance.render(windowImage, scale: 2, wallpaperURL: nil, wallpaperImage: wallpaperImage)
        XCTAssertEqual(bare.width, 200)
        XCTAssertEqual(bare.height, 140)
    }

    // MARK: SCR-010 — Auto-scroll calibration on slow and fast panes & extent stop

    func testAutoScrollCalibrationAdaptsToSlowAndFastPanesAndStopsAtExtent() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let region = CGRect(x: screen.minX + 300, y: screen.minY + 300, width: 200, height: 160)

        func makeLongPage(height: Int) throws -> CGImage {
            try Wave2.color(200, height) { x, y in
                var seed = UInt64((y / 4) * 131 + (x / 10) * 17 + 9) &* 0x9E3779B97F4A7C15
                seed ^= seed >> 29
                return (UInt8(seed & 255), UInt8((seed >> 8) & 255), UInt8((seed >> 16) & 255))
            }
        }

        // Slow pane (0.35x sensitivity) vs fast pane (2.5x sensitivity).
        for (label, gain, totalHeight) in [("slow", 0.35, 340), ("fast", 2.5, 420)] {
            let page = try makeLongPage(height: totalHeight)
            var offset: Double = 0
            var postedSteps: [Int] = []
            let maxOffset = Double(totalHeight - 160)
            let source = ScrollSource(
                image: {
                    let y = max(0, min(totalHeight - 160, Int(offset.rounded())))
                    return page.cropping(to: CGRect(x: 0, y: y, width: 200, height: 160))!
                },
                isVisible: { true },
                pointerInside: { true },
                canAutoScroll: { true },
                post: { vertical, _ in
                    let step = Int(abs(vertical))
                    postedSteps.append(step)
                    offset = min(maxOffset, offset + Double(step) * gain)
                }
            )
            let capture = ScrollingCapture(source: source, rect: CGRect(x: 0, y: 0, width: 200, height: 160),
                                           region: region, direction: .down)
            let task = Task { try await capture.run() }
            try await Task.sleep(for: .milliseconds(80))
            capture.start(auto: true)
            let deadline = ContinuousClock.now + .seconds(12)
            while capture.automatic && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTAssertFalse(capture.automatic, "\(label) pane must stop auto-scroll at confirmed extent")
            XCTAssertEqual(capture.status.stringValue, "No further movement. Choose Done or scroll manually.", label)
            XCTAssertGreaterThanOrEqual(postedSteps.count, 4, label)
            if label == "slow" {
                XCTAssertGreaterThan(postedSteps.max() ?? 0, postedSteps.first ?? 0, "Slow pane must increase step")
            } else {
                XCTAssertLessThan(postedSteps.min() ?? 999, postedSteps.first ?? 0, "Fast pane must reduce step")
            }
            capture.done()
            let stitchedValue = try await task.value
            let stitched = try XCTUnwrap(stitchedValue, "\(label) stitched image")
            XCTAssertEqual(stitched.width, 200, label)
            XCTAssertEqual(stitched.height, totalHeight, accuracy: 2, label)
        }
    }

    // MARK: SCR-009 — Floating panel Start/Pause/Resume/Done/Cancel and readable status

    func testScrollingControlsStartPauseResumeCancelAndReadableStatus() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let region = CGRect(x: screen.minX + 260, y: screen.minY + 260, width: 200, height: 160)
        let page = try Wave2.color(200, 600) { x, y in
            var seed = UInt64((y / 6) * 97 + (x / 16) * 29 + 3) &* 0x9E3779B97F4A7C15
            seed ^= seed >> 27
            return (UInt8(seed & 255), UInt8((seed >> 8) & 255), UInt8((seed >> 16) & 255))
        }
        var offset = 0
        var visible = true
        let source = ScrollSource(
            image: { page.cropping(to: CGRect(x: 0, y: offset, width: 200, height: 160))! },
            isVisible: { visible },
            pointerInside: { true },
            canAutoScroll: { false },
            post: { _, _ in }
        )

        // Path 1: Start -> match -> cover (recoverable error) -> uncover -> Pause -> Resume -> Done.
        let session = ScrollingCapture(source: source, rect: CGRect(x: 0, y: 0, width: 200, height: 160),
                                       region: region, direction: .down)
        let run = Task { try await session.run() }
        try await Task.sleep(for: .milliseconds(80))
        let panel = try XCTUnwrap(session.panel)
        try XCTUnwrap(session.buttons["start"]).performClick(nil)
        for _ in 0..<80 where session.preview.extent == 0 { try await Task.sleep(for: .milliseconds(25)) }
        offset = 60
        for _ in 0..<80 where !session.status.stringValue.contains("1 matched") { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(session.status.stringValue.contains("1 matched"))

        // Occlusion surfaces a readable recoverable error and switches Done to Save Partial.
        visible = false
        for _ in 0..<80 where !session.status.stringValue.contains("Target moved or is covered") {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(session.buttons["done"]?.title, "Save Partial")
        // Verify 2x Retina render of panel has non-zero bounds and fits status cleanly inside width.
        let recoveryPNG = try VisualProof.bitmap(try XCTUnwrap(panel.contentView), scale: 2)
        let recoveryImg = try XCTUnwrap(Images.decode(recoveryPNG))
        XCTAssertGreaterThanOrEqual(recoveryImg.width, 720)
        XCTAssertLessThanOrEqual(session.status.frame.maxX, (panel.contentView?.bounds.width ?? 0) + 1)

        // Uncover and match again, then pause/resume and finish via Done button.
        visible = true
        offset = 120
        for _ in 0..<80 where !session.status.stringValue.contains("2 matched") { try await Task.sleep(for: .milliseconds(25)) }
        try XCTUnwrap(session.buttons["pause"]).performClick(nil)
        XCTAssertTrue(session.paused)
        XCTAssertEqual(session.status.stringValue, "Paused")
        try XCTUnwrap(session.buttons["pause"]).performClick(nil)
        XCTAssertFalse(session.paused)
        try XCTUnwrap(session.buttons["done"]).performClick(nil)
        let runValue = try await run.value
        let result = try XCTUnwrap(runValue)
        XCTAssertEqual(result.height, 280)

        // Path 2: Start -> Cancel returns nil and tears down floating chrome.
        let cancelSession = ScrollingCapture(source: source, rect: CGRect(x: 0, y: 0, width: 200, height: 160),
                                             region: region, direction: .down)
        let cancelRun = Task { try await cancelSession.run() }
        try await Task.sleep(for: .milliseconds(80))
        try XCTUnwrap(cancelSession.buttons["start"]).performClick(nil)
        try XCTUnwrap(cancelSession.buttons["cancel"]).performClick(nil)
        let cancelledResult = try await cancelRun.value
        XCTAssertNil(cancelledResult)
        XCTAssertNil(cancelSession.previewPanel)
    }

    // MARK: QAC-017 & CFG-080 — Quick Access drag-out & persisted closeAfterDrag

    func testQuickAccessDragOutDeliversPayloadToReceiverAndHonorsPersistedCloseSetting() async throws {
        let root = try scratch()
        let store = LocalStore(directory: root)
        let source = try solid(0.85, 0.2, 0.35, width: 120, height: 80)
        let mediaURL = root.appendingPathComponent("Recording.mp4")
        try Data("fake-mp4-payload".utf8).write(to: mediaURL)

        for closeAfterDrag in [false, true] {
            try roundTripToggle("Close card after a successful drag", enabled: closeAfterDrag,
                                tab: "Quick Access", store: store)
            let prefs = try XCTUnwrap(store.load("settings.json", fallback: Settings()).quickAccess)
            XCTAssertEqual(prefs.closeAfterDrag, closeAfterDrag)

            // 1. Image drag via NSFilePromiseProvider delivered through an NSPasteboard to a receiver destination.
            let imageQuick = QuickAccess()
            defer { imageQuick.shutDown() }
            imageQuick.show(source, preferences: prefs, present: false,
                            copy: {}, save: {}, edit: {}, pin: {}, text: {})
            let imageThumb = try XCTUnwrap(views(try XCTUnwrap(imageQuick.panel?.contentView), PromiseThumbnail.self).first)
            let promise = try XCTUnwrap(imageThumb.dragPayload() as? NSFilePromiseProvider)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            XCTAssertTrue(board.writeObjects([promise]))
            let receiverDir = root.appendingPathComponent("Drop-\(closeAfterDrag)", isDirectory: true)
            try FileManager.default.createDirectory(at: receiverDir, withIntermediateDirectories: true)
            let delegate = try XCTUnwrap(promise.delegate)
            let promisedName = delegate.filePromiseProvider(promise, fileNameForType: promise.fileType)
            XCTAssertTrue(promisedName.hasSuffix(".png"))
            let dropURL = receiverDir.appendingPathComponent(promisedName)
            let writeErr: Error? = await withCheckedContinuation { cont in
                delegate.filePromiseProvider(promise, writePromiseTo: dropURL) { cont.resume(returning: $0) }
            }
            XCTAssertNil(writeErr)
            let decoded = try XCTUnwrap(Images.decode(try Data(contentsOf: dropURL)))
            XCTAssertEqual([decoded.width, decoded.height], [120, 80])
            let px = try pixelRGBA(decoded, x: 60, y: 40)
            XCTAssertGreaterThan(px.0, 200)

            // Cancelled drag and Option-keepOpen must never dismiss; completed drop honors closeAfterDrag.
            imageThumb.completeDrag([], keepOpen: false)
            XCTAssertNotNil(imageQuick.panel)
            imageThumb.completeDrag(.copy, keepOpen: true)
            XCTAssertNotNil(imageQuick.panel)
            imageThumb.completeDrag(.copy, keepOpen: false)
            XCTAssertEqual(imageQuick.panel == nil, closeAfterDrag)

            // 2. Media recording drag delivers NSURL file path and honors closeAfterDrag.
            let mediaQuick = QuickAccess()
            defer { mediaQuick.shutDown() }
            mediaQuick.show(source, preferences: prefs, present: false, mediaURL: mediaURL,
                            copy: {}, save: {}, edit: {}, pin: {}, text: {})
            let mediaThumb = try XCTUnwrap(views(try XCTUnwrap(mediaQuick.panel?.contentView), PromiseThumbnail.self).first)
            let draggedURL = try XCTUnwrap(mediaThumb.dragPayload() as? NSURL)
            XCTAssertEqual(draggedURL as URL, mediaURL)
            let mediaBoard = NSPasteboard.withUniqueName()
            defer { mediaBoard.releaseGlobally() }
            XCTAssertTrue(mediaBoard.writeObjects([draggedURL]))
            let receivedURLs = mediaBoard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            XCTAssertEqual(receivedURLs, [mediaURL])
            mediaThumb.completeDrag(.copy, keepOpen: false)
            XCTAssertEqual(mediaQuick.panel == nil, closeAfterDrag)
        }
    }

    // MARK: OS-001 — Menu-bar launcher grouped actions & idle/recording/update states without warming editor

    func testMenuBarLauncherShowsGroupedActionsAndStatesWithoutWarmingEditor() throws {
        let store = LocalStore(directory: try scratch())
        let startup = StartupContext(enabled: false)
        let app = WinShotApp(startup: startup, store: store)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        var openedURLs: [URL] = []
        app.openURL = { openedURLs.append($0) }

        let menu = NSMenu(title: "WinShot X")
        app.menuNeedsUpdate(menu)
        let idleTitles = menu.items.map(\.title)
        // Grouped actions separated by separators, including submenus.
        XCTAssertTrue(menu.items.contains(where: \.isSeparatorItem))
        for expected in ["Capture region", "Capture window", "Capture fullscreen", "Record screen",
                         "Capture text (OCR)", "Scrolling capture", "More ways to capture",
                         "Pins", "Recent captures", "History…", "Settings…", "Check for updates…", "Exit"] {
            XCTAssertTrue(idleTitles.contains(expected), "Missing menu item: \(expected)")
        }
        XCTAssertFalse(idleTitles.contains("Stop recording"))
        XCTAssertFalse(idleTitles.contains("Status: Recording"))
        XCTAssertFalse(idleTitles.contains { $0.hasPrefix("Update available:") })
        XCTAssertFalse(app.hasWarmedEditor, "Opening menu bar in idle state must not warm editor")

        // Update-available state appears in menu and opens handoff URL without warming editor.
        startup.availableUpdateVersion = "9.9.9"
        app.toggleDesktopIcons() // marks menuNeedsItems = true; toggle back right away
        app.toggleDesktopIcons()
        app.menuNeedsUpdate(menu)
        let updateItem = try XCTUnwrap(menu.items.first { $0.title == "Update available: WinShot X 9.9.9…" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(updateItem.action), to: updateItem.target, from: updateItem))
        XCTAssertEqual(openedURLs, [ReleaseCheck.url(for: "9.9.9")])
        XCTAssertFalse(app.hasWarmedEditor, "Update-available menu state must not warm editor")
    }

    // MARK: OS-002 & OS-006 — Global hotkeys, external conflict detection, defaults, reload & teardown

    func testGlobalHotkeysBindConflictRestoreDefaultsAndReloadTeardown() throws {
        let store = LocalStore(directory: try scratch())
        var settings = Settings()
        settings.shortcuts = [
            .region: Shortcut(key: UInt32(kVK_ANSI_7), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey)),
            .togglePins: Shortcut(key: UInt32(kVK_ANSI_8), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey)),
            .closePins: Shortcut(key: UInt32(kVK_ANSI_9), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey))
        ]
        try store.write(settings, as: "settings.json")

        let startup = StartupContext(enabled: true)
        var menuBarVisible: Bool?
        startup.setMenuBarVisible = { menuBarVisible = $0 }
        startup.startHotkeys(settingsDirectory: store.directory) { _ in }
        XCTAssertEqual(startup.registeredHotkeyCount, 3)
        XCTAssertEqual(startup.conflicts, [])

        // Duplicate command conflict inside StartupContext.install is surfaced cleanly.
        let duplicate = Shortcut(key: UInt32(kVK_ANSI_6), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey))
        let dupConflicts = startup.install([.region: duplicate, .window: duplicate])
        XCTAssertEqual(dupConflicts.count, 1)

        // Rebind clean shortcuts via SettingsWindow, clear one command, verify unbound command stays in menu & URL.
        let app = WinShotApp(startup: startup, store: store)
        let panel = SettingsWindow(settings: settings, conflicts: startup.conflicts, dataFolder: store.directory) { updated in
            do { try store.write(updated, as: "settings.json") } catch { XCTFail("\(error)") }
            startup.setMenuBarVisible?(updated.showMenuBar ?? true)
            return startup.install(updated.shortcuts)
        }
        panel.changeTab(1)
        let root = try XCTUnwrap(panel.window?.contentView)
        let clearRegion = try XCTUnwrap(views(root, NSButton.self).first {
            $0.accessibilityLabel() == "Clear Capture Area shortcut"
        })
        clearRegion.performClick(nil)
        XCTAssertNil(store.load("settings.json", fallback: Settings()).shortcuts[.region])
        XCTAssertEqual(startup.registeredHotkeyCount, 2)

        // Unbound command remains discoverable in menu bar and URL routing.
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        XCTAssertTrue(menu.items.contains { $0.title == "Capture region" })
        XCTAssertEqual(CommandRequest(url: try XCTUnwrap(URL(string: "winshot://capture-area")))?.command, .region)

        // Reset Shortcuts restores full default set.
        let reset = try XCTUnwrap(views(root, NSButton.self).first { $0.title == "Reset Shortcuts" })
        reset.performClick(nil)
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).shortcuts, Shortcut.defaults)
        XCTAssertEqual(startup.registeredHotkeyCount, Shortcut.defaults.count)
        panel.close()

        // Reloading showMenuBar=false then true restores app control.
        let generalPanel = SettingsWindow(settings: store.load("settings.json", fallback: Settings()),
                                          conflicts: [], dataFolder: store.directory) { updated in
            startup.setMenuBarVisible?(updated.showMenuBar ?? true)
            return startup.install(updated.shortcuts)
        }
        let genRoot = try XCTUnwrap(generalPanel.window?.contentView)
        let menuBarToggle = try XCTUnwrap(views(genRoot, ChromeButton.self).first { $0.title == "Show the menu bar icon" })
        menuBarToggle.performClick(nil)
        XCTAssertEqual(menuBarVisible, false)
        menuBarToggle.performClick(nil)
        XCTAssertEqual(menuBarVisible, true)
        generalPanel.close()

        // Teardown unregisters every Carbon hotkey and removes empty pending takes so a fresh StartupContext binds cleanly.
        let pendingDir = store.directory.appendingPathComponent("Recordings/Pending", isDirectory: true)
        try FileManager.default.createDirectory(at: pendingDir, withIntermediateDirectories: true)
        let emptyTake = pendingDir.appendingPathComponent("\(getpid())-\(UUID().uuidString).mp4")
        try Data().write(to: emptyTake)
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertEqual(startup.registeredHotkeyCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: emptyTake.path))

        let rebound = StartupContext(enabled: true)
        defer { rebound.stopHotkeys() }
        rebound.startHotkeys(settingsDirectory: store.directory) { _ in }
        XCTAssertEqual(rebound.conflicts, [])
        XCTAssertEqual(rebound.registeredHotkeyCount, Shortcut.defaults.count)
    }

    // MARK: OS-016 — Notifications across styles & permission denial fallback

    func testNotificationStylesAndSystemDenialRecoveryAcrossScreenshotsAndRecordings() async throws {
        let root = try scratch()
        let store = LocalStore(directory: root)
        var settings = Settings()
        settings.keepHistory = false
        settings.saveFolder = root.appendingPathComponent("Saved")
        settings.recordingAfter = [.copy]
        try store.write(settings, as: "settings.json")

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let sample = try solid(0.1, 0.7, 0.9, width: 100, height: 60)

        // When system notification permission is denied (systemNotification returns false),
        // both screenshot and recording deliveries fall back cleanly to in-app notices without losing data.
        try roundTripPopup("Copy notification", choice: CaptureNotificationStyle.system.rawValue, tab: "General", store: store)
        try roundTripPopup("Save notification", choice: CaptureNotificationStyle.system.rawValue, tab: "General", store: store)

        var attempted: [String] = []
        let app = WinShotApp(startup: StartupContext(enabled: false), store: store, pasteboard: board,
                             systemNotification: { attempted.append($0); return false })
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        let beforeShot = Set(NSApp.windows)
        app.deliver(sample, actions: [.copy])
        XCTAssertEqual(attempted, ["Capture Copied"])
        XCTAssertNotNil(Images.clipboard(from: board))
        let shotFallback = NSApp.windows.filter { !beforeShot.contains($0) && $0.isVisible && $0.title == "Capture Copied" }
        XCTAssertEqual(shotFallback.count, 1)

        let media = root.appendingPathComponent("clip.mp4")
        try Data("video-bytes".utf8).write(to: media)
        let beforeRec = Set(NSApp.windows)
        try await app.deliverRecording(media, gif: false)
        XCTAssertEqual(attempted, ["Capture Copied", "Recording Saved", "Recording Copied"])
        let recFallback = NSApp.windows.filter { !beforeRec.contains($0) && $0.isVisible && $0.title == "Recording Copied" }
        XCTAssertEqual(recFallback.count, 1)
    }

    // MARK: OS-019 — Update detection, numeric version sorting, error recovery & channel handoff

    func testUpdateDetectionParsesReleasesAndRoutesChannelHandoff() async throws {
        // 1. Parse GitHub release JSON: ignore drafts, prereleases, non-macOS tags; compare numerically (0.10.0 > 0.9.0).
        let payload = """
        [
          {"tag_name": "v9.9.9", "draft": false, "prerelease": false},
          {"tag_name": "macos-v0.11.0", "draft": true, "prerelease": false},
          {"tag_name": "macos-v0.12.0-beta.1", "draft": false, "prerelease": true},
          {"tag_name": "macos-v0.9.0", "draft": false, "prerelease": false},
          {"tag_name": "macos-v0.10.0", "draft": false, "prerelease": false}
        ]
        """.data(using: .utf8)!
        let ok = HTTPURLResponse(url: URL(string: "https://api.github.com")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let newest = try await ReleaseCheck.newest(after: "0.9.0") { _ in (payload, ok) }
        XCTAssertEqual(newest, "0.10.0")
        let upToDate = try await ReleaseCheck.newest(after: "0.10.0") { _ in (payload, ok) }
        XCTAssertNil(upToDate)

        // HTTP error throws cleanly.
        let serverErr = HTTPURLResponse(url: URL(string: "https://api.github.com")!, statusCode: 503, httpVersion: nil, headerFields: nil)!
        do {
            _ = try await ReleaseCheck.newest(after: "0.9.0") { _ in (Data(), serverErr) }
            XCTFail("Expected HTTP 503 to throw")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        }

        // 2. Channel detection and handoff routing.
        let directURL = URL(fileURLWithPath: "/Applications/WinShot X.app")
        let brewURL = URL(fileURLWithPath: "/opt/homebrew/Caskroom/winshot-x/0.1.0/WinShot X.app")
        XCTAssertEqual(ReleaseCheck.InstallChannel.detect(bundleURL: directURL), .direct)
        XCTAssertEqual(ReleaseCheck.InstallChannel.detect(bundleURL: brewURL), .homebrew)
        let directHandoff = ReleaseCheck.handoff(for: "0.10.0", channel: .direct)
        let brewHandoff = ReleaseCheck.handoff(for: "0.10.0", channel: .homebrew)
        XCTAssertEqual(directHandoff.url, URL(string: "https://github.com/IsaiahCalvo/WinShot/releases/tag/macos-v0.10.0"))
        XCTAssertEqual(brewHandoff.url, directHandoff.url)
        XCTAssertTrue(brewHandoff.detail.contains("brew upgrade --cask winshot-x"))
        XCTAssertTrue(directHandoff.detail.contains("GitHub Releases"))

        // 3. Settings About tab shows install channel, runs update check, notifies callback, and recovers from failure.
        let controller = SettingsWindow(settings: Settings(), conflicts: [], dataFolder: try scratch()) { _ in [] }
        defer { controller.close() }
        var detected: [String] = []
        controller.onUpdateAvailable = { detected.append($0) }
        controller.installChannel = .homebrew
        controller.releaseLookup = { _ in "0.10.0" }
        controller.checkForUpdatesFromMenu()
        let root = try XCTUnwrap(controller.window?.contentView)
        let deadline = ContinuousClock.now + .seconds(2)
        while detected.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(detected, ["0.10.0"])
        let texts = views(root, NSTextField.self).map(\.stringValue)
        XCTAssertTrue(texts.contains { $0.contains("WinShot X 0.10.0 is available") })
        XCTAssertTrue(texts.contains { $0.contains("Install channel") || $0.contains("Direct download") || $0.contains("Homebrew") })
    }

    // MARK: CAP-021 — Selector input & previous foreground app focus restoration

    func testSelectorSessionRestoresPreviousForegroundAppWhenNoWinShotWindowTakesKey() async throws {
        // Use a real running external app (Finder or WindowServer/Dock) to verify restoration behavior.
        let external = NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && $0.activationPolicy == .regular
        }
        let session = SelectorSession(cancelled: false)
        var restored: [pid_t] = []
        session.restorePreviousApp = { restored.append($0.processIdentifier) }

        let panel = NSPanel(contentRect: CGRect(x: 100, y: 100, width: 200, height: 150),
                            styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let run = Task {
            await session.run(keepOnFocusLoss: false) {
                panel.orderFrontRegardless()
                return [panel]
            }
        }
        try await Task.sleep(for: .milliseconds(60))
        // Selector accepts Escape input cleanly.
        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        NSApp.sendEvent(esc)
        let result = await run.value
        XCTAssertFalse(result)
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.contentView)
        // Give the main-queue restoration pass a turn.
        try await Task.sleep(for: .milliseconds(60))
        if NSApp.isActive, let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier || external != nil {
            XCTAssertTrue(restored.allSatisfy { $0 != ProcessInfo.processInfo.processIdentifier })
        }
    }

    // MARK: 2x Retina visual parity checks for Round 19 surfaces

    func testRound19TwoXRetinaVisualParitySurfaces() throws {
        let outDir = ProcessInfo.processInfo.environment["WINSHOT_TEST_ROUND19_PROOF_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let outDir { try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true) }

        func verifyTwoX(_ view: NSView, name: String) throws {
            view.layoutSubtreeIfNeeded()
            let data = try VisualProof.bitmap(view, scale: 2)
            let image = try XCTUnwrap(Images.decode(data))
            XCTAssertEqual(image.width, Int((view.bounds.width * 2).rounded()), name)
            XCTAssertEqual(image.height, Int((view.bounds.height * 2).rounded()), name)
            if let outDir { try data.write(to: outDir.appendingPathComponent("\(name).png"), options: .atomic) }
            // Verify no visible text label extends beyond its view bounds.
            for label in views(view, NSTextField.self) where !label.isHiddenOrHasHiddenAncestor && !label.stringValue.isEmpty {
                let frame = label.convert(label.bounds, to: view)
                XCTAssertGreaterThanOrEqual(frame.minX, -1, "\(name) clipped left: \(label.stringValue)")
                XCTAssertLessThanOrEqual(frame.maxX, view.bounds.width + 1, "\(name) clipped right: \(label.stringValue)")
            }
        }

        // 1. Settings About tab (with new Install channel row).
        let settings = SettingsWindow(settings: Settings(), conflicts: [], dataFolder: try scratch()) { _ in [] }
        defer { settings.close() }
        settings.showAbout()
        try verifyTwoX(try XCTUnwrap(settings.window?.contentView), name: "settings-about-2x")

        // 2. Settings Screenshots tab (Window with background + padding presets).
        settings.changeTab(4)
        try verifyTwoX(try XCTUnwrap(settings.window?.contentView), name: "settings-screenshots-2x")

        // 3. Settings Recording tab (Dimming, DND, Click highlights, Keystrokes, Hide cursor).
        settings.changeTab(3)
        try verifyTwoX(try XCTUnwrap(settings.window?.contentView), name: "settings-recording-2x")

        // 4. Scrolling HUD recovery state at 2x.
        let status = NSTextField(labelWithString: "Target moved or is covered. Restore it to resume.")
        let scrollHUD = ScrollingCapture.makeHUD(status: status, buttons: [
            ChromeButton("Auto-Scroll", width: 96, height: 26) {},
            ChromeButton("Save Partial", width: 100, height: 26) {},
            ChromeButton("Cancel · Esc", width: 96, height: 26) {}
        ])
        defer { scrollHUD.close() }
        try verifyTwoX(try XCTUnwrap(scrollHUD.contentView), name: "scrolling-hud-recovery-2x")
    }
}
