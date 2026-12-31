import AppKit
import ScreenCaptureKit
import WinShotStartup
import XCTest
@testable import WinShotX

final class CapturePipelineTests: Round18LiveCase {
    @MainActor
    func testStatusItemAndHiddenHelpersDoNotBlockTheTargetDisplay() throws {
        _ = NSApplication.shared
        let bar = NSStatusBar.system
        let item = bar.statusItem(withLength: 28)
        defer { bar.removeStatusItem(item) }
        let window = try XCTUnwrap(item.button?.window)
        XCTAssertFalse(CaptureWindows.blocks(window))
        let panel = OverlayPanel.make(covering: CGRect(x: 40, y: 80, width: 100, height: 80))
        defer { panel.dismissSurface() }
        XCTAssertFalse(CaptureWindows.blocks(panel))
        panel.orderFrontRegardless()
        XCTAssertTrue(CaptureWindows.blocks(panel, on: panel.frame))
        XCTAssertFalse(CaptureWindows.blocks(panel, on: panel.frame.offsetBy(dx: 200, dy: 0)))
        panel.alphaValue = 0
        XCTAssertFalse(CaptureWindows.blocks(panel))
    }

    @MainActor
    func testFrozenSurfacesUseTheirOwnPixelsAndRejectOcclusionAndClippedEdges() async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let bounds = CGDisplayBounds(screen.displayID)
        let frame = CGRect(x: bounds.minX + 52, y: bounds.minY + 72, width: 120, height: 96)
        let context = try XCTUnwrap(Images.context(Int(bounds.width), Int(bounds.height)))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(origin: .zero, size: bounds.size))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 52, y: bounds.height - 168, width: 120, height: 96))
        let display = FrozenDisplay(screen: screen, id: screen.displayID, image: try XCTUnwrap(context.makeImage()))
        func row(_ id: Int, _ frame: CGRect, _ level: Int) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: 42,
             kCGWindowLayer as String: level, kCGWindowAlpha as String: 1,
             kCGWindowBounds as String: frame.dictionaryRepresentation, kCGWindowIsOnscreen as String: true]
        }
        let levels = [("context menu", Int(CGWindowLevelForKey(.popUpMenuWindow))), ("popover", 101),
                      ("sheet", 0), ("floating panel", 3), ("elevated panel", 1000)]
        for (name, level) in levels {
            let surface = row(1, frame, level)
            var dock = row(4, bounds, Int(CGWindowLevelForKey(.dockWindow)))
            dock[kCGWindowOwnerName as String] = "Dock"
            var pointer = row(5, frame.insetBy(dx: 32, dy: 32), Int(CGWindowLevelForKey(.cursorWindow)))
            pointer[kCGWindowOwnerName as String] = "Window Server"
            let offscreen = row(2, frame.offsetBy(dx: bounds.width, dy: 0), level)
            let targets = ScreenCapture.windowTargets([pointer, dock, offscreen, surface], displayBounds: [bounds], ownPID: -1)
            XCTAssertEqual(targets.map(\.id), [1], name)
            let target = try XCTUnwrap(targets.first)
            XCTAssertTrue(target.canUseFrozenPixels(trimCorners: false, cursor: false, bounds: [bounds]), name)
            XCTAssertEqual(target.canUseFrozenPixels(trimCorners: true, cursor: false, bounds: [bounds]), level >= 101, name)
            XCTAssertFalse(target.canUseFrozenPixels(trimCorners: false, cursor: true, bounds: [bounds]), name)
            let result = try await ScreenCapture.window(target, shareable: nil, displays: [display], trimCorners: false) { _ in
                XCTFail("Unexpected independent capture of \(name)")
                throw CancellationError()
            }
            XCTAssertEqual([result.image.width, result.image.height], [120, 96])
            for (x, y) in [(0, 0), (119, 95), (60, 48)] {
                XCTAssertTrue(matches(result.image, x, y, 0, 255, 0, tolerance: 0), name)
            }
            let covered = ScreenCapture.windowTargets([row(3, frame.insetBy(dx: 52, dy: 44), level), surface],
                                                       displayBounds: [bounds], ownPID: -1)
            XCTAssertFalse(try XCTUnwrap(covered.last).canUseFrozenPixels(trimCorners: false, cursor: false, bounds: [bounds]))
            XCTAssertFalse(target.canUseFrozenPixels(trimCorners: false, cursor: false, bounds: [frame.insetBy(dx: 1, dy: 1)]))
        }
    }

    @MainActor
    func testLiveStatusOnlyUsesDirectPixelsAndVisiblePanelForcesSelfExclusion() async throws {
        try liveSetUp()
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let rect = CGRect(x: screen.frame.midX - 110, y: screen.frame.midY - 70, width: 220, height: 140)
        _ = try await foreignWindows([(rect, .green)])
        let bar = NSStatusBar.system
        let item = bar.statusItem(withLength: 28)
        defer { bar.removeStatusItem(item) }
        item.button?.title = "QA"
        try await Task.sleep(for: .milliseconds(150))
        let id = screen.displayID
        let image = await ScreenCapture.directSnapshot(displayID: id)
        let direct = try XCTUnwrap(image)
        XCTAssertTrue(matches(direct, direct.width / 2, direct.height / 2, 0, 255, 0))
        let panel = fixture(rect, color: .red, level: .screenSaver)
        defer { panel.orderOut(nil) }
        let blocked = await ScreenCapture.directSnapshot(displayID: id)
        XCTAssertNil(blocked)
        let content = try await ScreenCapture.shareable()
        let frames = try await ScreenCapture.freeze(content, only: id)
        let filtered = try XCTUnwrap(frames.first?.image)
        XCTAssertTrue(matches(filtered, filtered.width / 2, filtered.height / 2, 0, 255, 0))
    }

    @MainActor
    func testSupersededFreezeCannotPublishPixelsOrLeavePanels() async throws {
        _ = NSApplication.shared
        let (app, board) = liveApp(try captureStore())
        app.permissions.state = { _ in .granted }
        let context = try XCTUnwrap(Images.context(48, 48))
        var replies: [CheckedContinuation<CGImage?, Never>] = []
        app.directSnapshot = { _, _ in await withCheckedContinuation { replies.append($0) } }
        app.shareableContent = { XCTFail("Direct freeze should not wait for discovery"); throw CancellationError() }
        app.run(CommandRequest(.region))
        try await wait("all concurrent display requests") { replies.count == NSScreen.screens.count }
        for i in 0..<19 { app.run(CommandRequest(i.isMultiple(of: 2) ? .window : .region)) }
        app.run(CommandRequest(.fullscreen))
        let stale = replies
        replies.removeAll()
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        stale.forEach { $0.resume(returning: context.makeImage()) }
        try await wait("the last shortcut") { replies.count == NSScreen.screens.count }
        XCTAssertTrue(selectors().isEmpty)
        XCTAssertNil(Images.clipboard(from: board))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        replies.forEach { $0.resume(returning: context.makeImage()) }
        try await finishCommand(app)
        XCTAssertEqual(app.commandGeneration, 21)
        XCTAssertTrue(selectors().isEmpty)
        let image = try XCTUnwrap(Images.clipboard(from: board))
        XCTAssertTrue(matches(image, 1, 1, 0, 255, 0))
    }

    @MainActor
    func testDeliveryShowsBeforeWriteAndRestoresInCommitOrder() async throws {
        _ = NSApplication.shared
        let store = try captureStore { $0.keepHistory = true }
        let (app, board) = liveApp(store)
        let context = try XCTUnwrap(Images.context(160, 120))
        let policy = WinShotMotion.policy
        WinShotMotion.policy = { false }
        defer { WinShotMotion.policy = policy }
        for green in [CGFloat(0), 1] {
            context.setFillColor(red: 1 - green, green: green, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
            app.deliver(try XCTUnwrap(context.makeImage()), actions: [.thumbnail, .copy, .save], background: true)
            let card = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0 is QuickAccessPanel })
            let preview = try XCTUnwrap(views(XCTUnwrap(card.contentView), PromiseThumbnail.self).first)
            XCTAssertTrue(matches(try XCTUnwrap(preview.source), 40, 40, green == 1 ? 0 : 255, green == 1 ? 255 : 0, 0))
            let drag = try XCTUnwrap(preview.dragPayload() as? NSURL) as URL
            defer { try? FileManager.default.removeItem(at: drag.deletingLastPathComponent()) }
            let dragged = try XCTUnwrap(Images.decode(Data(contentsOf: drag)))
            XCTAssertTrue(matches(dragged, 40, 40, green == 1 ? 0 : 255, green == 1 ? 255 : 0, 0))
            XCTAssertEqual(card.delegate?.windowShouldClose?(card), false)
            XCTAssertFalse(card.isVisible)
        }
        XCTAssertNil(Images.clipboard(from: board))
        await app.flushDeliveries()
        XCTAssertTrue(matches(try XCTUnwrap(Images.clipboard(from: board)), 40, 40, 0, 255, 0))
        let saved = try FileManager.default.contentsOfDirectory(at: store.directory.appendingPathComponent("Saved"),
                                                               includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 2)
        let savedImages = try saved.map { try XCTUnwrap(Images.decode(Data(contentsOf: $0))) }
        XCTAssertTrue(savedImages.contains { matches($0, 40, 40, 255, 0, 0) })
        XCTAssertTrue(savedImages.contains { matches($0, 40, 40, 0, 255, 0) })
        let records = store.load("history.json", fallback: [HistoryItem]())
        XCTAssertEqual(records.count, 2)
        for (i, record) in records.enumerated() {
            let image = try XCTUnwrap(Images.decode(Data(contentsOf: store.url(for: record))))
            XCTAssertTrue(matches(image, 40, 40, i == 0 ? 0 : 255, i == 0 ? 255 : 0, 0))
        }
        app.run(CommandRequest(.restore))
        try await finishCommand(app)
        let card = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0 is QuickAccessPanel })
        let preview = try XCTUnwrap(views(XCTUnwrap(card.contentView), PromiseThumbnail.self).first)
        XCTAssertTrue(matches(try XCTUnwrap(preview.source), 40, 40, 0, 255, 0))
    }

    @MainActor
    func testEditAndCopyDuringPersistenceWinOverTheOriginalCard() async throws {
        _ = NSApplication.shared
        let (app, board) = liveApp(try captureStore())
        let context = try XCTUnwrap(Images.context(120, 100))
        let rect = CGRect(x: 0, y: 0, width: 120, height: 100)
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(rect)
        app.deliver(try XCTUnwrap(context.makeImage()), actions: [.thumbnail, .copy], background: true)
        let window = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0 is QuickAccessPanel })
        let card = try XCTUnwrap(window.contentView as? QuickAccessCard)
        let preview = try XCTUnwrap(views(card, PromiseThumbnail.self).first)
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(rect)
        preview.replaceImage(try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(card.keyActions["c"])()
        try XCTUnwrap(card.keyActions["⌘w"])()
        XCTAssertNil(preview.source)
        await app.flushDeliveries()
        XCTAssertTrue(matches(try XCTUnwrap(Images.clipboard(from: board)), 40, 40, 0, 255, 0))
        app.run(CommandRequest(.restore))
        try await finishCommand(app)
        let restored = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0 is QuickAccessPanel && $0 !== window })
        let thumbnail = try XCTUnwrap(views(XCTUnwrap(restored.contentView), PromiseThumbnail.self).first)
        XCTAssertTrue(matches(try XCTUnwrap(thumbnail.source), 40, 40, 0, 255, 0))
    }

    @MainActor
    func testDeferredEditorControlsPreserveFirstFrameFitAndZoomReadout() async throws {
        _ = NSApplication.shared
        let source = try XCTUnwrap(Images.context(1600, 900)?.makeImage())
        let window = AnnotationEditor.makeWindow()
        defer { window.close() }
        let editor = AnnotationEditor(project: Project(source: source), window: window, deferToolbar: true,
                                      pin: { _ in }, report: { XCTFail($0.localizedDescription) })
        func checkFit() {
            let viewport = window.scroller.contentView.bounds
            let fit = min((viewport.width - 40) / 1600, viewport.height / 932)
            XCTAssertEqual(editor.canvas.zoomScale, fit, accuracy: 0.00001)
            let drawn = editor.canvas.displayRect(CGRect(x: 0, y: 0, width: 1600, height: 900))
            XCTAssertEqual(drawn.midX, viewport.midX, accuracy: 1)
            XCTAssertEqual(drawn.midY, viewport.midY, accuracy: 1)
        }
        checkFit()
        let frame = window.scroller.frame
        XCTAssertFalse(editor.hasToolbar)
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        try await wait("toolbar after first draw") { editor.hasToolbar }
        XCTAssertEqual(window.scroller.frame, frame)
        checkFit()
        XCTAssertEqual(editor.zoomReadout?.stringValue, "\(Int((editor.canvas.zoomScale * 100).rounded()))%")
    }

    func testMissingStreamAndWriterRepliesTimeOutAndLateCallbacksLose() async throws {
        for operation in ["Stopping scroll capture", "Stopping recording", "Finishing recording"] {
            var late: BoundedCompletion?
            do {
                try await BoundedCompletion.wait(operation, timeout: .milliseconds(10)) { late = $0 }
                XCTFail("Missing callback succeeded")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(operation + " timed out"))
            }
            XCTAssertFalse(try XCTUnwrap(late).finish())
            try await BoundedCompletion.wait(operation) { reply in
                XCTAssertTrue(reply.finish())
                XCTAssertFalse(reply.finish(CancellationError()))
            }
        }
    }
}

/// Each case runs in a separate fixture process. A real menu can disappear as
/// soon as the selector takes focus, so the selected pixels must survive it.
final class TransientSurfaceTests: Round18LiveCase {
    @MainActor func testContextMenu() async throws { try await check("menu") }
    @MainActor func testPopover() async throws { try await check("popover") }
    @MainActor func testSheet() async throws { try await check("sheet") }
    @MainActor func testFloatingPanel() async throws { try await check("floating") }
    @MainActor func testLayer1000Panel() async throws { try await check("elevated") }

    @MainActor
    private func check(_ name: String) async throws {
        try liveSetUp()
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let parent = CGRect(x: screen.frame.midX - 220, y: screen.frame.midY - 160, width: 440, height: 320)
        let fixture = try await foreignWindows([(parent, .red)], level: .normal, titled: true)
        let bounds = CGDisplayBounds(screen.displayID)
        let host = try XCTUnwrap(ScreenCapture.windowTargets(displayBounds: [bounds]).first { $0.id == fixture.ids.first })
        try fixture.showSurface(name)
        var target: CaptureWindow?
        try await wait("the \(name) window", seconds: 3) {
            target = ScreenCapture.windowTargets(displayBounds: [bounds]).first {
                $0.owner == host.owner && $0.id != host.id && $0.frame.width >= 170 && $0.frame.height >= 90
            }
            return target != nil
        }
        try await Task.sleep(for: .milliseconds(350))
        let frame = try XCTUnwrap(target).frame
        let store = try captureStore { $0.windowWallpaper = false }
        let (app, board) = liveApp(store)
        app.run(CommandRequest(.window))
        defer { app.commandTask?.cancel() }
        let view = try await selector(on: screen)
        let point = CGPoint(x: frame.midX - bounds.minX, y: frame.midY - bounds.minY)
        try mouse(.mouseMoved, view, point)
        try mouse(.leftMouseDown, view, point)
        try await finishCommand(app)
        let result = try XCTUnwrap(Images.clipboard(from: board))
        XCTAssertEqual(result.width, Int(frame.width * screen.backingScaleFactor))
        XCTAssertEqual(result.height, Int(frame.height * screen.backingScaleFactor))
        XCTAssertTrue(matches(result, result.width / 2, result.height / 2, 0, 255, 0))
        XCTAssertTrue(selectors().isEmpty)
    }
}
