import AppKit
import XCTest
@testable import WinShotX

final class MotionParityTests: XCTestCase {
    @MainActor
    func testWindowsCurvesAndDurations() {
        XCTAssertEqual([WinShotMotion.glide, WinShotMotion.restack, WinShotMotion.exit, WinShotMotion.quick,
                        WinShotMotion.swap, WinShotMotion.enter, WinShotMotion.quickAccessEnter,
                        WinShotMotion.selectorFreezeFade], [200, 280, 360, 140, 220, 280, 100, 90])
        let curves: [(CGFloat) -> CGFloat] = [
            WinShotMotion.linear, WinShotMotion.easeInOutSine, WinShotMotion.easeOutCubic, WinShotMotion.easeInCubic,
            WinShotMotion.easeOutBack, WinShotMotion.rectangleGlideEase, WinShotMotion.rowOutBezier, WinShotMotion.rowInBezier
        ]
        for curve in curves {
            XCTAssertEqual(curve(-0.1), 0, accuracy: 0.000001)
            XCTAssertEqual(curve(1.1), 1, accuracy: 0.000001)
        }
        XCTAssertEqual(WinShotMotion.linear(0.25), 0.25)
        XCTAssertEqual(WinShotMotion.easeInOutSine(0.25), 0.14644661, accuracy: 0.000001)
        XCTAssertEqual(WinShotMotion.easeOutCubic(0.5), 0.875)
        XCTAssertEqual(WinShotMotion.easeInCubic(0.5), 0.125)
        XCTAssertEqual(WinShotMotion.easeOutBack(0.5), 1.0876975, accuracy: 0.000001)
        XCTAssertEqual(WinShotMotion.rectangleGlideEase(0.5), 0.5625)
        XCTAssertEqual(WinShotMotion.rowOutBezier(0.5), 0.12779825, accuracy: 0.00002)
        XCTAssertEqual(WinShotMotion.rowInBezier(0.5), 0.87220175, accuracy: 0.00002)
        let rounded = WinShotMotion.rect(CGRect(x: 0.19, y: 1, width: 3.58, height: 5.2),
                                         CGRect(x: 1.1, y: 1, width: 4, height: 5.5), 0.5, scale: 2)
        XCTAssertEqual(rounded, CGRect(x: 0.5, y: 1, width: 4, height: 5.5))
    }

    @MainActor
    func testDisplayClockStartsOnFirstFrameAndStopsOnCompletionOrCancellation() async throws {
        try await withMotion {
            let tween = WinShotMotion.Tween()
            var frames: [CGFloat] = []
            var completions = 0
            tween.run(90, ease: WinShotMotion.linear) { frames.append($0) } done: { completions += 1 }
            // The main thread can be busy after ordering a window.
            usleep(110_000)
            XCTAssertTrue(frames.isEmpty)
            try await until { completions == 1 }
            XCTAssertEqual(frames.first, 0)
            XCTAssertEqual(frames.last, 1)
            XCTAssertTrue(frames.contains { 0 < $0 && $0 < 1 })
            XCTAssertFalse(tween.isRunning)
            tween.run(90, ease: WinShotMotion.linear) { _ in
                XCTFail("Cancelled tween delivered a frame")
            } done: { XCTFail("Cancelled tween completed") }
            tween.cancel()
            XCTAssertFalse(tween.isRunning)
            WinShotMotion.policy = { false }
            tween.run(360, spatial: true, ease: WinShotMotion.linear) { XCTAssertEqual($0, 1) }
            XCTAssertFalse(tween.isRunning)
        }
    }

    @MainActor
    func testQuickAccessBothSidesSlideOutOnTheDisplayClock() async throws {
        try await withMotion {
            for corner in [ScreenCorner.bottomRight, .bottomLeft, .topRight, .topLeft] {
                let area = try XCTUnwrap(NSScreen.main?.visibleFrame)
                let access = QuickAccess(displayFrames: { (area, area) })
                defer { access.shutDown() }
                let panel = try showCard(in: access, corner: corner)
                XCTAssertEqual(panel.animationBehavior, .none)
                try await until { WinShotMotion.Tween.activeCount == 0 }
                let start = panel.frame.minX
                let width = panel.frame.width
                access.dismiss(panel)
                XCTAssertNil(access.panel)
                XCTAssertTrue(panel.isVisible)
                // The card slides inside its panel, so follow the card rather than the window.
                let sled = try XCTUnwrap(panel.contentView?.subviews.first)
                @MainActor func position() -> CGFloat { panel.frame.minX + sled.frame.minX }
                XCTAssertEqual(position(), start)
                XCTAssertEqual(panel.alphaValue, 1)
                var positions: [CGFloat] = []
                var alphas: [CGFloat] = []
                var firstFrameTime: TimeInterval?
                var lastRampTime: TimeInterval?
                try await until(timeout: .seconds(2)) {
                    let alpha = panel.alphaValue
                    positions.append(position())
                    // The window itself never crosses onto the neighbouring display.
                    if panel.isVisible { XCTAssertTrue((NSScreen.main?.frame ?? .zero).contains(panel.frame)) }
                    alphas.append(alpha)
                    if alpha > 0.02, alpha < 1 {
                        let now = ProcessInfo.processInfo.systemUptime
                        if firstFrameTime == nil {
                            // The display link starts on its first frame. The linear alpha ramp
                            // lets us recover that timestamp even if AppKit delays that frame.
                            let elapsedOnRamp = Double(1 - alpha) * Double(WinShotMotion.exit) / 1000
                            firstFrameTime = now - elapsedOnRamp
                        }
                        lastRampTime = now
                    }
                    return !panel.isVisible
                }
                // Measure the animation itself (excluding AppKit's post-animation orderOut IPC).
                let animationDuration = WinShotMotion.Tween.lastCompletedDuration
                XCTAssertGreaterThanOrEqual(animationDuration, 0.35, "\(corner.rawValue) Quick Access exit")
                XCTAssertLessThan(animationDuration, 0.48, "\(corner.rawValue) Quick Access exit")
                let observedRamp = (try XCTUnwrap(lastRampTime)) - (try XCTUnwrap(firstFrameTime))
                XCTAssertLessThan(observedRamp, 0.50, "\(corner.rawValue) Quick Access observed ramp")
                XCTAssertTrue(zip(positions, positions.dropFirst()).allSatisfy { pair in
                    corner.isLeft ? pair.0 >= pair.1 : pair.0 <= pair.1
                })
                XCTAssertTrue(zip(alphas, alphas.dropFirst()).allSatisfy { $0.0 >= $0.1 })
                XCTAssertTrue(alphas.contains { $0 > 0.1 && $0 < 0.85 })
                let overshoot = max(16, floor(width / 6))
                XCTAssertEqual(position(), corner.isLeft ? area.minX - width - overshoot : area.maxX + overshoot,
                               accuracy: 1)
                XCTAssertEqual(panel.alphaValue, 0.02, accuracy: 0.001)
                XCTAssertNil(panel.contentView)
            }
        }
    }

    @MainActor
    func testQuickAccessSpringRestackAndHoverRetarget() async throws {
        try await withMotion {
            let area = try XCTUnwrap(NSScreen.main?.visibleFrame)
            let access = QuickAccess(displayFrames: { (area, area) })
            defer { access.shutDown() }
            let first = try showCard(in: access, corner: .bottomRight)
            let slot = area.minY + 16
            XCTAssertEqual(first.frame.minY, slot - 12, accuracy: 1)
            // Watch every move: polling can step over the few frames that rise above the slot.
            var high = first.frame.minY
            let watch = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: first,
                                                               queue: nil) { _ in
                MainActor.assumeIsolated { high = max(high, first.frame.minY) }
            }
            defer { NotificationCenter.default.removeObserver(watch) }
            try await until { WinShotMotion.Tween.activeCount == 0 }
            XCTAssertEqual(first.frame.minY, slot, accuracy: 0.01)
            XCTAssertGreaterThan(high, slot)
            let second = try showCard(in: access, corner: .bottomRight)
            let stacked = slot + first.frame.height + 12
            var insideStack = false
            try await until {
                insideStack = insideStack || (slot + 3 < first.frame.minY && first.frame.minY < stacked - 3)
                return first.frame.minY == stacked
            }
            XCTAssertTrue(insideStack)
            access.dismiss(second)
            try await until { first.frame.minY == slot }
            let card = try XCTUnwrap(first.contentView as? QuickAccessCard)
            card.setHovered(false)
            try await until { card.hoverViews.allSatisfy(\.isHidden) }
            card.setHovered(true)
            try await until { card.hoverViews.contains { $0.alphaValue > 0.1 && $0.alphaValue < 0.98 } }
            XCTAssertTrue(card.hoverViews.allSatisfy { !$0.isHidden })
            let mid = try XCTUnwrap(card.hoverViews.first).alphaValue
            card.setHovered(false)
            XCTAssertEqual(card.hoverViews.first?.alphaValue, mid)
            try await until { card.hoverViews.allSatisfy(\.isHidden) }
            try await until { WinShotMotion.Tween.activeCount == 0 }
        }
    }

    @MainActor
    func testQuickAccessCloseMenuAndStepAsideRestore() async throws {
        try await withMotion {
            let access = QuickAccess()
            defer { access.shutDown() }
            var resume: (() -> Void)?
            access.show(try image(), preferences: .standard, restoreImage: nil,
                        copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                        editSession: { _, _, finished, _, _ in resume = finished })
            let panel = try XCTUnwrap(access.panel)
            let card = try XCTUnwrap(panel.contentView as? QuickAccessCard)
            try clickMenu("Open Annotate tool", in: card)
            try await until { 0 < panel.alphaValue && panel.alphaValue < 1 }
            try await until { !panel.isVisible }
            try XCTUnwrap(resume)()
            try await until { panel.isVisible && panel.alphaValue == 1 }
            try clickMenu("Temporarily hide", in: card)
            try await until { 0 < panel.alphaValue && panel.alphaValue < 1 }
            XCTAssertTrue(access.restore())
            try await until { panel.isVisible && panel.alphaValue == 1 }
            try clickMenu("Close", in: card)
            XCTAssertTrue(panel.isVisible)
            try await until { !panel.isVisible }
        }
    }

    @MainActor
    func testCloseShortcutTimeoutAndStackEvictionAllSlide() async throws {
        try await withMotion {
            // Cards another test left open are not this stack's to close.
            let earlier = Set(NSApp.windows)
            let access = QuickAccess()
            defer { access.shutDown() }
            for (key, flags, code) in [("w", NSEvent.ModifierFlags.command, UInt16(13)),
                                       ("\u{1b}", [], UInt16(53))] {
                let panel = try showCard(in: access, corner: .bottomRight)
                let card = try XCTUnwrap(panel.contentView as? QuickAccessCard)
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                                          timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                          characters: key, charactersIgnoringModifiers: key,
                                                          isARepeat: false, keyCode: code))
                XCTAssertTrue(card.performKey(event))
                XCTAssertTrue(panel.isVisible)
                try await until { panel.alphaValue < 0.9 && panel.isVisible }
                try await until { !panel.isVisible }
            }
            let oldest = try showCard(in: access, corner: .bottomRight)
            try await until { oldest.isVisible && oldest.alphaValue == 1 }
            for _ in 0..<4 { _ = try showCard(in: access, corner: .bottomRight) }
            try await until(timeout: .seconds(2)) { WinShotMotion.Tween.activeCount == 0 }
            let origin = oldest.frame.origin
            _ = try showCard(in: access, corner: .bottomRight)
            XCTAssertTrue(oldest.isVisible)
            let sled = try XCTUnwrap(oldest.contentView?.subviews.first)
            try await until { oldest.frame.minX + sled.frame.minX > origin.x && oldest.alphaValue < 0.9 && oldest.isVisible }
            try await until { !oldest.isVisible }
            let remaining = NSApp.windows.filter { !earlier.contains($0) && $0.title == "Quick Access" && $0.isVisible }
            XCTAssertFalse(remaining.isEmpty)
            access.dismiss()
            XCTAssertTrue(remaining.allSatisfy(\.isVisible))
            try await until { remaining.allSatisfy { !$0.isVisible } }

            var preferences = QuickAccessPreferences.standard
            preferences.timeout = 1
            preferences.corner = NSEvent.mouseLocation.x < (NSScreen.main?.frame.midX ?? 0) ? .bottomRight : .bottomLeft
            access.show(try image(), preferences: preferences, copy: {}, save: {}, edit: {}, pin: {}, text: {})
            let timed = try XCTUnwrap(access.panel)
            try await until(timeout: .seconds(2)) { timed.alphaValue < 0.9 && timed.isVisible }
            try await until { !timed.isVisible }
        }
    }

    @MainActor
    func testStatusFlashFadesBeforeHoverReturns() async throws {
        try await withMotion {
            let access = QuickAccess()
            defer { access.shutDown() }
            let panel = try showCard(in: access, corner: .bottomRight)
            let card = try XCTUnwrap(panel.contentView as? QuickAccessCard)
            card.flash("Text copied")
            let label = try XCTUnwrap(card.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Text copied" })
            XCTAssertEqual(label.alphaValue, 1)
            XCTAssertTrue(card.hoverViews.allSatisfy(\.isHidden))
            try await Task.sleep(for: .milliseconds(1150))
            XCTAssertEqual(label.alphaValue, 1)
            try await until { 0 < label.alphaValue && label.alphaValue < 1 }
            try await until { label.superview == nil }
        }
    }

    @MainActor
    func testSelectorFreezeSharesAlphaAndEscapeReleasesBothPanes() async throws {
        try await withMotion {
            let frame = try XCTUnwrap(NSScreen.main?.visibleFrame)
            let session = SelectorSession(cancelled: false)
            let windows = (0..<2).map { index in
                let window = NSPanel(contentRect: CGRect(x: frame.minX + 15 + CGFloat(index) * 40,
                                                         y: frame.minY + 15, width: 30, height: 30),
                                     styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                return window
            }
            let run = Task {
                await session.run(keepOnFocusLoss: true) {
                    windows.forEach { $0.alphaValue = 0; $0.orderFrontRegardless() }
                    session.fadeIn(windows, screen: windows[0].screen)
                    return windows
                }
            }
            defer { session.cancel() }
            try await until { windows[0].isVisible }
            XCTAssertEqual(windows[0].alphaValue, 0, accuracy: 0.05)
            try await until { 0 < windows[0].alphaValue && windows[0].alphaValue < 1 }
            XCTAssertEqual(windows[0].alphaValue, windows[1].alphaValue)
            try await until { windows.allSatisfy { $0.alphaValue == 1 } }
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                       timestamp: 0, windowNumber: windows[0].windowNumber, context: nil,
                                                       characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                       isARepeat: false, keyCode: 53))
            NSApp.sendEvent(escape)
            try await until { windows.allSatisfy { !$0.isVisible } }
            let value = await run.value
            XCTAssertFalse(value)
            XCTAssertEqual(WinShotMotion.Tween.activeCount, 0)
        }
    }

    @MainActor
    func testSelectorRetargetUsesPaintedEdgesAndModeChipSlides() async throws {
        try await withMotion {
            let screen = try XCTUnwrap(NSScreen.main)
            let frame = CGRect(x: 0, y: 0, width: 600, height: 460)
            let origin = CGPoint(x: screen.frame.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.frame.maxY)
            let local = [CGRect(x: 20, y: 180, width: 55, height: 60), CGRect(x: 200, y: 220, width: 64, height: 72),
                         CGRect(x: 420, y: 280, width: 80, height: 85)]
            let windows = local.enumerated().map {
                CaptureWindow(id: CGWindowID($0.offset + 1), frame: $0.element.offsetBy(dx: origin.x, dy: origin.y))
            }
            let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try image(width: 1200, height: 920))
            let view = SelectorView(frame: frame, display: display, color: false, measure: false,
                                    windows: windows, windowOnly: false, allInOne: true) { _ in }
            let host = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            host.contentView = view
            defer { view.releaseFrame(); host.dismissSurface() }
            @MainActor func point(at rect: CGRect) throws -> NSEvent {
                let p = view.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: p, modifierFlags: [],
                                                       timestamp: 0, windowNumber: host.windowNumber, context: nil,
                                                       eventNumber: 0, clickCount: 0, pressure: 0))
            }
            let modeBar = try XCTUnwrap(view.dockSurfaces.first)
            try XCTUnwrap(modeBar.subviews.compactMap { $0 as? ChromeButton }.first { $0.title == "Window" }).performClick(nil)
            try await until { WinShotMotion.Tween.activeCount == 0 }
            view.mouseMoved(with: try point(at: local[0]))
            try await until { WinShotMotion.Tween.activeCount == 0 }
            view.mouseMoved(with: try point(at: local[1]))
            try await until { (view.hoverPresentation?.minX ?? 0) > 40 && (view.hoverPresentation?.minX ?? 999) < 190 }
            let painted = view.hoverPresentation
            view.mouseMoved(with: try point(at: local[2]))
            XCTAssertEqual(view.hoverPresentation, painted)
            try await until { view.hoverPresentation == local[2] }
            let chip = try XCTUnwrap(view.pickedModeChip)
            let bar = try XCTUnwrap(chip.superview)
            let record = try XCTUnwrap(bar.subviews.compactMap { $0 as? ChromeButton }.first { $0.title == "Recording" })
            let start = chip.frame.minX
            record.performClick(nil)
            XCTAssertEqual(chip.frame.minX, start)
            try await until { start < chip.frame.minX && chip.frame.minX < record.frame.minX }
            try await until { chip.frame == record.frame.insetBy(dx: 4, dy: 2) }
        }
    }

    @MainActor
    func testPinToolbarLockedDimmingVisibilityAndExit() async throws {
        try await withMotion {
            let pins = Pins()
            defer { pins.closeAll() }
            let original = Set(NSApp.windows)
            pins.add(try image(), edit: {}, copy: {}, save: {})
            let panel = try XCTUnwrap(NSApp.windows.first { !original.contains($0) && $0.title == "Pinned Capture" })
            let pin = try XCTUnwrap(panel.contentView as? PinSurface)
            let thumbnail = try XCTUnwrap(pin.subviews.first { $0 is NSImageView })
            let toolbar = try XCTUnwrap(pin.subviews.last)
            pin.setHovered(true)
            try await until { toolbar.alphaValue > 0.1 && toolbar.alphaValue < 1 }
            try await until { toolbar.alphaValue == 1 }
            pin.locked = true
            pin.setHovered(true)
            try await until { thumbnail.alphaValue < 0.98 && thumbnail.alphaValue > 0.85 }
            try await until { thumbnail.alphaValue == 0.85 }
            XCTAssertEqual(toolbar.alphaValue, 1)
            panel.alphaValue = 0.72
            pins.toggleVisibility()
            try await until { 0 < panel.alphaValue && panel.alphaValue < 0.7 }
            pins.toggleVisibility()
            try await until { panel.alphaValue == 0.72 }
            pins.toggleVisibility()
            try await until { !panel.isVisible }
            pins.toggleVisibility()
            try await until { panel.alphaValue == 0.72 }
            pins.closeAll()
            XCTAssertTrue(panel.isVisible)
            try await until { 0 < panel.alphaValue && panel.alphaValue < 1 }
            try await until { !panel.isVisible }
        }
    }

    @MainActor
    func testEditorRowDropsOnlyWhenControlsChange() async throws {
        try await withMotion {
            let editor = AnnotationEditor(project: Project(source: try image()), window: AnnotationEditor.makeWindow(),
                                          pin: { _ in }, report: { XCTFail(String(describing: $0)) })
            let window = try XCTUnwrap(editor.window as? AnnotationEditor.EditorWindow)
            let canvas = try XCTUnwrap(window.scroller.documentView as? EditorCanvas)
            editor.installToolbar()
            window.orderFrontRegardless()
            defer { editor.close() }
            canvas.currentTool = .pen
            let strip = try XCTUnwrap(window.contentView?.subviews.first { $0.accessibilityIdentifier() == "editor-properties" })
            @MainActor func findRow(_ view: NSView) -> NSStackView? {
                if let stack = view as? NSStackView, stack.accessibilityIdentifier() == "editor-properties-row" { return stack }
                return view.subviews.compactMap(findRow).first
            }
            let row = try XCTUnwrap(findRow(strip))
            canvas.currentTool = .highlighter
            XCTAssertEqual(row.alphaValue, 1)
            let red = try XCTUnwrap(row.arrangedSubviews.compactMap { $0 as? ChromeSwatch }.first)
            red.performClick(nil)
            XCTAssertEqual(row.alphaValue, 1)
            canvas.currentTool = .arrow
            XCTAssertEqual(row.alphaValue, 0)
            XCTAssertEqual(row.layer?.affineTransform().ty, 6)
            try await until { 0 < row.alphaValue && row.alphaValue < 1 }
            try await until { row.alphaValue == 1 }
            XCTAssertEqual(row.layer?.affineTransform().ty, 0)
            editor.close()
            try await until { !window.isVisible && WinShotMotion.Tween.activeCount == 0 }
        }
    }

    @MainActor
    func testSettingsTabPillMovesThroughIntermediatePosition() async throws {
        try await withMotion {
            let controller = SettingsWindow(settings: Settings(), conflicts: []) { _ in [] }
            let window = try XCTUnwrap(controller.window)
            window.orderFrontRegardless()
            defer { controller.close() }
            let general = try XCTUnwrap(firstButton("General", in: try XCTUnwrap(window.contentView)))
            let recordings = try XCTUnwrap(firstButton("Recording", in: try XCTUnwrap(window.contentView)))
            let bar = try XCTUnwrap(general.superview)
            bar.layoutSubtreeIfNeeded()
            let pill = try XCTUnwrap(bar.layer?.sublayers?.first { $0.cornerRadius == 9 })
            let first = pill.frame.minX
            let end = bar.convert(recordings.bounds, from: recordings).minX
            controller.changeTab(3)
            XCTAssertEqual(pill.frame.minX, first)
            try await until { first < pill.frame.minX && pill.frame.minX < end }
            try await until { abs(pill.frame.minX - end) <= 0.5 }
            controller.close()
            try await until { !window.isVisible }
        }
    }

    @MainActor
    private func firstButton(_ title: String, in root: NSView) -> ChromeButton? {
        if let button = root as? ChromeButton, button.title == title { return button }
        return root.subviews.lazy.compactMap { self.firstButton(title, in: $0) }.first
    }

    @MainActor
    func testWindowShellAndRecordingDimUseTheirOwnMirrorEases() async throws {
        try await withMotion {
            let window = MotionWindow(contentRect: CGRect(x: 100, y: 100, width: 250, height: 160),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderFront(nil)
            XCTAssertEqual(window.alphaValue, 0)
            XCTAssertEqual(try XCTUnwrap(window.contentView?.layer).affineTransform().a, 0.92, accuracy: 0.001)
            try await until { 0 < window.alphaValue && window.alphaValue < 1 }
            try await until { window.alphaValue == 1 }
            window.close()
            try await until { 0 < window.alphaValue && window.alphaValue < 1 }
            try await until { !window.isVisible }
            let original = Set(NSApp.windows)
            let dimming = RecordingDimming()
            defer { dimming.close(immediate: true) }
            dimming.show(outside: CGRect(x: 100, y: 100, width: 50, height: 50))
            let panel = try XCTUnwrap(NSApp.windows.first { !original.contains($0) && $0.isVisible })
            XCTAssertEqual(panel.alphaValue, 0)
            try await until { 0 < panel.alphaValue && panel.alphaValue < 1 }
            try await until { panel.alphaValue == 1 }
            dimming.close()
            try await until { 0 < panel.alphaValue && panel.alphaValue < 1 }
            try await until { !panel.isVisible }
        }
    }

    func testRecordingClickAndKeyFrames() {
        let start = RecordingOverlayMotion.ring(at: 0)
        let mid = RecordingOverlayMotion.ring(at: 0.225)
        let end = RecordingOverlayMotion.ring(at: 0.450)
        XCTAssertEqual(start.diameter, 11)
        XCTAssertEqual(mid.diameter, 35.75)
        XCTAssertEqual(mid.opacity, start.opacity / 2, accuracy: 0.00001)
        XCTAssertEqual(end.diameter, 44)
        XCTAssertEqual(end.opacity, 0)
        XCTAssertNotNil(RecordingOverlayMotion.clickFrame(at: 0.225, center: CGPoint(x: 50, y: 50), scale: 2))
        XCTAssertNil(RecordingOverlayMotion.clickFrame(at: 0.450, center: .zero, scale: 1))
        XCTAssertEqual(RecordingOverlayMotion.keyOpacity(at: 0.07, animated: true), 0.875)
        XCTAssertEqual(RecordingOverlayMotion.keyOpacity(at: 0.14, animated: true), 1)
        XCTAssertEqual(RecordingOverlayMotion.keyOpacity(at: 1.675, animated: true), 0.5, accuracy: 0.00001)
        XCTAssertEqual(RecordingOverlayMotion.keyOpacity(at: 1.85, animated: true), 0, accuracy: 0.00001)
    }

    @MainActor
    private func withMotion(_ run: () async throws -> Void) async throws {
        _ = NSApplication.shared
        let old = WinShotMotion.policy
        WinShotMotion.policy = { true }
        defer { WinShotMotion.policy = old }
        try await run()
        try await until { WinShotMotion.Tween.activeCount == 0 }
    }

    @MainActor
    private func until(timeout: Duration = .seconds(1), _ condition: () -> Bool,
                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Animation did not reach the expected state; \(WinShotMotion.Tween.activeCount) running",
                        file: file, line: line)
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    @MainActor
    private func showCard(in access: QuickAccess, corner: ScreenCorner) throws -> NSPanel {
        var preferences = QuickAccessPreferences.standard
        preferences.corner = corner
        preferences.timeout = 0
        access.show(try image(), preferences: preferences, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        return try XCTUnwrap(access.panel)
    }

    @MainActor
    private func clickMenu(_ title: String, in view: NSView) throws {
        let item = try XCTUnwrap(view.menu?.item(withTitle: title))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    private func image(width: Int = 200, height: Int = 120) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}
