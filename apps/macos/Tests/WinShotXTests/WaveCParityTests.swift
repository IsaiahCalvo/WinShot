import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import WinShotX
@testable import WinShotStartup

@MainActor
final class WaveCParityTests: XCTestCase {
    private func picture(_ width: Int, _ height: Int, red: CGFloat = 0.16, green: CGFloat = 0.42, blue: CGFloat = 0.88) throws -> CGImage {
        let ctx = try XCTUnwrap(Images.context(width, height))
        ctx.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1))
        ctx.fill(CGRect(x: width / 6, y: height / 4, width: width * 2 / 3, height: height / 2))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func stripedScrollFrame(offset: Int, width: Int = 120, height: Int = 200) throws -> CGImage {
        let ctx = try XCTUnwrap(Images.context(width, height))
        ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for row in 0..<height {
            let worldY = row + offset
            let band = worldY / 10
            let r = CGFloat(((band * 53) % 200) + 30) / 255
            let g = CGFloat(((band * 97) % 200) + 30) / 255
            let b = CGFloat(((band * 151) % 200) + 30) / 255
            ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
            let barW = 24 + ((band * 37) % (width - 36))
            ctx.fill(CGRect(x: 8, y: height - 1 - row, width: barW, height: 1))
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    private func keyEvent(_ keyCode: UInt16, characters: String = "", modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                       timestamp: 0, windowNumber: 0, context: nil,
                                       characters: characters, charactersIgnoringModifiers: characters,
                                       isARepeat: false, keyCode: keyCode))
    }

    private func descendants<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        var found: [T] = []
        if let match = root as? T { found.append(match) }
        for child in root.subviews { found.append(contentsOf: descendants(child, type)) }
        return found
    }

    private func scratchDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("winshot-wavec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - 1. Quick Access

    func testQuickAccessFixed16x10CardShapeAcrossOrientationsAndSizes() throws {
        _ = NSApplication.shared
        XCTAssertEqual(QuickAccess.cardSize(sizePercent: 0), CGSize(width: 160, height: 100))
        XCTAssertEqual(QuickAccess.cardSize(sizePercent: 50), CGSize(width: 192, height: 120))
        XCTAssertEqual(QuickAccess.cardSize(sizePercent: 100), CGSize(width: 224, height: 140))

        for (w, h) in [(640, 360), (200, 800), (400, 400)] {
            let qa = QuickAccess()
            defer { qa.shutDown() }
            qa.show(try picture(w, h), preferences: QuickAccessPreferences(sizePercent: 50), present: false,
                    copy: {}, save: {}, edit: {}, pin: {}, text: {})
            let panel = try XCTUnwrap(qa.panel)
            XCTAssertEqual(panel.frame.size, CGSize(width: 192, height: 120), "16:10 fixed shape for \(w)x\(h)")
        }
    }

    func testQuickAccessCopyCmdCCloseVsOptionCopyKeepVsBareC() throws {
        _ = NSApplication.shared
        let src = try picture(240, 150)
        var copies = 0
        let qa = QuickAccess()
        defer { qa.shutDown() }

        // Copy button without Option closes card
        qa.isOptionHeld = { false }
        qa.show(src, present: true, copy: { copies += 1 }, save: {}, edit: {}, pin: {}, text: {})
        var card = try XCTUnwrap(qa.panel?.contentView as? QuickAccessCard)
        try XCTUnwrap(descendants(card, ChromeButton.self).first { $0.title == "Copy" }).performClick(nil)
        XCTAssertEqual(copies, 1)
        XCTAssertNil(qa.panel)

        // Copy button WITH Option keeps card open and shows "Copied"
        qa.isOptionHeld = { true }
        qa.show(src, present: true, copy: { copies += 1 }, save: {}, edit: {}, pin: {}, text: {})
        card = try XCTUnwrap(qa.panel?.contentView as? QuickAccessCard)
        let copyBtn = try XCTUnwrap(descendants(card, ChromeButton.self).first { $0.title == "Copy" })
        copyBtn.performClick(nil)
        XCTAssertEqual(copies, 2)
        XCTAssertNotNil(qa.panel)
        XCTAssertEqual(copyBtn.displayTitle, "Copied")

        // Bare C keeps card open and shows "Copied"
        qa.isOptionHeld = { false }
        copyBtn.displayTitle = nil
        XCTAssertTrue(card.performKey(try keyEvent(8, characters: "c", modifiers: [])))
        XCTAssertEqual(copies, 3)
        XCTAssertNotNil(qa.panel)
        XCTAssertEqual(copyBtn.displayTitle, "Copied")

        // Option+Cmd+C keeps card open
        copyBtn.displayTitle = nil
        XCTAssertTrue(card.performKey(try keyEvent(8, characters: "c", modifiers: [.command, .option])))
        XCTAssertEqual(copies, 4)
        XCTAssertNotNil(qa.panel)
        XCTAssertEqual(copyBtn.displayTitle, "Copied")

        // Cmd+C closes card
        XCTAssertTrue(card.performKey(try keyEvent(8, characters: "c", modifiers: [.command])))
        XCTAssertEqual(copies, 5)
        XCTAssertNil(qa.panel)
    }

    func testQuickAccessSaveClosesWithToastAndOptionSaveAsks() throws {
        _ = NSApplication.shared
        defer { Toast.dismiss() }
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let savedURL = dir.appendingPathComponent("Capture-01.png")
        let src = try picture(240, 150)

        var prompts: [Bool] = []
        let qa = QuickAccess()
        defer { qa.shutDown() }

        // Normal Save: ask=false, closes card, shows exact toast
        qa.isOptionHeld = { false }
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0, promptOnSave: false), present: true,
                restoreImage: nil, copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                saveFile: { _, ask in prompts.append(ask); return savedURL })
        var card = try XCTUnwrap(qa.panel?.contentView as? QuickAccessCard)
        try XCTUnwrap(descendants(card, ChromeButton.self).first { $0.title == "Save" }).performClick(nil)
        XCTAssertEqual(prompts, [false])
        XCTAssertNil(qa.panel)
        XCTAssertEqual(Toast.current?.title, "Saved")
        XCTAssertEqual(Toast.current?.message, "Capture-01.png is in \(dir.lastPathComponent).")

        // Option-Save: ask=true
        qa.isOptionHeld = { true }
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0, promptOnSave: false), present: true,
                restoreImage: nil, copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                saveFile: { _, ask in prompts.append(ask); return nil })
        card = try XCTUnwrap(qa.panel?.contentView as? QuickAccessCard)
        try XCTUnwrap(descendants(card, ChromeButton.self).first { $0.title == "Save" }).performClick(nil)
        XCTAssertEqual(prompts, [false, true])
        XCTAssertNotNil(qa.panel, "Cancelling Save dialog keeps card open")
    }

    func testQuickAccessPinGrowsFromCardWithoutFlightAndBackdropClosesCard() throws {
        _ = NSApplication.shared
        let src = try picture(320, 200)
        let qa = QuickAccess()
        let pins = Pins()
        defer { qa.shutDown(); pins.closeAll() }

        var capturedRect: CGRect?
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0), present: true, restoreImage: nil,
                copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                pinFromRect: { image, rect in
                    capturedRect = rect
                    return pins.add(image, growFrom: rect, edit: {}, copy: {}, save: {})
                })
        let panel = try XCTUnwrap(qa.panel)
        let card = try XCTUnwrap(panel.contentView as? QuickAccessCard)
        let expectedRect = panel.frame
        try XCTUnwrap(descendants(card, ChromeButton.self).first { $0.title == "Pin" }).performClick(nil)
        XCTAssertEqual(capturedRect, expectedRect)
        XCTAssertNil(qa.panel)
        XCTAssertFalse(panel.isVisible, "Card closes cleanly without exit flight when pin grows from it")

        // Background composer closes the card
        var openedBackdrop = false
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0), present: true, restoreImage: nil,
                copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                backdrop: { _, _ in openedBackdrop = true })
        let bgCard = try XCTUnwrap(qa.panel?.contentView as? QuickAccessCard)
        XCTAssertTrue(bgCard.performKey(try keyEvent(11, characters: "b")))
        XCTAssertTrue(openedBackdrop)
        XCTAssertNil(qa.panel)
    }

    func testQuickAccessBatchToastsMenuRowGatingAndStackRestore() throws {
        _ = NSApplication.shared
        defer { Toast.dismiss() }
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try picture(200, 140)
        let qa = QuickAccess()
        defer { qa.shutDown() }

        // 1 card -> "Save all…" and "Close all" hidden
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0), present: true,
                copy: {}, save: {}, edit: {}, pin: {}, text: {})
        let menu1 = try XCTUnwrap(qa.panel?.contentView?.menu)
        qa.menuNeedsUpdate(menu1)
        XCTAssertEqual(menu1.item(withTitle: "Save all…")?.isHidden, true)
        XCTAssertEqual(menu1.item(withTitle: "Close all")?.isHidden, true)

        // 2 cards -> "Save all…" and "Close all" visible
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0), present: true,
                copy: {}, save: {}, edit: {}, pin: {}, text: {})
        qa.menuNeedsUpdate(menu1)
        XCTAssertEqual(menu1.item(withTitle: "Save all…")?.isHidden, false)
        XCTAssertEqual(menu1.item(withTitle: "Close all")?.isHidden, false)

        // Temporarily hide toast
        qa.hide()
        XCTAssertEqual(Toast.current?.title, "Hid 2 captures")
        XCTAssertEqual(Toast.current?.message, "Your next capture brings them back.")

        // New capture revives hidden cards while adding the 3rd card
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0), present: true,
                copy: {}, save: {}, edit: {}, pin: {}, text: {})
        XCTAssertEqual(qa.stackedCardCount, 3)

        // Close all toast + recently closed stack holds all 3
        qa.closeAll()
        XCTAssertEqual(Toast.current?.title, "Closed 3 captures")
        XCTAssertEqual(qa.recentlyClosedCount, 3)
        XCTAssertTrue(qa.restore())
        XCTAssertEqual(qa.recentlyClosedCount, 2)
        XCTAssertTrue(qa.restore())
        XCTAssertEqual(qa.recentlyClosedCount, 1)

        // Save all toast
        qa.saveAll(to: dir)
        XCTAssertEqual(Toast.current?.title, "Saved 2 captures")
        XCTAssertEqual(Toast.current?.message, "All of them are in \(dir.lastPathComponent).")
        XCTAssertEqual(qa.stackedCardCount, 0)
    }

    func testQuickAccessPolishOpenWithCloseAutoClosePauseFlashDragAndMedia() async throws {
        _ = NSApplication.shared
        let src = try picture(240, 150)

        // HoverKeys arming timeout = 4 s
        XCTAssertEqual(HoverKeys().idleLimit, .seconds(4))

        // Open with & Show in Finder close the card
        var openedWith = 0, revealed = 0
        let qa = QuickAccess(files: .init(chooseApplication: { _ in openedWith += 1 },
                                          reveal: { _ in revealed += 1 }))
        defer { qa.shutDown() }
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0), present: true,
                copy: {}, save: {}, edit: {}, pin: {}, text: {})
        var menu = try XCTUnwrap(qa.panel?.contentView?.menu)
        let openWithItem = try XCTUnwrap(menu.item(withTitle: "Open with…"))
        _ = NSApp.sendAction(try XCTUnwrap(openWithItem.action), to: openWithItem.target, from: openWithItem)
        XCTAssertEqual(openedWith, 1)
        XCTAssertNil(qa.panel)

        qa.show(src, preferences: QuickAccessPreferences(timeout: 0), present: true,
                copy: {}, save: {}, edit: {}, pin: {}, text: {})
        menu = try XCTUnwrap(qa.panel?.contentView?.menu)
        let revealItem = try XCTUnwrap(menu.item(withTitle: "Show in Finder"))
        _ = NSApp.sendAction(try XCTUnwrap(revealItem.action), to: revealItem.target, from: revealItem)
        XCTAssertEqual(revealed, 1)
        XCTAssertNil(qa.panel)

        // Auto-close timer pauses on hover and preserves remaining time (does not reset to full 5s)
        qa.show(src, preferences: QuickAccessPreferences(timeout: 5), present: true,
                copy: {}, save: {}, edit: {}, pin: {}, text: {})
        let timedPanel = try XCTUnwrap(qa.panel)
        let timedCard = try XCTUnwrap(timedPanel.contentView as? QuickAccessCard)
        try await Task.sleep(for: .milliseconds(250))
        timedCard.setHovered(true)
        let pausedRemaining = try XCTUnwrap(qa.remainingAutoCloseTime(for: timedPanel))
        XCTAssertLessThan(pausedRemaining, 4.9)
        XCTAssertGreaterThan(pausedRemaining, 3.0)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(try XCTUnwrap(qa.remainingAutoCloseTime(for: timedPanel)), pausedRemaining, accuracy: 0.05)

        // Flash message ends early when pointer moves > 3 px
        timedCard.flash("Copied 2 lines", pointerOrigin: CGPoint(x: 100, y: 100))
        XCTAssertTrue(timedCard.isFlashing)
        let moveEvent = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved,
                                                         location: timedPanel.convertPoint(fromScreen: CGPoint(x: 106, y: 100)),
                                                         modifierFlags: [], timestamp: 0,
                                                         windowNumber: timedPanel.windowNumber, context: nil,
                                                         eventNumber: 0, clickCount: 0, pressure: 0))
        timedCard.mouseMoved(with: moveEvent)
        XCTAssertFalse(timedCard.isFlashing)
        qa.dismiss(timedPanel, remember: false, animated: false)

        // Drag-out dims card to 0.35, builds ghost, and uses real filename
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0), present: true, restoreImage: nil,
                copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                suggestedFilename: "Screenshot-2026-12-25.png")
        let dragPanel = try XCTUnwrap(qa.panel)
        let dragCard = try XCTUnwrap(dragPanel.contentView as? QuickAccessCard)
        let thumb = try XCTUnwrap(descendants(dragCard, PromiseThumbnail.self).first)
        let url = try XCTUnwrap(thumb.dragPayload() as? NSURL) as URL
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertEqual(url.lastPathComponent, "Screenshot-2026-12-25.png")
        XCTAssertNotNil(thumb.dragGhostImage())
        thumb.onDragStateChanged?(true, false)
        XCTAssertEqual(dragPanel.alphaValue, 0.35, accuracy: 0.01)
        thumb.onDragStateChanged?(false, false)
        XCTAssertEqual(dragPanel.alphaValue, 1.0, accuracy: 0.01)
        qa.dismiss(dragPanel, remember: false, animated: false)

        // Media card shows media strip + Pin button, hides Edit when no media editor applies
        let fakeMovie = URL(fileURLWithPath: "/tmp/Demo.mp4")
        qa.show(src, preferences: QuickAccessPreferences(timeout: 0), present: false, mediaURL: fakeMovie,
                restoreImage: nil, copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                media: nil, mediaDuration: 42, mediaFileSize: 2_500_000)
        let mediaCard = try XCTUnwrap(qa.panel?.contentView as? QuickAccessCard)
        XCTAssertNotNil(descendants(mediaCard, QuickAccessMediaStrip.self).first)
        let mediaButtons = descendants(mediaCard, ChromeButton.self).map(\.title)
        XCTAssertTrue(mediaButtons.contains("Pin"))
        XCTAssertFalse(mediaButtons.contains("Edit"), "Hide Edit when no media editor applies")

        // Horizontal slide entrance on left/right anchors
        let area = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let cardSz = CGSize(width: 192, height: 120)
        let leftTarget = QuickAccessAnchor.left.origin(in: area, size: cardSz, inset: 16)
        let leftStart = QuickAccessAnchor.left.enterOrigin(target: leftTarget, size: cardSz, in: area, travel: 12)
        XCTAssertEqual(leftStart.y, leftTarget.y)
        XCTAssertLessThan(leftStart.x, leftTarget.x)
        let rightTarget = QuickAccessAnchor.right.origin(in: area, size: cardSz, inset: 16)
        let rightStart = QuickAccessAnchor.right.enterOrigin(target: rightTarget, size: cardSz, in: area, travel: 12)
        XCTAssertEqual(rightStart.y, rightTarget.y)
        XCTAssertGreaterThan(rightStart.x, rightTarget.x)
    }

    func testTallPreviewEitherOrientationAnd140msFade() throws {
        XCTAssertEqual(TallPreview.minimumShape, 3.0)
        XCTAssertEqual(TallPreview.minimumLongSide, 400)
        XCTAssertEqual(TallPreview.fadeDurationMs, 140)

        // Below 400 px -> rejected even at 4:1
        XCTAssertFalse(TallPreview.shouldOffer(size: CGSize(width: 80, height: 320)))
        // Below 3x -> rejected even above 400 px
        XCTAssertFalse(TallPreview.shouldOffer(size: CGSize(width: 200, height: 500)))
        // Tall >= 400 & >= 3x -> offered
        XCTAssertTrue(TallPreview.shouldOffer(size: CGSize(width: 120, height: 420)))
        // Ultra-wide >= 400 & >= 3x -> offered
        XCTAssertTrue(TallPreview.shouldOffer(size: CGSize(width: 1200, height: 300)))

        // Whole-capture aspect-preserving placement in band above card
        let area = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let card = CGRect(x: 1232, y: 16, width: 192, height: 120)
        let wideFrame = try XCTUnwrap(TallPreview.frame(image: CGSize(width: 1200, height: 300), card: card, area: area))
        XCTAssertEqual(wideFrame.width / wideFrame.height, 4.0, accuracy: 0.05)
        XCTAssertGreaterThanOrEqual(wideFrame.minY, card.maxY + 12)
    }

    // MARK: - 2. Pins

    func testPinDoubleClick5ChipsZoomChipLockBadgeAndKeyboard() throws {
        _ = NSApplication.shared
        let src = try picture(300, 200)
        let pins = Pins()
        defer { pins.closeAll() }
        var edits = 0, copies = 0, saves = 0
        let before = Set(NSApp.windows)
        pins.add(src, edit: { edits += 1 }, copy: { copies += 1 }, save: { saves += 1 })
        let window = try XCTUnwrap(NSApp.windows.first { !before.contains($0) && $0.title == "Pinned Capture" })
        let surface = try XCTUnwrap(window.contentView as? PinSurface)

        // 5-chip toolbar in exact order, 28x28, 8px radius
        surface.setHovered(true)
        let buttons = descendants(surface, ContextChromeButton.self)
        XCTAssertEqual(buttons.map(\.title), ["Edit", "Copy", "Save", "Lock", "Close"])
        for btn in buttons {
            XCTAssertEqual(btn.frame.size, CGSize(width: 28, height: 28))
            XCTAssertEqual(btn.radius, 8)
        }
        // Context menu "Edit" (not "Annotate")
        XCTAssertEqual(surface.menu?.items.first?.title, "Edit")

        // Persistent zoom-% chip under toolbar
        XCTAssertTrue(surface.isZoomChipVisible)
        XCTAssertEqual(surface.zoomChipText, "100%")

        // Tooltips with key chords
        XCTAssertEqual(surface.tooltipText(for: "Copy"), "Copy (⌘C)")
        XCTAssertEqual(surface.tooltipText(for: "Save"), "Save (⌘S)")
        XCTAssertEqual(surface.tooltipText(for: "Lock"), "Lock (click-through) — ⌘L")
        XCTAssertEqual(PinSurface.tooltipDelayMs, 300)

        // Tab focus ring + Return activation
        XCTAssertTrue(surface.handlePinKey(try keyEvent(48, characters: "\t")))
        XCTAssertEqual(surface.focusedChipKey, "Edit")
        XCTAssertTrue(surface.handlePinKey(try keyEvent(36, characters: "\r")))
        XCTAssertEqual(edits, 1)
        XCTAssertTrue(surface.handlePinKey(try keyEvent(48, characters: "\t")))
        XCTAssertEqual(surface.focusedChipKey, "Copy")
        XCTAssertTrue(surface.handlePinKey(try keyEvent(49, characters: " ")))
        XCTAssertEqual(copies, 1)

        // Pointer-anchored scroll-zoom x1.1 clamped to 0.2-3.0x
        XCTAssertEqual(PinSurface.adjustScale(1.0, deltaY: 1), 1.1, accuracy: 0.0001)
        XCTAssertEqual(PinSurface.adjustScale(3.0, deltaY: 1), 3.0, accuracy: 0.0001)
        XCTAssertEqual(PinSurface.adjustScale(0.2, deltaY: -1), 0.2, accuracy: 0.0001)

        // Opacity step 0.1 with 0.3 floor + Cmd+0 reset to 100%
        XCTAssertEqual(PinSurface.adjustOpacity(1.0, deltaY: -1), 0.9, accuracy: 0.0001)
        XCTAssertEqual(PinSurface.adjustOpacity(0.3, deltaY: -1), 0.3, accuracy: 0.0001)
        let wheelDown = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -1, wheel2: 0, wheel3: 0))
        wheelDown.flags = .maskCommand
        surface.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheelDown)))
        XCTAssertEqual(window.alphaValue, 0.9, accuracy: 0.01)
        XCTAssertEqual(surface.readoutText, "Opacity 90%")
        XCTAssertTrue(surface.handlePinKey(try keyEvent(29, characters: "0", modifiers: .command)))
        XCTAssertEqual(window.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(surface.readoutText, "100%")

        // Always-on lock badge on locked pin even when not hovered
        surface.setHovered(false)
        surface.locked = true
        XCTAssertTrue(surface.isLockBadgeVisible)
        XCTAssertEqual(surface.tooltipText(for: "Lock"), "Unlock — ⌘L")
        surface.locked = false
        XCTAssertFalse(surface.isLockBadgeVisible)

        // Cascade 24 px x (index % 8)
        let area = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let c0 = Pins.cascadeOrigin(area: area, size: CGSize(width: 200, height: 150), index: 0)
        let c1 = Pins.cascadeOrigin(area: area, size: CGSize(width: 200, height: 150), index: 1)
        XCTAssertEqual(c1.x - c0.x, 24)
        XCTAssertEqual(c0.y - c1.y, 24)

        // Double-click closes pin (and does NOT increment edits)
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 150, y: 100),
                                                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: 150, y: 100),
                                                  modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
        surface.mouseDown(with: down)
        surface.mouseUp(with: up)
        XCTAssertEqual(edits, 1, "Double-click must close pin, not open editor")
        XCTAssertFalse(window.isVisible)
    }

    func testPinLockSwapGlidesWidthOver220ms() async throws {
        _ = NSApplication.shared
        let previous = WinShotMotion.policy
        WinShotMotion.policy = { true }
        defer { WinShotMotion.policy = previous }

        let pins = Pins()
        defer { pins.closeAll() }
        let before = Set(NSApp.windows)
        pins.add(try picture(320, 220), edit: {}, copy: {}, save: {})
        let window = try XCTUnwrap(NSApp.windows.first { !before.contains($0) && $0.title == "Pinned Capture" })
        let surface = try XCTUnwrap(window.contentView as? PinSurface)
        surface.setHovered(true)
        try await Task.sleep(for: .milliseconds(220))
        let unlockedW = surface.toolbarWidth
        surface.locked = true
        XCTAssertTrue(surface.isLockSwapAnimating)
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertFalse(surface.isLockSwapAnimating)
        XCTAssertLessThan(surface.toolbarWidth, unlockedW)
    }

    // MARK: - 3. History & Borderless Quick Preview

    func testHistoryRestore5HoverButtons3LevelEscSourceBadgeAndEmptyState() throws {
        _ = NSApplication.shared
        defer { Toast.dismiss() }
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalStore(directory: dir)

        // Empty state with "New capture" button
        var triggeredNewCapture = 0
        let emptyHistory = HistoryWindow(store: store, newCapture: { triggeredNewCapture += 1 }, open: { _ in })
        defer { emptyHistory.close() }
        XCTAssertTrue(emptyHistory.isEmptyStateVisible)
        let emptyRoot = try XCTUnwrap(emptyHistory.window?.contentView)
        try XCTUnwrap(descendants(emptyRoot, ChromeButton.self).first { $0.title == "New capture" }).performClick(nil)
        XCTAssertEqual(triggeredNewCapture, 1)

        // Populated history with sourceApp + Restore -> Quick Access + 5 labeled hover buttons + 3-level Esc
        try store.addToHistory("png", limit: 10, sourceApp: "Safari") { try Images.png(self.picture(120, 80)).write(to: $0) }
        try store.addToHistory("png", limit: 10, sourceApp: "Xcode") { try Images.png(self.picture(140, 90)).write(to: $0) }

        var restoredURLs: [URL] = []
        let history = HistoryWindow(store: store, restore: { _, url in restoredURLs.append(url) }, open: { _ in })
        let window = try XCTUnwrap(history.window)
        history.showWindow(nil)
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let grid = try XCTUnwrap(descendants(root, HistoryGrid.self).first)
        let search = try XCTUnwrap(descendants(root, NSSearchField.self).first)

        // Source-app badge + 5 labeled hover buttons: Restore, Copy, Edit, Pin, Delete
        let item = try XCTUnwrap(history.collectionView(grid, itemForRepresentedObjectAt: IndexPath(item: 0, section: 0)) as? HistoryCard)
        XCTAssertEqual(item.sourceAppBadgeText, "Xcode")
        XCTAssertEqual(item.hoverButtonTitles, ["Restore", "Copy", "Edit", "Pin", "Delete"])
        item.actions[0]()
        XCTAssertEqual(restoredURLs.count, 1)

        // Borderless Quick Preview geometry & timings
        XCTAssertEqual(HistoryPreviewPanel.fadeInMs, 280)
        XCTAssertEqual(HistoryPreviewPanel.fadeOutMs, 220)
        grid.selectionIndexPaths = [IndexPath(item: 0, section: 0)]
        grid.keyDown(with: try keyEvent(49, characters: " "))
        let preview = try XCTUnwrap(history.previewPanel)
        XCTAssertTrue(preview.styleMask.contains(.borderless))
        XCTAssertFalse(preview.styleMask.contains(.titled))
        XCTAssertTrue(preview.isVisible)
        // Esc closes preview first
        XCTAssertTrue(history.handleEscape())
        XCTAssertFalse(preview.isVisible)
        XCTAssertTrue(window.isVisible)

        // Selection mode + "N selected  <size>" readout + 3-level Esc
        search.stringValue = "Xcode"
        history.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        history.toggleSelectMode()
        history.selectAllCaptures()
        XCTAssertTrue(history.selectMode)
        XCTAssertTrue(history.selectionSummaryText.hasPrefix("1 selected  "))

        // Level 1 Esc: exit selection mode
        XCTAssertTrue(history.handleEscape())
        XCTAssertFalse(history.selectMode)
        XCTAssertEqual(search.stringValue, "Xcode")
        XCTAssertTrue(window.isVisible)

        // Level 2 Esc: clear search
        XCTAssertTrue(history.handleEscape())
        XCTAssertEqual(search.stringValue, "")
        XCTAssertTrue(window.isVisible)

        // Level 3 Esc: close window
        XCTAssertTrue(history.handleEscape())
        XCTAssertFalse(window.isVisible)
    }

    // MARK: - 4. Recording Setup, Control Bar, Video Trimmer & GIF Editor

    func testRecordingSetupFullControlsAndSettingsSync() throws {
        _ = NSApplication.shared
        var syncedOptions: RecordingOptions?
        var syncedGifFPS: Int32?
        var syncedCountdown: Int?
        var defaults = RecordingOptions.standard
        defaults.microphone = true
        defaults.camera = true
        let mics = [RecordingDevices.DeviceDescriptor(id: "mic-1", name: "MacBook Pro Mic")]
        let cams = [RecordingDevices.DeviceDescriptor(id: "cam-1", name: "FaceTime HD Camera")]
        let choice = RecordingChoice(pixels: CGSize(width: 1280, height: 720), defaults: defaults,
                                     preferGIF: false, gifFPS: 20, countdownSeconds: 3,
                                     microphones: mics, cameras: cams,
                                     onSettingsSync: { opts, gif, cd in
                                         syncedOptions = opts
                                         syncedGifFPS = gif
                                         syncedCountdown = cd
                                     })
        defer { choice.close() }
        let root = try XCTUnwrap(choice.panel.contentView)
        let popups = descendants(root, NSPopUpButton.self)
        let labels = Set(popups.compactMap { $0.accessibilityLabel() })
        for required in ["Aspect ratio", "Frame rate", "Quality", "GIF frame rate",
                         "Microphone device", "Camera", "Webcam position"] {
            XCTAssertTrue(labels.contains(required), "Missing popup \(required)")
        }
        let cursor = try XCTUnwrap(descendants(root, ChromeCheckbox.self).first { $0.accessibilityLabel() == "Show cursor" })
        let sizeField = try XCTUnwrap(descendants(root, NSTextField.self).first { $0.accessibilityLabel() == "Webcam size" })
        let countdownField = try XCTUnwrap(descendants(root, NSTextField.self).first { $0.accessibilityLabel() == "Countdown" })
        XCTAssertEqual(countdownField.integerValue, 3)

        // Exercise bi-directional sync
        let fps = try XCTUnwrap(popups.first { $0.accessibilityLabel() == "Frame rate" })
        fps.selectItem(withTitle: "30 fps")
        _ = NSApp.sendAction(try XCTUnwrap(fps.action), to: fps.target, from: fps)
        XCTAssertEqual(syncedOptions?.fps, 30)

        let gifFps = try XCTUnwrap(popups.first { $0.accessibilityLabel() == "GIF frame rate" })
        gifFps.selectItem(withTitle: "15 fps")
        _ = NSApp.sendAction(try XCTUnwrap(gifFps.action), to: gifFps.target, from: gifFps)
        XCTAssertEqual(syncedGifFPS, 15)

        sizeField.integerValue = 99
        _ = NSApp.sendAction(try XCTUnwrap(sizeField.action), to: sizeField.target, from: sizeField)
        XCTAssertEqual(syncedOptions?.cameraSize, 45, "Webcam size clamps to 10-45%")

        countdownField.integerValue = 5
        _ = NSApp.sendAction(try XCTUnwrap(countdownField.action), to: countdownField.target, from: countdownField)
        XCTAssertEqual(syncedCountdown, 5)

        cursor.performClick(nil)
        XCTAssertEqual(syncedOptions?.cursor, false)
    }

    func testRecordingControlBarPulseTooltipsKeyboardDiscardAndSaving() throws {
        _ = NSApplication.shared
        var pauses = 0, restarts = 0, stops = 0, discards = 0
        let panel = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:12"),
                                              pause: { pauses += 1 }, restart: { restarts += 1 },
                                              stop: { stops += 1 }, discard: { discards += 1 },
                                              stopHotkey: "⇧ ⌘ 5")
        defer { panel.close() }
        let bar = try XCTUnwrap(panel.contentView as? RecordingControlBarView)

        // 1.6 s sine wave pulse formula
        XCTAssertEqual(RecordingControlBarView.pulsePeriodSeconds, 1.6, accuracy: 0.001)
        let peak = RecordingControlBarView.pulseAlpha(at: 0.4, animated: true)
        let trough = RecordingControlBarView.pulseAlpha(at: 1.2, animated: true)
        XCTAssertGreaterThan(peak, 0.99)
        XCTAssertLessThan(trough, 0.5)

        // Exact tooltips
        XCTAssertEqual(bar.actionableButtons[0].toolTip, "Pause recording")
        XCTAssertEqual(bar.actionableButtons[1].toolTip, "Restart the take")
        XCTAssertEqual(bar.actionableButtons[2].toolTip, "Stop and save (Esc or ⇧ ⌘ 5)")
        XCTAssertEqual(bar.actionableButtons[3].toolTip, "Discard the take (Shift+Esc)")

        // Distinct discard hover color
        let discardBtn = try XCTUnwrap(bar.actionableButtons[3] as? RecordingDiscardCellButton)
        XCTAssertEqual(discardBtn.hoverFace, RecordingDiscardCellButton.hoverTint)

        // Keyboard nav: Tab -> Pause -> Space toggles pause and updates tooltip to Resume recording
        XCTAssertTrue(bar.handleKey(try keyEvent(48, characters: "\t")))
        XCTAssertEqual(bar.focusedCellIndex, 0)
        XCTAssertTrue(bar.handleKey(try keyEvent(49, characters: " ")))
        XCTAssertEqual(pauses, 1)
        XCTAssertEqual(bar.actionableButtons[0].toolTip, "Resume recording")

        // Right arrow -> Restart -> Return activates restart
        XCTAssertTrue(bar.handleKey(try keyEvent(124)))
        XCTAssertEqual(bar.focusedCellIndex, 1)
        XCTAssertTrue(bar.handleKey(try keyEvent(36, characters: "\r")))
        XCTAssertEqual(restarts, 1)

        // Saving state paints "Saving…" visibly and sets accessibility label "Saving the recording"
        RecordingPanel.showSaving(on: panel)
        XCTAssertTrue(bar.isSaving)
        XCTAssertEqual(bar.savingStateText, "Saving…")
        XCTAssertEqual(bar.accessibilityLabel(), "Saving the recording")
    }

    func testVideoTrimmerAndGifEditorKeyboardStepModifiers() throws {
        _ = NSApplication.shared
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try picture(320, 180)
        let demoURL = dir.appendingPathComponent("Demo.mp4")

        // Video trimmer: Shift+Arrow = 10 frames, Cmd/Ctrl+Arrow = 5 seconds, tooltip says "ten frames"
        let video = MediaEditor(url: demoURL, gif: false, proofImage: src, settingsStore: LocalStore(directory: dir), report: { _ in })
        defer { video.close() }
        let root = try XCTUnwrap(video.window?.contentView)
        let hint = descendants(root, NSTextField.self).first { $0.stringValue.contains("Arrows step") }
        XCTAssertEqual(hint?.toolTip, "Shift + arrow steps ten frames. Scroll to zoom.")
        let startPlayhead = video.playheadSeconds
        XCTAssertTrue(video.shortcut(try keyEvent(124, modifiers: .shift), gif: false))
        XCTAssertEqual(video.playheadSeconds - startPlayhead, 10.0 / 30.0, accuracy: 0.002)
        // Cmd+Left steps back 5 seconds (clamped to 0)
        XCTAssertTrue(video.shortcut(try keyEvent(123, modifiers: .command), gif: false))
        XCTAssertEqual(video.playheadSeconds, 0, accuracy: 0.002)
        // Ctrl+Right steps forward 5 seconds (clamped to duration 4.0)
        XCTAssertTrue(video.shortcut(try keyEvent(124, modifiers: .control), gif: false))
        XCTAssertEqual(video.playheadSeconds, 4.0, accuracy: 0.002)

        // GIF editor: Arrow = 1f, Shift+Arrow = 10f, Cmd/Ctrl+Arrow = 50f
        let gif = MediaEditor(url: demoURL, gif: true, proofImage: src, settingsStore: LocalStore(directory: dir), report: { _ in })
        defer { gif.close() }
        XCTAssertTrue(gif.shortcut(try keyEvent(115), gif: true)) // Home -> 0
        XCTAssertEqual(gif.playheadSeconds, 0, accuracy: 0.002)
        XCTAssertTrue(gif.shortcut(try keyEvent(124, modifiers: .shift), gif: true))
        XCTAssertEqual(gif.playheadSeconds, 10.0 / 30.0, accuracy: 0.002)
        XCTAssertTrue(gif.shortcut(try keyEvent(124, modifiers: .command), gif: true))
        XCTAssertEqual(gif.playheadSeconds, 60.0 / 30.0, accuracy: 0.002)
        XCTAssertTrue(gif.shortcut(try keyEvent(123, modifiers: .control), gif: true))
        XCTAssertEqual(gif.playheadSeconds, 10.0 / 30.0, accuracy: 0.002)
    }

    // MARK: - 5. Scrolling clean large displacement does NOT falsely trigger .slowDown

    func testScrollingCleanLargeDisplacementDoesNotTriggerSlowDown() async throws {
        // Clean match with a large displacement (72% of viewport) must NOT trigger .slowDown
        let frame0 = try stripedScrollFrame(offset: 0, width: 120, height: 200)
        let frame1 = try stripedScrollFrame(offset: 144, width: 120, height: 200)
        var calls = 0
        let source = ScrollSource(
            image: {
                calls += 1
                return calls == 1 ? frame0 : frame1
            },
            isVisible: { true },
            pointerInside: { true },
            canAutoScroll: { false },
            post: { _, _ in }
        )
        let session = ScrollingCapture(source: source, rect: CGRect(x: 0, y: 0, width: 120, height: 200),
                                       region: CGRect(x: 100, y: 100, width: 120, height: 200),
                                       direction: .down)
        let task = Task { try await session.run() }
        for _ in 0..<40 where session.panel == nil { try await Task.sleep(for: .milliseconds(10)) }
        session.start()
        for _ in 0..<60 where !session.status.stringValue.contains("1 matched") { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(session.hint, .none)
        XCTAssertTrue(session.status.stringValue.contains("1 matched"))
        session.cancel()
        _ = try? await task.value
    }

    // MARK: - 6. Retina 2x Visual Proof Renderer (runs only when WINSHOT_WRITE_WAVEC_PROOF is set)

    func testWriteWaveCVisualProofsWhenRequested() throws {
        guard let outputPath = ProcessInfo.processInfo.environment["WINSHOT_WRITE_WAVEC_PROOF"], !outputPath.isEmpty else {
            return
        }
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // Rich synthetic screenshot fixture
        let fixture = try makeRichFixture(width: 800, height: 500)

        // 1. QuickAccess-16x10.png (showing crisp 16:10 center-cropped card with hover controls)
        let qa = QuickAccess()
        defer { qa.shutDown() }
        qa.show(fixture, preferences: QuickAccessPreferences(sizePercent: 100), present: false,
                copy: {}, save: {}, edit: {}, pin: {}, text: {})
        if let card = qa.panel?.contentView as? QuickAccessCard {
            card.setHovered(true)
            card.layoutSubtreeIfNeeded()
            try VisualProof.bitmap(card).write(to: folder.appendingPathComponent("QuickAccess-16x10.png"), options: .atomic)
        }

        // 2. Pin-5ChipAndZoom.png (5-chip toolbar Edit/Copy/Save/Lock/Close + persistent zoom-% chip)
        let pin = PinSurface(size: CGSize(width: 380, height: 240), image: fixture, rounded: true)
        pin.installToolbar()
        pin.setHovered(true)
        pin.layoutSubtreeIfNeeded()
        try VisualProof.bitmap(pin).write(to: folder.appendingPathComponent("Pin-5ChipAndZoom.png"), options: .atomic)

        // 3. Pin-LockedBadge.png (always-on lock badge on locked pin)
        let lockedPin = PinSurface(size: CGSize(width: 380, height: 240), image: fixture, rounded: true)
        lockedPin.installToolbar()
        lockedPin.locked = true
        lockedPin.setHovered(false)
        lockedPin.layoutSubtreeIfNeeded()
        try VisualProof.bitmap(lockedPin).write(to: folder.appendingPathComponent("Pin-LockedBadge.png"), options: .atomic)

        // 4. History-5HoverButtons.png (source-app badge + 5 labeled hover buttons Restore/Copy/Edit/Pin/Delete)
        let scratch = try scratchDir()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = LocalStore(directory: scratch)
        try store.addToHistory("png", limit: 10, sourceApp: "Safari") { try Images.png(fixture).write(to: $0) }
        try store.addToHistory("png", limit: 10, sourceApp: "Xcode") { try Images.png(fixture).write(to: $0) }
        let history = HistoryWindow(store: store, open: { _ in })
        defer { history.close() }
        if let root = history.window?.contentView {
            root.layoutSubtreeIfNeeded()
            if let grid = descendants(root, HistoryGrid.self).first,
               let card = history.collectionView(grid, itemForRepresentedObjectAt: IndexPath(item: 0, section: 0)) as? HistoryCard {
                card.view.frame = CGRect(x: 0, y: 0, width: 260, height: 205)
                card.setHoveredForTest(true)
                card.view.layoutSubtreeIfNeeded()
                try VisualProof.bitmap(card.view).write(to: folder.appendingPathComponent("History-5HoverButtons.png"), options: .atomic)
            }
        }

        // 5. RecordingSetup-Full.png (FPS, quality, GIF FPS, mic, camera, webcam pos/size, cursor, countdown)
        var recOpts = RecordingOptions.standard
        recOpts.microphone = true
        recOpts.camera = true
        recOpts.cameraCorner = .bottomRight
        recOpts.cameraSize = 24
        recOpts.clicks = true
        let choice = RecordingChoice(
            pixels: CGSize(width: 1280, height: 720), defaults: recOpts, preferGIF: false, gifFPS: 20,
            countdownSeconds: 3,
            microphones: [RecordingDevices.DeviceDescriptor(id: "m1", name: "MacBook Pro Microphone")],
            cameras: [RecordingDevices.DeviceDescriptor(id: "c1", name: "FaceTime HD Camera")]
        )
        defer { choice.close() }
        if let view = choice.panel.contentView {
            view.layoutSubtreeIfNeeded()
            try VisualProof.bitmap(view).write(to: folder.appendingPathComponent("RecordingSetup-Full.png"), options: .atomic)
        }

        // 6. RecordingControlBar.png (showing active pulsing bar, paused amber bar, and "Saving the recording" state)
        let activePanel = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:24"),
                                                    pause: {}, restart: {}, stop: {}, discard: {}, stopHotkey: "⇧⌘5")
        let pausedPanel = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:24"),
                                                    pause: {}, restart: {}, stop: {}, discard: {}, stopHotkey: "⇧⌘5")
        (pausedPanel.contentView as? RecordingControlBarView)?.togglePauseState()
        let savingPanel = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:24"),
                                                    pause: {}, restart: {}, stop: {}, discard: {}, stopHotkey: "⇧⌘5")
        RecordingPanel.showSaving(on: savingPanel)
        defer { activePanel.close(); pausedPanel.close(); savingPanel.close() }
        let composite = ShippedChrome.surface(ShippedChrome.canvas)
        composite.frame = CGRect(x: 0, y: 0, width: 280, height: 176)
        for (idx, p) in [savingPanel, pausedPanel, activePanel].enumerated() {
            if let v = p.contentView {
                v.frame.origin = CGPoint(x: 18, y: 16 + CGFloat(idx) * 52)
                composite.addSubview(v)
            }
        }
        composite.layoutSubtreeIfNeeded()
        try VisualProof.bitmap(composite).write(to: folder.appendingPathComponent("RecordingControlBar.png"), options: .atomic)

        // 7. QuickPreview-Borderless.png (borderless rounded quick preview)
        let previewPanel = HistoryPreviewPanel(contentRect: CGRect(x: 0, y: 0, width: 520, height: 336))
        defer { previewPanel.closeNow() }
        previewPanel.configure(image: Images.appKit(fixture), title: "Quick Preview",
                               size: CGSize(width: 520, height: 336), inset: 8,
                               in: CGRect(x: 0, y: 0, width: 1440, height: 900))
        if let v = previewPanel.contentView {
            v.layoutSubtreeIfNeeded()
            try VisualProof.bitmap(v).write(to: folder.appendingPathComponent("QuickPreview-Borderless.png"), options: .atomic)
        }
    }

    private func makeRichFixture(width: Int, height: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(Images.context(width, height))
        let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                            colors: [CGColor(srgbRed: 0.09, green: 0.14, blue: 0.25, alpha: 1),
                                     CGColor(srgbRed: 0.18, green: 0.34, blue: 0.62, alpha: 1)] as CFArray,
                            locations: [0, 1])!
        ctx.drawLinearGradient(bg, start: .zero, end: CGPoint(x: width, y: height), options: [])
        ctx.setFillColor(CGColor(srgbRed: 0.98, green: 0.985, blue: 0.995, alpha: 1))
        let cardRect = CGRect(x: 60, y: 50, width: width - 120, height: height - 100)
        ctx.addPath(CGPath(roundedRect: cardRect, cornerWidth: 16, cornerHeight: 16, transform: nil))
        ctx.fillPath()
        ctx.setFillColor(CGColor(srgbRed: 0.14, green: 0.48, blue: 0.96, alpha: 1))
        ctx.fill(CGRect(x: 96, y: height - 140, width: 220, height: 22))
        ctx.setFillColor(CGColor(srgbRed: 0.86, green: 0.89, blue: 0.94, alpha: 1))
        for i in 0..<5 {
            ctx.fill(CGRect(x: 96, y: height - 190 - i * 38, width: width - 220 - (i % 2) * 80, height: 14))
        }
        return try XCTUnwrap(ctx.makeImage())
    }
}
