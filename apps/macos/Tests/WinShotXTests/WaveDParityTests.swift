import AppKit
import WinShotStartup
import XCTest
@testable import WinShotX

@MainActor
final class WaveDParityTests: XCTestCase {

    // MARK: - Helpers

    private func makeImage(width: Int = 400, height: Int = 260, color: NSColor = NSColor(srgbRed: 0.94, green: 0.96, blue: 0.99, alpha: 1)) throws -> CGImage {
        let cg = try XCTUnwrap(Images.context(width, height))
        cg.setFillColor(color.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(cg.makeImage())
    }

    private func makeRichFixture(width: Int = 720, height: Int = 440) throws -> CGImage {
        let cg = try XCTUnwrap(Images.context(width, height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        cg.translateBy(x: 0, y: CGFloat(height))
        cg.scaleBy(x: CGFloat(width) / 720, y: -CGFloat(height) / 440)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1).setFill()
        CGRect(x: 0, y: 0, width: 720, height: 440).fill()
        NSColor(srgbRed: 0.11, green: 0.17, blue: 0.30, alpha: 1).setFill()
        CGRect(x: 0, y: 0, width: 720, height: 46).fill()
        for x in [20, 36, 52] {
            NSColor.white.withAlphaComponent(0.55).setFill()
            NSBezierPath(ovalIn: CGRect(x: x, y: 19, width: 8, height: 8)).fill()
        }
        let ink = NSColor(srgbRed: 0.10, green: 0.15, blue: 0.28, alpha: 1)
        ("WinShot Wave D Verification" as NSString).draw(at: CGPoint(x: 28, y: 68), withAttributes: [
            .font: NSFont.systemFont(ofSize: 24, weight: .bold), .foregroundColor: ink
        ])
        NSColor.white.setFill()
        NSBezierPath(roundedRect: CGRect(x: 28, y: 118, width: 316, height: 276), xRadius: 12, yRadius: 12).fill()
        NSBezierPath(roundedRect: CGRect(x: 376, y: 118, width: 316, height: 276), xRadius: 12, yRadius: 12).fill()
        ("Top Edge Visibility Check" as NSString).draw(at: CGPoint(x: 46, y: 138), withAttributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: ink
        ])
        ("Row 2 sits cleanly above this canvas" as NSString).draw(at: CGPoint(x: 46, y: 168), withAttributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: ink.withAlphaComponent(0.75)
        ])
        return try XCTUnwrap(cg.makeImage())
    }

    private func mouse(_ type: NSEvent.EventType, in view: NSView, at point: CGPoint,
                       modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: modifiers,
            timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil,
            eventNumber: 0, clickCount: clicks, pressure: 1
        ))
    }

    private func key(_ code: UInt16, chars: String = "", modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: chars,
            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
        ))
    }

    private func descendants<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
        var out: [T] = []
        if let hit = root as? T { out.append(hit) }
        for child in root.subviews { out.append(contentsOf: descendants(child, type)) }
        return out
    }

    private func hostWindow(for view: NSView) -> NSWindow {
        let win = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.contentView = view
        return win
    }

    private func scratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("winshot-waved-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - SECTION A TESTS (A-P0-1, A-P0-2, A-P1-1..5, A-P2)

    func testAP0_1_DesktopIconCoverCoversExactFullScreenFrameIncludingMenuBarAndNotch() throws {
        _ = NSApplication.shared
        for screen in NSScreen.screens {
            let panel = DesktopIconCover.makeWindow(frame: screen.frame, color: .black, wallpaper: nil, scaling: nil, clips: true)
            defer { panel.close() }
            XCTAssertEqual(panel.level.rawValue, Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
            XCTAssertEqual(panel.frame, screen.frame, "DesktopIconCover frame must equal exact screen.frame including menu bar/notch")
            XCTAssertEqual(panel.constrainFrameRect(screen.frame, to: screen), screen.frame)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            XCTAssertEqual(panel.frame, screen.frame, "DesktopIconCover frame must stay exact after orderFrontRegardless")
            panel.orderOut(nil)
        }
    }

    func testAP0_2_AllInOneDragAlwaysAutoConfirmsEvenWithAdjustSelectionEnabled() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try makeImage(width: 800, height: 500))
        var prefs = SelectorPreferences.standard
        prefs.adjustSelection = true
        var result: Selection?
        let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 800, height: 500), display: display,
                                color: false, measure: false, windows: [], windowOnly: false, allInOne: true,
                                preferences: prefs, command: .allInOne) { result = $0 }
        let host = hostWindow(for: view)
        defer { host.close() }

        view.mouseDown(with: try mouse(.leftMouseDown, in: view, at: CGPoint(x: 100, y: 120)))
        view.mouseDragged(with: try mouse(.leftMouseDragged, in: view, at: CGPoint(x: 260, y: 240)))
        view.mouseUp(with: try mouse(.leftMouseUp, in: view, at: CGPoint(x: 260, y: 240)))

        guard case .region = result else {
            return XCTFail("All-in-One drag must auto-confirm immediately even when adjustSelection == true")
        }
    }

    func testAP1_1_MeasurePanelStartsAtZeroAlphaWhenMotionEnabled() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let saved = WinShotMotion.policy
        defer { WinShotMotion.policy = saved }

        WinShotMotion.policy = { true }
        let animatedPanel = MeasurementOverlay.makePanel(frame: screen.frame)
        defer { animatedPanel.close() }
        XCTAssertEqual(animatedPanel.alphaValue, 0, accuracy: 0.001, "Measure panel must start transparent before orderFront when motion is enabled")

        WinShotMotion.policy = { false }
        let staticPanel = MeasurementOverlay.makePanel(frame: screen.frame)
        defer { staticPanel.close() }
        XCTAssertEqual(staticPanel.alphaValue, 1, accuracy: 0.001)
    }

    func testAP1_2_ShiftClickCombinedMaskNeverDoubleInvertsOverlappingOutlineAndUnion() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let whiteImg = try makeImage(width: 400, height: 300, color: .white)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: whiteImg)
        let picks = RegionPicks()
        let pickedRect = CGRect(x: 80, y: 60, width: 160, height: 120)
        picks.toggle(RegionPick(region: CaptureRegion(displayID: display.id, pixels: pickedRect), image: whiteImg))
        let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), display: display,
                                color: false, measure: false, windows: [], windowOnly: false, picks: picks) { _ in }
        let origin = view.desktopOrigin
        // Hover a target strictly inside the picked union -> outline overlaps union!
        view.showProofWindow(CaptureWindow(id: 9, frame: CGRect(x: origin.x + 110, y: origin.y + 85, width: 80, height: 60)))
        let png = try VisualProof.bitmap(view, scale: 1)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png))
        // Pixel inside the overlap (150, 115) must stay bright white (>0.9), NOT darkened by even-odd inversion!
        let insideOverlap = try XCTUnwrap(rep.colorAt(x: 150, y: 115)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(insideOverlap.redComponent, 0.9, "Overlapping outline inside combined union must stay bright")
        XCTAssertGreaterThan(insideOverlap.greenComponent, 0.9)
        XCTAssertGreaterThan(insideOverlap.blueComponent, 0.9)
        // Pixel outside both union and outline (20, 20) must remain dimmed (~140/255 ≈ 0.55)
        let outside = try XCTUnwrap(rep.colorAt(x: 20, y: 20)?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(outside.redComponent, 0.7, "Area outside selection and union must stay dimmed")
    }

    func testAP1_3_AimAidsStayHiddenDuringPendingSelectionMoveResizeAndEdgePress() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try makeImage(width: 600, height: 400))
        var prefs = SelectorPreferences.standard
        prefs.adjustSelection = true
        let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), display: display,
                                color: false, measure: false, windows: [], windowOnly: false, preferences: prefs) { _ in }
        let host = hostWindow(for: view)
        defer { host.close() }

        // Create pending selection [100, 100, 200, 120]
        view.mouseDown(with: try mouse(.leftMouseDown, in: view, at: CGPoint(x: 100, y: 100)))
        view.mouseDragged(with: try mouse(.leftMouseDragged, in: view, at: CGPoint(x: 300, y: 220)))
        XCTAssertTrue(view.aimAidsVisible, "Initial marquee drag shows aim aids")
        view.mouseUp(with: try mouse(.leftMouseUp, in: view, at: CGPoint(x: 300, y: 220)))
        XCTAssertFalse(view.aimAidsVisible, "Framed pending selection hides aim aids")

        // Moving pending selection -> must stay hidden
        view.mouseDown(with: try mouse(.leftMouseDown, in: view, at: CGPoint(x: 200, y: 160)))
        view.mouseDragged(with: try mouse(.leftMouseDragged, in: view, at: CGPoint(x: 220, y: 170)))
        XCTAssertFalse(view.aimAidsVisible, "Moving pending selection must keep aim aids hidden")
        view.mouseUp(with: try mouse(.leftMouseUp, in: view, at: CGPoint(x: 220, y: 170)))

        // Resizing pending selection via bottom-right corner handle -> must stay hidden
        let corner = CGPoint(x: 320, y: 230)
        view.mouseDown(with: try mouse(.leftMouseDown, in: view, at: corner))
        view.mouseDragged(with: try mouse(.leftMouseDragged, in: view, at: CGPoint(x: 350, y: 260)))
        XCTAssertFalse(view.aimAidsVisible, "Resizing pending selection must keep aim aids hidden")
        view.mouseUp(with: try mouse(.leftMouseUp, in: view, at: CGPoint(x: 350, y: 260)))

        // Edge-pressing pending selection -> must stay hidden
        view.mouseDown(with: try mouse(.leftMouseDown, in: view, at: CGPoint(x: 120, y: 160)))
        XCTAssertFalse(view.aimAidsVisible, "Edge-pressing pending selection must keep aim aids hidden")
        view.mouseUp(with: try mouse(.leftMouseUp, in: view, at: CGPoint(x: 120, y: 160)))
    }

    func testAP1_4_AllInOneRegionClickClearsStaleWindowHoverImmediately() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try makeImage(width: 800, height: 500))
        let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 800, height: 500), display: display,
                                color: false, measure: false, windows: [], windowOnly: false, allInOne: true,
                                command: .allInOne) { _ in }
        let origin = view.desktopOrigin
        let win = CaptureWindow(id: 42, frame: CGRect(x: origin.x + 120, y: origin.y + 120, width: 300, height: 200), appName: "Notes")
        // Switch to Window mode (index 2) and hover window
        view.dockButtons[2].performClick(nil)
        view.showProofWindow(win)
        XCTAssertNotNil(view.hoverPresentation)
        XCTAssertEqual(view.hoverAmount, 1)
        XCTAssertTrue(view.hoverWindowStyle)

        // Click Region (index 0) -> stale window hover must clear immediately
        view.dockButtons[0].performClick(nil)
        XCTAssertNil(view.hoverAppName)
        XCTAssertNil(view.hoverPresentation)
        XCTAssertEqual(view.hoverAmount, 0)
        XCTAssertFalse(view.hoverWindowStyle)
    }

    func testAP1_5_ActionBarAppearsForAdjustableSelectionsInScrollingRecordAndGIF() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try makeImage(width: 600, height: 400))
        var prefs = SelectorPreferences.standard
        prefs.adjustSelection = true
        for cmd in [Command.scrolling, .scrollUp, .scrollHorizontal, .scrollLeft, .scrollDown, .record, .gif] {
            let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), display: display,
                                    color: false, measure: false, windows: [], windowOnly: false,
                                    preferences: prefs, command: cmd) { _ in }
            view.showProofSelection()
            let bar = try XCTUnwrap(view.actionBar, "actionBar must be created for \(cmd)")
            XCTAssertFalse(bar.isHidden, "actionBar must be visible for pending adjustable selection in \(cmd)")
        }
    }

    func testAP2_DisplayPickerConfirmRightmostAndWindowDKeyDisplayMode() throws {
        let model = DisplayPickerModel(displays: [DisplayPickerDescriptor(width: 2560, height: 1440, isPrimary: true),
                                                  DisplayPickerDescriptor(width: 1920, height: 1080)], intent: .capture)
        let card = DisplayPickerCardView(model: model)
        XCTAssertGreaterThan(card.confirmButton.frame.minX, card.cancelButton.frame.maxX,
                             "Confirm button must be rightmost with Cancel to its left")

        let screen = try XCTUnwrap(NSScreen.main)
        let display = FrozenDisplay(screen: screen, id: CGMainDisplayID(), image: try makeImage(width: 400, height: 300))
        let view = SelectorView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), display: display,
                                color: false, measure: false, windows: [], windowOnly: true) { _ in }
        view.keyDown(with: try key(2, chars: "d"))
        XCTAssertEqual(view.hoverAppName, "Display")
        XCTAssertEqual(view.hoverAppNamePresentation, "Display")
        XCTAssertEqual(view.baseCursor, SelectorCursors.camera, "Holding D in Window mode keeps the camera cursor")
    }

    // MARK: - SECTION B TESTS (B-P0-1..4, B-P1-1..6, B-P2)

    func testBP0_1_EditorReservesRow2HeightAboveCanvasScrollerWithZeroOverlap() throws {
        _ = NSApplication.shared
        let window = AnnotationEditor.makeWindow()
        let editor = AnnotationEditor(project: Project(source: try makeImage()), window: window, pin: { _ in }, report: { _ in })
        defer { withExtendedLifetime(editor) { window.close() } }
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let row2 = try XCTUnwrap(descendants(root, NSView.self).first { $0.accessibilityIdentifier() == "editor-properties" })
        // Row 2 sits 6 px above scroller.frame.maxY (40 px total reserved: 34 px Row 2 + 6 px top margin)
        XCTAssertEqual(row2.frame.height, 34, accuracy: 0.5)
        XCTAssertLessThanOrEqual(window.scroller.frame.maxY, row2.frame.minY - 5.5,
                                 "Canvas scroller must sit at least 6 px below Row 2 with zero overlap")
        XCTAssertEqual(row2.frame.minY - window.scroller.frame.maxY, 6, accuracy: 0.5)
    }

    func testBP0_2_And_BP0_3_ImageChipToggleAndCropKeepsImageStripVisible() throws {
        _ = NSApplication.shared
        let window = AnnotationEditor.makeWindow()
        let editor = AnnotationEditor(project: Project(source: try makeImage()), window: window, pin: { _ in }, report: { _ in })
        defer { withExtendedLifetime(editor) { window.close() } }
        let root = try XCTUnwrap(window.contentView)

        // Pan stays Pan when toggling Image chip
        editor.armTool(.pan)
        XCTAssertEqual(editor.canvas.currentTool, .pan)
        XCTAssertFalse(editor.imageGroupOpen)
        editor.clickGroupChip(4)
        XCTAssertEqual(editor.canvas.currentTool, .pan, "Clicking Image chip must NOT replace Pan with Select")
        XCTAssertTrue(editor.imageGroupOpen)
        XCTAssertEqual(editor.activeToolBarGroup(), 4)
        editor.clickGroupChip(4)
        XCTAssertEqual(editor.canvas.currentTool, .pan)
        XCTAssertFalse(editor.imageGroupOpen, "Clicking Image chip again must toggle it closed")

        // Drawing tool switches to Select and opens Image group
        editor.armTool(.pen)
        editor.clickGroupChip(4)
        XCTAssertEqual(editor.canvas.currentTool, .select)
        XCTAssertTrue(editor.imageGroupOpen)

        // B-P0-3: When Crop is active, activeToolBarGroup() == 4, ToolSlotDivider visible, and Image chip click is a no-op
        editor.armTool(.crop)
        XCTAssertEqual(editor.activeToolBarGroup(), 4, "Crop must keep Image strip active")
        let divider = try XCTUnwrap(descendants(root, NSView.self).first { $0.accessibilityIdentifier() == "editor-tool-slot-divider" })
        XCTAssertFalse(divider.isHidden, "ToolSlotDivider must remain visible while cropping")
        let groupTools = try XCTUnwrap(descendants(root, NSStackView.self).first { $0.accessibilityIdentifier() == "editor-group-tools" })
        XCTAssertGreaterThanOrEqual(groupTools.arrangedSubviews.count, 4, "Image strip actions must stay visible while cropping")

        editor.clickGroupChip(4)
        XCTAssertEqual(editor.canvas.currentTool, .crop, "Clicking Image chip while Crop is armed must do nothing")
    }

    func testBP0_4_CanvasFillChipModesAndExport() throws {
        _ = NSApplication.shared
        let source = try makeImage(width: 200, height: 120, color: NSColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        // Mark extending outside sourceBounds forces expanded canvas bounds!
        let mark = Mark(fields: ["type": "rectangle", "rect": [160, 80, 120, 90], "color": "#FF0000", "thickness": 2])
        let window = AnnotationEditor.makeWindow()
        let editor = AnnotationEditor(project: Project(source: source, marks: [mark]), window: window, pin: { _ in }, report: { _ in })
        defer { withExtendedLifetime(editor) { window.close() } }
        let root = try XCTUnwrap(window.contentView)
        let chip = try XCTUnwrap(descendants(root, ChromeButton.self).first { $0.accessibilityIdentifier() == "editor-canvas-fill-chip" })

        XCTAssertFalse(chip.isHidden, "CanvasFillChip must show when annotations expand canvas bounds")
        XCTAssertEqual(editor.canvasFillChipTitle, "Canvas: Auto")

        // Switch modes and verify export pixel in expanded area (e.g. x=240, y=20 is outside source [200x120] and outside mark)
        editor.setCanvasFillMode(.white)
        XCTAssertEqual(editor.canvasFillChipTitle, "Canvas: White")
        let whiteExport = try Renderer.flattened(editor.canvas.project)
        let whiteRep = NSBitmapImageRep(cgImage: whiteExport)
        let whitePx = try XCTUnwrap(whiteRep.colorAt(x: 240, y: 20)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(whitePx.redComponent, 0.95)
        XCTAssertGreaterThan(whitePx.alphaComponent, 0.95)

        editor.setCanvasFillMode(.black)
        XCTAssertEqual(editor.canvasFillChipTitle, "Canvas: Black")
        let blackExport = try Renderer.flattened(editor.canvas.project)
        let blackPx = try XCTUnwrap(NSBitmapImageRep(cgImage: blackExport).colorAt(x: 240, y: 20)?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(blackPx.redComponent, 0.05)
        XCTAssertGreaterThan(blackPx.alphaComponent, 0.95)

        editor.setCanvasFillMode(.transparent)
        XCTAssertEqual(editor.canvasFillChipTitle, "Canvas: Transparent")
        let clearExport = try Renderer.flattened(editor.canvas.project)
        let clearPx = try XCTUnwrap(NSBitmapImageRep(cgImage: clearExport).colorAt(x: 240, y: 20)?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(clearPx.alphaComponent, 0.05, "Transparent canvas fill must export transparent alpha")

        editor.setCanvasFillMode(.custom, customHex: "#33CC66")
        XCTAssertEqual(editor.canvasFillChipTitle, "Canvas: #33CC66")
        let customExport = try Renderer.flattened(editor.canvas.project)
        let customPx = try XCTUnwrap(NSBitmapImageRep(cgImage: customExport).colorAt(x: 240, y: 20)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(customPx.greenComponent, 0.7)
        XCTAssertLessThan(customPx.redComponent, 0.3)
    }

    func testBP0_4_DetectCanvasFillCachesPerSourceAndInvalidatesOnSourceChange() throws {
        // Large image with distinct 4 px blue perimeter and contrasting red interior to verify edge-only sampling.
        let width = 2560, height = 1440
        let blueBorder = NSColor(srgbRed: 0.15, green: 0.45, blue: 0.85, alpha: 1)
        let redInterior = NSColor(srgbRed: 0.90, green: 0.10, blue: 0.10, alpha: 1)
        let cg = try XCTUnwrap(Images.context(width, height))
        cg.setFillColor(blueBorder.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        cg.setFillColor(redInterior.cgColor)
        cg.fill(CGRect(x: 8, y: 8, width: width - 16, height: height - 16))
        let firstSource = try XCTUnwrap(cg.makeImage())

        let greenSource = try makeImage(width: 640, height: 360,
                                        color: NSColor(srgbRed: 0.12, green: 0.72, blue: 0.32, alpha: 1))
        let clearSource = try makeImage(width: 64, height: 64,
                                        color: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0))
        let tinySource = try makeImage(width: 4, height: 4,
                                       color: NSColor(srgbRed: 0.80, green: 0.50, blue: 0.20, alpha: 1))

        var project = Project(source: firstSource)
        XCTAssertFalse(project.canvasFillCache.isPopulated)

        let countBefore = Renderer.detectCanvasFillComputeCount
        let detected = Renderer.canvasFillColor(for: project, mode: .auto)
        XCTAssertEqual(Renderer.detectCanvasFillComputeCount, countBefore + 1, "First call computes edge fill once")
        XCTAssertTrue(project.canvasFillCache.isPopulated)
        XCTAssertEqual(detected.redComponent, 0.15, accuracy: 0.03)
        XCTAssertEqual(detected.greenComponent, 0.45, accuracy: 0.03)
        XCTAssertEqual(detected.blueComponent, 0.85, accuracy: 0.03)
        XCTAssertEqual(detected.alphaComponent, 1.0, accuracy: 0.01)

        // Repeated calls (and value copies of Project) must hit cache with zero recomputation.
        let copy = project
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<200 {
            let repeated = Renderer.canvasFillColor(for: copy, mode: .auto)
            XCTAssertEqual(repeated, detected)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(Renderer.detectCanvasFillComputeCount, countBefore + 1, "Repeated calls must hit cache")
        XCTAssertLessThan(elapsed, 0.1, "Cached canvas fill lookups must be O(1) and instantaneous")

        // Re-assigning the same CGImage instance preserves cache.
        project.source = firstSource
        XCTAssertTrue(project.canvasFillCache.isPopulated)
        _ = Renderer.canvasFillColor(for: project, mode: .auto)
        XCTAssertEqual(Renderer.detectCanvasFillComputeCount, countBefore + 1)

        // Replacing project.source automatically invalidates the cache and recomputes.
        project.source = greenSource
        XCTAssertFalse(project.canvasFillCache.isPopulated, "Changing project.source must invalidate cached fill")
        let updated = Renderer.canvasFillColor(for: project, mode: .auto)
        XCTAssertEqual(Renderer.detectCanvasFillComputeCount, countBefore + 2, "New source must recompute once")
        XCTAssertEqual(updated.greenComponent, 0.72, accuracy: 0.03)
        XCTAssertLessThan(updated.redComponent, 0.20)
        // Original value copy retains its own cached fill untouched.
        XCTAssertEqual(Renderer.canvasFillColor(for: copy, mode: .auto), detected)
        XCTAssertEqual(Renderer.detectCanvasFillComputeCount, countBefore + 2)

        // Verify transparent and tiny (< 2*ring) images also sample cleanly.
        project.source = clearSource
        XCTAssertEqual(Renderer.canvasFillColor(for: project, mode: .auto).alphaComponent, 0, accuracy: 0.01)

        project.source = tinySource
        let tinyDetected = Renderer.canvasFillColor(for: project, mode: .auto)
        XCTAssertEqual(tinyDetected.redComponent, 0.80, accuracy: 0.03)
        XCTAssertEqual(tinyDetected.greenComponent, 0.50, accuracy: 0.03)
        XCTAssertEqual(tinyDetected.blueComponent, 0.20, accuracy: 0.03)
    }

    func testBP1_1_To_BP1_5_PopoverColorsCloudSampleLockBadgeAndCropStyle() throws {
        _ = NSApplication.shared
        // B-P1-1: Popover & QuickBar color #323236 with #38383B border
        XCTAssertEqual(ShippedChrome.popover, ShippedChrome.color(0xFF323236))
        XCTAssertEqual(ShippedChrome.popoverBorder, ShippedChrome.color(0xFF38383B))
        XCTAssertEqual(ChromeColorPicker.parse("#F0A"), ChromeColorPicker.parse("#FF00AA"))
        XCTAssertEqual(ChromeColorPicker.parse("#8F00"), ChromeColorPicker.parse("#88FF0000"))

        let source = try makeImage()
        let lockedRotated = Mark(fields: ["type": "rectangle", "rect": [100, 80, 120, 80], "color": "#FF0000",
                                          "thickness": 2, "macLocked": true, "angle": 90.0])
        let window = AnnotationEditor.makeWindow()
        let editor = AnnotationEditor(project: Project(source: source, marks: [lockedRotated]), window: window, pin: { _ in }, report: { _ in })
        defer { withExtendedLifetime(editor) { window.close() } }
        let root = try XCTUnwrap(window.contentView)

        let quickBar = try XCTUnwrap(descendants(root, NSView.self).first { $0.accessibilityIdentifier() == "editor-selection-quick-bar" })
        XCTAssertEqual(quickBar.layer?.backgroundColor, ShippedChrome.popover.cgColor)
        XCTAssertEqual(quickBar.layer?.borderColor, ShippedChrome.popoverBorder.cgColor)

        // B-P1-2: Cloud line sample points upward in non-flipped NSView (top half has ink above baseline)
        let nonFlippedSample = NSImage(size: CGSize(width: 28, height: 14), flipped: false) { rect in
            EditorSamples.drawLineSample("cloud", in: rect, color: .white)
            return true
        }
        let tiff = try XCTUnwrap(nonFlippedSample.tiffRepresentation)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        // In NSBitmapImageRep (y=0 is top), upward bumps sit in rows 3..8 (upper half) rather than rows 9..13
        var upperInk = 0, lowerInk = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                if (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.2 {
                    if y < rep.pixelsHigh / 2 { upperInk += 1 } else { lowerInk += 1 }
                }
            }
        }
        XCTAssertGreaterThan(upperInk, 0, "Cloud sample in non-flipped context must have bumps arching into the upper half")

        // B-P1-3: Rotated locked mark moves lock badge to rotated top-right corner (90° CW -> bottom-right!)
        editor.canvas.select(IndexSet(integer: 0))
        let badgeCenter = editor.canvas.lockBadgeCenter()
        let local = lockedRotated.localBounds
        // Rotating top-right (local.maxX, local.minY) by +90° around center moves it to (center.x + h/2, center.y + w/2)
        XCTAssertEqual(badgeCenter.x, local.midX + local.height / 2, accuracy: 1.0)
        XCTAssertEqual(badgeCenter.y, local.midY + local.width / 2, accuracy: 1.0)

        // B-P1-5: Crop lit state is #1FFFFFFF wash + #0A84FF accent glyph, and Crop Row 2 starts with Apply crop
        editor.armTool(.crop)
        let cropBtn = try XCTUnwrap(descendants(root, ChromeButton.self).first { $0.accessibilityLabel() == "Crop and resize" })
        XCTAssertTrue(cropBtn.accentGlyphOnSelect)
        XCTAssertEqual(cropBtn.selectedFace, ShippedChrome.line)
        XCTAssertEqual(cropBtn.selectedInk, ShippedChrome.accent)
        let row2Stack = try XCTUnwrap(descendants(root, NSStackView.self).first { $0.accessibilityIdentifier() == "editor-properties-row" })
        let row2Buttons = row2Stack.arrangedSubviews.compactMap { ($0 as? ChromeButton)?.title }
        XCTAssertEqual(row2Buttons.first, "Apply crop", "Crop Row 2 must place Apply crop leftmost")
    }

    func testBP1_6_BackgroundComposerStandaloneHidesApplyButton() throws {
        _ = NSApplication.shared
        let standalone = BackgroundComposer(project: Project(source: try makeImage()), apply: nil, close: {})
        standalone.view.layoutSubtreeIfNeeded()
        let standaloneTitles = descendants(standalone.view, ChromeButton.self).map(\.title)
        XCTAssertFalse(standaloneTitles.contains("Apply"), "Standalone Background Composer must NOT show an Apply button")
        XCTAssertTrue(standaloneTitles.contains("Copy"))
        XCTAssertTrue(standaloneTitles.contains("Save as…"))

        let attached = BackgroundComposer(project: Project(source: try makeImage()), apply: { _ in }, close: {})
        attached.view.layoutSubtreeIfNeeded()
        let attachedTitles = descendants(attached.view, ChromeButton.self).map(\.title)
        XCTAssertTrue(attachedTitles.contains("Apply"), "Editor-attached Background Composer must keep Apply button")
    }

    // MARK: - SECTION C TESTS (C-P1-1..8, C-P2)

    func testCP1_1_AutoCloseSaveSavesScreenshotSilentlyAndJustClosesRecording() throws {
        _ = NSApplication.shared
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeImage()
        let qa = QuickAccess()
        defer { qa.shutDown() }

        // 1. Screenshot with promptOnSave == true and timeoutAction == .save -> MUST pass ask == false!
        var prefs = QuickAccessPreferences.standard
        prefs.promptOnSave = true
        prefs.timeoutAction = .save
        var saveCalls: [(ask: Bool, Void)] = []
        let destURL = dir.appendingPathComponent("silent.png")
        qa.show(src, preferences: prefs, present: false, restoreImage: nil,
                copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                saveFile: { _, ask in
                    saveCalls.append((ask, ()))
                    return destURL
                })
        let shotPanel = try XCTUnwrap(qa.panel)
        qa.triggerTimeout(for: shotPanel)
        XCTAssertEqual(saveCalls.count, 1)
        XCTAssertEqual(saveCalls.first?.ask, false, "Auto-close Save and close must NEVER prompt even when promptOnSave == true")
        XCTAssertNil(qa.panel)

        // 2. Recording card with timeoutAction == .save -> MUST NOT call media.save / media.saveURL, just closes!
        let mp4 = dir.appendingPathComponent("rec.mp4")
        try Data("fake".utf8).write(to: mp4)
        var recordingSaveCalled = 0
        qa.show(src, preferences: prefs, present: false, mediaURL: mp4, restoreImage: nil,
                copy: { _ in }, save: { _ in }, edit: { _ in }, pin: { _ in }, text: { _ in },
                media: QuickAccess.MediaActions(copy: { _ in },
                                                save: { _ in recordingSaveCalled += 1 },
                                                edit: nil,
                                                saveURL: { _ in recordingSaveCalled += 1; return mp4 }))
        let recPanel = try XCTUnwrap(qa.panel)
        qa.triggerTimeout(for: recPanel)
        XCTAssertEqual(recordingSaveCalled, 0, "Auto-close Save on a recording card must simply close without opening Save dialog")
        XCTAssertNil(qa.panel)
    }

    func testCP1_2_And_CP1_3_PinTrackpadScrollAccumulationAndNarrow80ptFitToWidth() throws {
        _ = NSApplication.shared
        let src = try makeImage(width: 240, height: 160)
        // C-P1-2: Trackpad accumulation threshold = 12 pt; direction flip resets; discrete wheel steps immediately
        let pin = PinSurface(size: CGSize(width: 240, height: 160), image: src, rounded: true)
        XCTAssertEqual(pin.consumeScrollStep(deltaY: 4, precise: true), 0)
        XCTAssertEqual(pin.consumeScrollStep(deltaY: 4, precise: true), 0)
        XCTAssertEqual(pin.consumeScrollStep(deltaY: 4, precise: true), 1, "Accumulated 12 pt triggers 1 zoom/opacity step")
        XCTAssertEqual(pin.consumeScrollStep(deltaY: 5, precise: true), 0)
        // Flipping direction resets prior +5 accumulation
        XCTAssertEqual(pin.consumeScrollStep(deltaY: -6, precise: true), 0)
        XCTAssertEqual(pin.consumeScrollStep(deltaY: -6, precise: true), -1)
        // Discrete mouse wheel steps immediately even for deltaY = 1
        XCTAssertEqual(pin.consumeScrollStep(deltaY: 1, precise: false), 1)
        XCTAssertEqual(pin.consumeScrollStep(deltaY: -1, precise: false), -1)

        // C-P1-3: Narrow 80 pt Pin FitToWidth drops Edit/Copy/Save and keeps Lock + Close inside bounds
        let narrow = PinSurface(size: CGSize(width: 80, height: 80), image: src, rounded: true)
        narrow.installToolbar()
        narrow.setHovered(true)
        narrow.layoutSubtreeIfNeeded()
        XCTAssertEqual(narrow.visibleChipKeys, ["Lock", "Close"], "80 pt pin drops Edit, Copy, Save from the left")
        XCTAssertTrue(narrow.toolbarButton(for: "Edit")?.isHidden == true)
        XCTAssertTrue(narrow.toolbarButton(for: "Copy")?.isHidden == true)
        XCTAssertTrue(narrow.toolbarButton(for: "Save")?.isHidden == true)
        XCTAssertFalse(narrow.toolbarButton(for: "Lock")?.isHidden ?? true)
        XCTAssertFalse(narrow.toolbarButton(for: "Close")?.isHidden ?? true)
        XCTAssertTrue(narrow.bounds.contains(narrow.toolbarFrame), "Toolbar must fit completely inside 80 pt pin bounds")
    }

    func testCP1_4_And_CP1_5_HistoryStillRestoreOnActivateAndSearchEscFocusesGrid() throws {
        _ = NSApplication.shared
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalStore(directory: dir)
        let img = try makeImage(width: 120, height: 80)
        try store.addToHistory("png", limit: 10) { try Images.png(img).write(to: $0) }
        try store.addToHistory("mp4", limit: 10) { try Data("mp4".utf8).write(to: $0) }

        var restored: [URL] = []
        var opened: [URL] = []
        let history = HistoryWindow(store: store, restore: { _, url in restored.append(url) }, open: { opened.append($0) })
        let win = try XCTUnwrap(history.window)
        defer { win.close() }
        let root = try XCTUnwrap(win.contentView)
        let grid = try XCTUnwrap(descendants(root, HistoryGrid.self).first)
        let search = try XCTUnwrap(descendants(root, NSSearchField.self).first)

        // Find still png and mp4 indices
        let items = store.load("history.json", fallback: [HistoryItem]())
        XCTAssertEqual(items.count, 2)
        for idx in 0..<2 {
            grid.selectionIndexPaths = [IndexPath(item: idx, section: 0)]
            grid.activate?()
        }
        XCTAssertEqual(restored.count, 1, "Still image activation must restore to Quick Access")
        XCTAssertEqual(restored.first?.pathExtension.lowercased(), "png")
        XCTAssertEqual(opened.count, 1, "Video item activation must still open normally")
        XCTAssertEqual(opened.first?.pathExtension.lowercased(), "mp4")

        // C-P1-5: Esc in search field clears text, then focuses grid — NEVER closes window
        win.makeKeyAndOrderFront(nil)
        search.stringValue = "query"
        XCTAssertTrue(history.handleSearchEscape())
        XCTAssertEqual(search.stringValue, "")
        XCTAssertTrue(win.isVisible, "First Esc in search field clears text and keeps History open")
        XCTAssertTrue(history.handleSearchEscape())
        XCTAssertTrue(win.isVisible, "Second Esc in empty search field focuses grid and NEVER closes History")
        XCTAssertTrue(win.firstResponder === grid, "Second Esc in empty search field moves focus to grid")

        // C-P2: Select all toggles to Clear selection
        history.toggleSelectMode()
        let selectAllBtn = try XCTUnwrap(descendants(root, ChromeButton.self).first { $0.title == "Select all" })
        selectAllBtn.performClick(nil)
        XCTAssertEqual(selectAllBtn.title, "Clear selection")
        selectAllBtn.performClick(nil)
        XCTAssertEqual(selectAllBtn.title, "Select all")
    }

    func testCP1_6_CP1_7_CP1_8_ControlBarTooltipsScrollingHintAndMediaTrimmerKeys() throws {
        _ = NSApplication.shared
        // C-P1-6: Control Bar Stop tooltips with & without hotkey + Saving… visible text & a11y label
        let noKeyPanel = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:05"),
                                                   pause: {}, restart: {}, stop: {}, discard: {}, stopHotkey: nil)
        defer { noKeyPanel.close() }
        let noKeyBar = try XCTUnwrap(noKeyPanel.contentView as? RecordingControlBarView)
        XCTAssertEqual(noKeyBar.actionableButtons[2].toolTip, "Stop and save (Esc)")

        let withKeyPanel = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:05"),
                                                     pause: {}, restart: {}, stop: {}, discard: {}, stopHotkey: "⌘⇧R")
        defer { withKeyPanel.close() }
        let withKeyBar = try XCTUnwrap(withKeyPanel.contentView as? RecordingControlBarView)
        XCTAssertEqual(withKeyBar.actionableButtons[2].toolTip, "Stop and save (Esc or ⌘⇧R)")
        RecordingPanel.showSaving(on: withKeyPanel)
        XCTAssertEqual(withKeyBar.savingStateText, "Saving…")
        XCTAssertEqual(withKeyBar.accessibilityLabel(), "Saving the recording")

        // C-P1-7: No trailing period on MoveCursorHere hint
        XCTAssertEqual(ScrollHintText.text(for: .moveCursorHere), "Move the pointer over the region to keep scrolling")

        // C-P1-8: Video Home/End seek to trimStart/trimEnd; GIF Esc closes window when not exporting
        let dir = try scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeImage(width: 320, height: 180)
        let demoURL = dir.appendingPathComponent("clip.mp4")

        let video = MediaEditor(url: demoURL, gif: false, proofImage: src, settingsStore: LocalStore(directory: dir), report: { _ in })
        defer { video.close() }
        // Set trimIn at 1.0s and trimOut at 3.0s via 'i' and 'o' shortcuts
        XCTAssertTrue(video.shortcut(try key(124, modifiers: .shift), gif: false)) // advance ~0.333s
        let trimStart = video.playheadSeconds
        XCTAssertTrue(video.shortcut(try key(34, chars: "i"), gif: false)) // set In
        XCTAssertTrue(video.shortcut(try key(124, modifiers: .shift), gif: false))
        XCTAssertTrue(video.shortcut(try key(124, modifiers: .shift), gif: false))
        let trimEnd = video.playheadSeconds
        XCTAssertTrue(video.shortcut(try key(31, chars: "o"), gif: false)) // set Out
        // Move playhead past trimEnd and verify Home/End land on trimStart / trimEnd (NOT 0 / duration)
        XCTAssertTrue(video.shortcut(try key(124, modifiers: .command), gif: false))
        XCTAssertTrue(video.shortcut(try key(115), gif: false)) // Home -> trimStart
        XCTAssertEqual(video.playheadSeconds, trimStart, accuracy: 0.01)
        XCTAssertTrue(video.shortcut(try key(119), gif: false)) // End -> trimEnd
        XCTAssertEqual(video.playheadSeconds, trimEnd, accuracy: 0.01)

        let gif = MediaEditor(url: demoURL, gif: true, proofImage: src, settingsStore: LocalStore(directory: dir), report: { _ in })
        let gifWin = try XCTUnwrap(gif.window)
        gifWin.orderFront(nil)
        XCTAssertTrue(gifWin.isVisible)
        XCTAssertTrue(gif.shortcut(try key(53), gif: true)) // Esc closes GIF editor when not exporting
        XCTAssertFalse(gifWin.isVisible)

        // C-P2: QuickAccess stackCapacity clamps to both 5 and visible height fit
        XCTAssertEqual(QuickAccess.stackCapacity(visibleHeight: 1200, cardHeight: 178), 5)
        XCTAssertEqual(QuickAccess.stackCapacity(visibleHeight: 500, cardHeight: 178), 2)
        XCTAssertEqual(QuickAccess.stackCapacity(visibleHeight: 200, cardHeight: 178), 1)
    }

    // MARK: - Wave D Retina 2x Visual Proof Renderer

    func testWriteWaveDVisualProofsWhenRequested() throws {
        guard let outputPath = ProcessInfo.processInfo.environment["WINSHOT_WRITE_WAVED_PROOF"], !outputPath.isEmpty else {
            return
        }
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let fixture = try makeRichFixture(width: 720, height: 440)

        // 1. Editor-Row2NoOverlap.png: Row 2 sits ABOVE canvas scroller with zero overlap,
        //    #323236 quickbar, white/blue Lock badge, right-side-up Cloud sample, Canvas: Auto chip!
        let marks: [Mark] = [
            // Cloud-styled rectangle selected (shows QuickBar with #323236 bg & right-side-up Cloud icon)
            Mark(fields: ["type": "rectangle", "lineStyle": "cloud", "rect": [55, 160, 260, 120],
                          "color": "#FF3B30", "thickness": 3]),
            // Locked rotated rectangle (shows white/blue Lock badge)
            Mark(fields: ["type": "rectangle", "rect": [410, 160, 220, 110],
                          "color": "#0A84FF", "thickness": 3, "macLocked": true, "angle": 12.0]),
            // Mark extending slightly past right edge to surface "Canvas: Auto" chip
            Mark(fields: ["type": "ellipse", "rect": [650, 320, 110, 80], "color": "#34C759", "thickness": 3])
        ]
        let win1 = AnnotationEditor.makeWindow()
        let ed1 = AnnotationEditor(project: Project(source: fixture, marks: marks), window: win1, pin: { _ in }, report: { _ in })
        defer { withExtendedLifetime(ed1) { win1.close() } }
        ed1.canvas.select(IndexSet(integer: 0))
        win1.contentView?.layoutSubtreeIfNeeded()
        if let root1 = win1.contentView?.superview ?? win1.contentView {
            root1.layoutSubtreeIfNeeded()
            try VisualProof.bitmap(root1, scale: 2)
                .write(to: folder.appendingPathComponent("Editor-Row2NoOverlap.png"), options: .atomic)
        }

        // 1b. Editor-LockedBadge.png: shows the 20 px white disc + #0A84FF ring & blue lock glyph rotating with the mark!
        ed1.canvas.select(IndexSet(integer: 1))
        if let root1 = win1.contentView?.superview ?? win1.contentView {
            root1.layoutSubtreeIfNeeded()
            try VisualProof.bitmap(root1, scale: 2)
                .write(to: folder.appendingPathComponent("Editor-LockedBadge.png"), options: .atomic)
        }

        // 2. Editor-CropWithImageStrip.png: Crop keeps Image strip + ToolSlotDivider visible,
        //    #1FFFFFFF Crop lit state, exact Crop Row 2 order (Apply crop, Don't crop, Ratio, ...)!
        let win2 = AnnotationEditor.makeWindow()
        let ed2 = AnnotationEditor(project: Project(source: fixture, marks: [marks[1]]), window: win2, pin: { _ in }, report: { _ in })
        defer { withExtendedLifetime(ed2) { win2.close() } }
        ed2.armTool(.crop)
        let cropStart = ed2.canvas.displayRect(CGRect(x: 60, y: 50, width: 1, height: 1)).origin
        let cropEnd = ed2.canvas.displayRect(CGRect(x: 640, y: 380, width: 1, height: 1)).origin
        ed2.canvas.mouseDown(with: try mouse(.leftMouseDown, in: ed2.canvas, at: cropStart))
        ed2.canvas.mouseDragged(with: try mouse(.leftMouseDragged, in: ed2.canvas, at: cropEnd))
        ed2.canvas.mouseUp(with: try mouse(.leftMouseUp, in: ed2.canvas, at: cropEnd))
        ed2.canvas.fitZoom()
        if let root2 = win2.contentView?.superview ?? win2.contentView {
            root2.layoutSubtreeIfNeeded()
            try VisualProof.bitmap(root2, scale: 2)
                .write(to: folder.appendingPathComponent("Editor-CropWithImageStrip.png"), options: .atomic)
        }

        // 3. Pin-Narrow80pt-FitToWidth.png: 80 pt wide pin keeping Lock & Close cleanly inside window!
        let pin = PinSurface(size: CGSize(width: 80, height: 120), image: fixture, rounded: true)
        pin.installToolbar()
        pin.setHovered(true)
        pin.layoutSubtreeIfNeeded()
        try VisualProof.bitmap(pin, scale: 2)
            .write(to: folder.appendingPathComponent("Pin-Narrow80pt-FitToWidth.png"), options: .atomic)

        // 4. BackgroundComposer-Standalone.png: Copy + Save as… without extra Apply button!
        let composer = BackgroundComposer(project: Project(source: fixture), apply: nil, close: {})
        let compView = composer.view
        compView.setFrameSize(composer.preferredContentSize)
        compView.layoutSubtreeIfNeeded()
        try VisualProof.bitmap(compView, scale: 2)
            .write(to: folder.appendingPathComponent("BackgroundComposer-Standalone.png"), options: .atomic)
    }
}
