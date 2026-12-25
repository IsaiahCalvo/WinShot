import AppKit
import XCTest
@testable import WinShotX

@MainActor
final class WaveBEditorComposerTests: XCTestCase {
    private var editors: [AnnotationEditor] = []
    private let suite = "WaveBEditorComposerTests"

    override func tearDown() async throws {
        await MainActor.run {
            editors.forEach { $0.shortcutWindow?.close(); $0.close() }
            editors.removeAll()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            Toast.dismiss()
        }
    }

    // MARK: - P0: ToolSlotDivider, 5 Centered Chips, Last-Used Memory, Sub-Tools, Tooltips, Shortcuts

    func testToolSlotDividerAndCenteredFiveGroupChipsNeverShift() throws {
        let editor = try makeEditor()
        let root = try XCTUnwrap(editor.window?.contentView)
        root.layoutSubtreeIfNeeded()

        let cluster = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-tool-cluster" } as? NSStackView)
        let chips = cluster.arrangedSubviews.compactMap { $0 as? ChromeButton }
        XCTAssertEqual(chips.map(\.title), ["Draw", "Shapes", "Text", "Effects", "Image"])
        XCTAssertEqual(chips.compactMap(\.toolTip), ["Draw", "Shapes", "Text", "Effects", "Image"])

        // 36×36, corner radius 6, transparent background + #0A84FF accent glyph when lit
        for chip in chips {
            XCTAssertEqual(chip.frame.size, CGSize(width: 36, height: 36))
            XCTAssertEqual(chip.radius, 6)
            XCTAssertTrue(chip.accentGlyphOnSelect)
            XCTAssertEqual(chip.selectedFace, .clear)
            XCTAssertEqual(chip.selectedEdge, .clear)
            XCTAssertEqual(chip.selectedInk, ShippedChrome.accent)
        }

        // ToolSlotDivider is 1×22, margin 4 left / 6 right from chips to group tools
        let slotDivider = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-tool-slot-divider" })
        let groupStrip = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-group-tools" } as? NSStackView)
        XCTAssertEqual(slotDivider.frame.width, 1, accuracy: 0.5)
        XCTAssertEqual(slotDivider.frame.height, 22, accuracy: 0.5)
        XCTAssertFalse(slotDivider.isHidden) // visible when Select modes are expanded

        let clusterFrame = cluster.convert(cluster.bounds, to: root)
        let dividerFrame = slotDivider.convert(slotDivider.bounds, to: root)
        let stripFrame = groupStrip.convert(groupStrip.bounds, to: root)
        XCTAssertEqual(dividerFrame.minX - clusterFrame.maxX, 7, accuracy: 0.5)
        XCTAssertEqual(stripFrame.minX - dividerFrame.maxX, 9, accuracy: 0.5)
        let leftDivider = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-pan-select-divider" })
        let leftDividerFrame = leftDivider.convert(leftDivider.bounds, to: root)
        XCTAssertEqual(clusterFrame.minX - leftDividerFrame.maxX, 12, accuracy: 0.5)
        let selectBtn = try XCTUnwrap(button("Select", in: root))
        let selectFrame = selectBtn.convert(selectBtn.bounds, to: root)
        XCTAssertEqual(leftDividerFrame.minX - selectFrame.maxX, 10, accuracy: 0.5)

        // Switching across every group NEVER shifts the 5 centered group chips
        let baselineMidX = clusterFrame.midX
        XCTAssertEqual(baselineMidX, root.bounds.midX, accuracy: 0.5)
        for index in 0..<5 {
            chips[index].performClick(nil)
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(cluster.convert(cluster.bounds, to: root).midX, baselineMidX, accuracy: 0.5, "group \(index)")
            XCTAssertFalse(slotDivider.isHidden, "ToolSlotDivider visible for group \(index)")
        }

        // Pan hides ToolSlotDivider when no mark is selected
        editor.armTool(.pan)
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(slotDivider.isHidden)
        XCTAssertEqual(cluster.convert(cluster.bounds, to: root).midX, baselineMidX, accuracy: 0.5)
    }

    func testGroupChipClickArmsLastUsedToolNeverCollapsesAndImageClearsOnPanSelect() throws {
        let editor = try makeEditor()
        let root = try XCTUnwrap(editor.window?.contentView)
        let drawChip = try XCTUnwrap(button("Draw", in: root))
        let shapesChip = try XCTUnwrap(button("Shapes", in: root))
        let effectsChip = try XCTUnwrap(button("Effects", in: root))
        let imageChip = try XCTUnwrap(button("Image", in: root))

        // Click Draw -> arms Pen (default lastDrawTool)
        drawChip.performClick(nil)
        XCTAssertEqual(editor.canvas.currentTool, .pen)
        XCTAssertTrue(drawChip.selected)

        // Switch to Highlighter -> remembered as lastDrawTool
        editor.armTool(.highlighter)
        XCTAssertEqual(editor.lastDrawTool, .highlighter)

        // Clicking already-lit Draw chip does NOTHING (never collapses!)
        drawChip.performClick(nil)
        XCTAssertEqual(editor.canvas.currentTool, .highlighter)
        XCTAssertTrue(drawChip.selected)

        // Switch to Shapes -> arms Rectangle; switch to Arrow -> remembered
        shapesChip.performClick(nil)
        XCTAssertEqual(editor.canvas.currentTool, .rectangle)
        editor.armTool(.arrow)
        XCTAssertEqual(editor.lastShapeTool, .arrow)

        // Click Draw again -> restores last-used Highlighter!
        drawChip.performClick(nil)
        XCTAssertEqual(editor.canvas.currentTool, .highlighter)

        // Click Shapes again -> restores last-used Arrow!
        shapesChip.performClick(nil)
        XCTAssertEqual(editor.canvas.currentTool, .arrow)

        // Click Effects -> arms Redact
        effectsChip.performClick(nil)
        XCTAssertEqual(editor.canvas.currentTool, .redact)

        // Click Image -> arms Select and opens Image group
        imageChip.performClick(nil)
        XCTAssertEqual(editor.canvas.currentTool, .select)
        XCTAssertTrue(editor.imageGroupOpen)
        XCTAssertTrue(imageChip.selected)

        // Arming Pan or Select clears imageGroupOpen
        editor.armTool(.pan)
        XCTAssertFalse(editor.imageGroupOpen)
        XCTAssertFalse(imageChip.selected)

        imageChip.performClick(nil)
        XCTAssertTrue(editor.imageGroupOpen)
        editor.armTool(.select)
        XCTAssertFalse(editor.imageGroupOpen)
        XCTAssertFalse(imageChip.selected)
    }

    func testExactSubToolsPerGroupAndConditionalExportGif() throws {
        let editor = try makeEditor()
        let root = try XCTUnwrap(editor.window?.contentView)
        let groupStrip = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-group-tools" } as? NSStackView)

        // Select modes: Box select, Lasso select, Text select
        XCTAssertEqual(groupStrip.arrangedSubviews.compactMap { ($0 as? ChromeButton)?.toolTip },
                       ["Box select", "Lasso select", "Text select"])

        // Draw: 3 tools ONLY (Pen, Highlighter, Eraser — NO PartialEraser!)
        editor.clickGroupChip(0)
        let drawButtons = groupStrip.arrangedSubviews.compactMap { $0 as? ChromeButton }
        XCTAssertEqual(drawButtons.map(\.title), ["Pen", "Highlighter", "Eraser"])
        XCTAssertNil(drawButtons.first { $0.title.contains("Partial") })

        // Clicking Eraser shows Partial / Whole segmented toggle in Row 2 (24 px high, #0A84FF accent on active)
        drawButtons[2].performClick(nil)
        let partialSeg = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-eraser-partial" } as? ChromeButton)
        let wholeSeg = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-eraser-whole" } as? ChromeButton)
        XCTAssertEqual(partialSeg.frame.height, 24)
        XCTAssertEqual(wholeSeg.frame.height, 24)
        XCTAssertEqual(wholeSeg.ink, ShippedChrome.accent)
        partialSeg.performClick(nil)
        let partialSegActive = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-eraser-partial" } as? ChromeButton)
        XCTAssertEqual(partialSegActive.ink, ShippedChrome.accent)
        XCTAssertEqual(editor.canvas.currentTool, .partialEraser)

        // Shapes: exact Windows order including Counter & Cloud
        editor.clickGroupChip(1)
        let shapeButtons = groupStrip.arrangedSubviews.compactMap { $0 as? ChromeButton }
        XCTAssertEqual(shapeButtons.compactMap(\.toolTip),
                       ["Rectangle", "Ellipse", "Polygon", "Cloud", "Polyline", "Line", "Arrow", "Counter"])

        // Text: Text, Callout
        editor.clickGroupChip(2)
        XCTAssertEqual(groupStrip.arrangedSubviews.compactMap { ($0 as? ChromeButton)?.toolTip }, ["Text", "Callout"])

        // Effects: 3 tools ONLY (Redact, Spotlight, Magnify — NO Counter!)
        editor.clickGroupChip(3)
        let effectsButtons = groupStrip.arrangedSubviews.compactMap { $0 as? ChromeButton }
        XCTAssertEqual(effectsButtons.compactMap(\.toolTip), ["Redact (X)", "Spotlight", "Magnify (Shift+M)"])
        XCTAssertFalse(effectsButtons.contains { $0.title == "Counter" })

        // Image: Export GIF HIDDEN until at least one added image exists
        editor.clickGroupChip(4)
        let imageTipsBefore = groupStrip.arrangedSubviews.compactMap { ($0 as? ChromeButton)?.toolTip }
        XCTAssertEqual(imageTipsBefore, ["Add screenshot or image… (I)", "Add capture…", "Add background (B)", "Extract text"])
        XCTAssertFalse(imageTipsBefore.contains { $0.contains("GIF") })

        editor.canvas.addImage(try makeImage(width: 60, height: 40))
        // Image chip is already open; adding an image refreshes the Image strip with Export GIF.
        let imageTipsAfter = groupStrip.arrangedSubviews.compactMap { ($0 as? ChromeButton)?.toolTip }
        XCTAssertEqual(imageTipsAfter, ["Add screenshot or image… (I)", "Add capture…", "Add background (B)", "Extract text", "Export before/after GIF…"])
    }

    func testExactShortcutsXBIAndTooltips() throws {
        let editor = try makeEditor()
        let root = try XCTUnwrap(editor.window?.contentView)
        XCTAssertEqual(EditorTool.redact.key, "x")
        XCTAssertEqual(EditorTool.crop.key, "C")
        XCTAssertEqual(EditorTool.magnifier.key, "M")
        XCTAssertEqual(EditorTool.step.key, "c")

        var openedBg = 0
        var openedImg = 0
        editor.canvas.openBackground = { openedBg += 1 }
        editor.canvas.openAddImage = { openedImg += 1 }

        editor.canvas.keyDown(with: try keyEvent("x", code: 7))
        XCTAssertEqual(editor.canvas.currentTool, .redact)

        editor.canvas.keyDown(with: try keyEvent("b", code: 11))
        XCTAssertEqual(openedBg, 1)

        editor.canvas.keyDown(with: try keyEvent("i", code: 34))
        XCTAssertEqual(openedImg, 1)

        XCTAssertEqual(button("Crop", in: root)?.toolTip, "Crop")
        XCTAssertEqual(button("Rotate 90° clockwise", in: root)?.toolTip, "Rotate 90° clockwise")
    }

    // MARK: - P1: Row 2 (34 px flat band), Color Picker, Crop Row, Quick Bar, Footer & Zoom Rail

    func testRow2Flat34pxBandQuickDotsColorPickerAndCropTools() throws {
        let editor = try makeEditor()
        let root = try XCTUnwrap(editor.window?.contentView)
        let strip = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-properties" })
        XCTAssertEqual(strip.frame.height, 34, accuracy: 0.5)
        XCTAssertEqual(strip.layer?.masksToBounds, true)

        // Pen -> 3 quick dots (#FF0000, #0000FF, #000000) + rainbow custom dot (NOT 8 swatches!)
        editor.armTool(.pen)
        let penSwatches = views(strip).compactMap { $0 as? ChromeSwatch }
        XCTAssertEqual(penSwatches.map(\.title), ["Red", "Blue", "Black", "Custom color"])
        XCTAssertEqual(penSwatches.count, 4)

        // Rectangle -> 24 px Color Well opening 260 px Color Picker with Fill/Border tabs, SV box, Hue bar, Opacity
        editor.armTool(.rectangle)
        let well = try XCTUnwrap(views(strip).first { $0.accessibilityIdentifier() == "editor-color-well" } as? ChromeSwatch)
        XCTAssertEqual(well.frame.size, CGSize(width: 24, height: 24))
        let picker = ChromeColorPicker(color: .red, fillColor: .clear, showFillBorderTabs: true,
                                       preferences: try XCTUnwrap(UserDefaults(suiteName: suite)), apply: { _ in })
        let pickerView = try XCTUnwrap(picker.contentViewController?.view)
        XCTAssertTrue(views(pickerView).contains { ($0 as? ChromeButton)?.title == "Fill" })
        XCTAssertTrue(views(pickerView).contains { ($0 as? ChromeButton)?.title == "Border" })
        XCTAssertTrue(views(pickerView).contains { $0 is ColorPickerSVView })
        XCTAssertTrue(views(pickerView).contains { $0 is ColorPickerHueView })
        XCTAssertTrue(views(pickerView).contains { $0.accessibilityLabel() == "Picker opacity" })
        XCTAssertFalse(views(pickerView).contains { ($0 as? ChromeButton)?.title == "Use color" })
        XCTAssertEqual(picker.contentViewController?.preferredContentSize.width, 284) // 260 + 24 padding

        // Crop Row 2 -> Ratio (Free..9:16), Rotate CCW, Flip H, Flip V, Image size, Snap, Apply crop, Don't crop
        editor.armTool(.crop)
        for label in ["Rotate counter-clockwise", "Flip horizontal", "Flip vertical", "Image size", "Snap to edges", "Apply crop", "Don't crop"] {
            XCTAssertNotNil(button(label, in: strip), "Missing crop control: \(label)")
        }
    }

    func testSelectionQuickBar36pxNoLockShowsAcrossToolsAndFooterZoomRail() throws {
        let editor = try makeEditor(marks: [
            Mark(fields: ["type": "rectangle", "rect": [60, 50, 140, 80], "color": "#FF0000", "thickness": 3])
        ])
        let root = try XCTUnwrap(editor.window?.contentView)
        let bar = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-selection-quick-bar" })
        XCTAssertEqual(bar.frame.height, 36, accuracy: 0.5)

        // NO Lock button in Selection Quick Bar!
        XCTAssertNil(views(bar).compactMap { $0 as? ChromeButton }.first { $0.title.contains("Lock") })

        // Shows whenever a mark is selected even if currentTool != .select!
        editor.armTool(.rectangle)
        editor.canvas.select(IndexSet(integer: 0))
        XCTAssertFalse(bar.isHidden)

        // Locked mark shows ONLY Duplicate and More
        editor.canvas.toggleLock()
        let visibleButtons = views(bar).compactMap { $0 as? ChromeButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertEqual(visibleButtons.map(\.title), ["Duplicate", "More"])

        // Footer: Drag & Drop + Canvas size + tooltips
        XCTAssertNotNil(button("Drag & Drop", in: root))
        XCTAssertEqual(button("Save as", in: root)?.toolTip, "Save as… (⌘⇧S)")
        XCTAssertEqual(button("Copy", in: root)?.toolTip, "Copy to clipboard (⌘C)")
        XCTAssertEqual(button("Fit and center", in: root)?.toolTip, "Fit & center (⌘0)")
        XCTAssertEqual(button("Done", in: root)?.toolTip, "Copy and close")
        XCTAssertNotNil(views(root).first { $0.accessibilityLabel() == "Canvas size in pixels" })

        // Zoom Rail: FitMenuBtn (36×28, dynamic tooltip) + no favorites dock
        let fitBtn = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "editor-fit-menu-btn" } as? ChromeButton)
        XCTAssertEqual(fitBtn.frame.size, CGSize(width: 36, height: 28))
        XCTAssertEqual(fitBtn.toolTip, "Page fit: Fit page")
        editor.canvas.fitZoom(axis: 1)
        XCTAssertEqual(fitBtn.toolTip, "Page fit: Fit width")
        XCTAssertNil(views(root).first { $0.accessibilityIdentifier() == "editor-favorites-dock" })
    }

    // MARK: - P2: Background Composer Parity

    func testBackgroundComposerExactParity20Gradients3BlurredTransparentAndSliderGlide() throws {
        XCTAssertEqual(BackgroundComposer.gradientSpecs.count, 20)
        XCTAssertTrue(BackgroundComposer.gradientSpecs.contains { $0.name == "Mesh" && $0.mesh != nil })
        XCTAssertTrue(BackgroundComposer.gradientSpecs.contains { $0.name == "Nebula" && $0.mesh != nil })

        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        var appliedProject: Project?
        let composer = BackgroundComposer(project: Project(source: try makeImage(width: 240, height: 140)),
                                          preferences: prefs,
                                          report: { XCTFail("\($0)") },
                                          apply: { appliedProject = $0 },
                                          close: {})
        let root = composer.view
        XCTAssertEqual(composer.preferredContentSize, CGSize(width: 1060, height: 680))

        // 280 px left panel with internal commit bar
        let sidebar = try XCTUnwrap(root.subviews.first { $0.accessibilityIdentifier() == "background-composer-sidebar" })
        XCTAssertEqual(sidebar.frame.width, 280, accuracy: 0.5)
        let commitBar = try XCTUnwrap(sidebar.subviews.first { $0.accessibilityIdentifier() == "background-composer-commit-bar" })
        XCTAssertEqual(commitBar.superview, sidebar)

        // Exact defaults & ranges
        XCTAssertEqual(composer.padding.doubleValue, 64, accuracy: 0.1)
        XCTAssertEqual(composer.padding.minValue, 0); XCTAssertEqual(composer.padding.maxValue, 200)
        XCTAssertEqual(composer.frameWidth.doubleValue, 0, accuracy: 0.1)
        XCTAssertEqual(composer.frameWidth.minValue, 0); XCTAssertEqual(composer.frameWidth.maxValue, 64)
        XCTAssertEqual(composer.radius.doubleValue, 12, accuracy: 0.1)
        XCTAssertEqual(composer.radius.minValue, 0); XCTAssertEqual(composer.radius.maxValue, 32)
        XCTAssertEqual(composer.softness.doubleValue, 32, accuracy: 0.1)
        XCTAssertEqual(composer.softness.minValue, 4); XCTAssertEqual(composer.softness.maxValue, 100)
        XCTAssertEqual(composer.intensity.doubleValue, 0.55, accuracy: 0.01)
        XCTAssertEqual(composer.intensity.minValue, 0.2, accuracy: 0.001); XCTAssertEqual(composer.intensity.maxValue, 0.8, accuracy: 0.001)

        // All 3 Blurred variants present
        let allButtons = views(root).compactMap { $0 as? ChromeButton }
        for blurred in ["Blurred", "Blurred · light", "Blurred · dark"] {
            XCTAssertTrue(allButtons.contains { $0.title == blurred }, "Missing blurred variant: \(blurred)")
        }

        // No non-Windows Start/End color buttons
        XCTAssertFalse(allButtons.contains { $0.title == "Start color…" || $0.title == "End color…" })

        // Alignment 3×3 dot grid is ALWAYS enabled even in Auto ratio
        let alignGrid = try XCTUnwrap(views(root).first { $0.accessibilityIdentifier() == "background-alignment-grid" })
        let alignButtons = views(alignGrid).compactMap { $0 as? ChromeButton }
        XCTAssertEqual(alignButtons.count, 9)
        XCTAssertTrue(alignButtons.allSatisfy(\.isEnabled))

        // Transparent checkerboard exports real alpha = 0 in the padding
        let transparentBtn = try XCTUnwrap(allButtons.first { $0.title == "Transparent" })
        transparentBtn.performClick(nil)
        try XCTUnwrap(allButtons.first { $0.title == "Apply" }).performClick(nil)
        let exported = try Renderer.flattened(try XCTUnwrap(appliedProject))
        let corner = try XCTUnwrap(NSBitmapImageRep(cgImage: exported).colorAt(x: 2, y: 2))
        XCTAssertEqual(corner.alphaComponent, 0, accuracy: 0.01)

        // Preset state application glides sliders cleanly (instant when WinShotMotion.enabled == false)
        composer.applyPresetState(["padding": 120, "frameWidth": 16, "radius": 24, "shadowBlur": 60.0, "shadowOpacity": 0.7, "macBackgroundChoice": "Nebula"])
        XCTAssertEqual(composer.padding.doubleValue, 120, accuracy: 0.5)
        XCTAssertEqual(composer.frameWidth.doubleValue, 16, accuracy: 0.5)
        XCTAssertEqual(composer.radius.doubleValue, 24, accuracy: 0.5)
        XCTAssertEqual(composer.softness.doubleValue, 60, accuracy: 0.5)
        XCTAssertEqual(composer.intensity.doubleValue, 0.7, accuracy: 0.01)
    }

    // MARK: - Optional 2× Retina Visual Proof Renderer (runs only when WINSHOT_RENDER_WAVEB_PROOF=1)

    func testRenderWaveBVisualProofPNGsWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["WINSHOT_RENDER_WAVEB_PROOF"] == "1" else { return }
        let outDir = URL(fileURLWithPath: "/Users/isaiahcalvo/winshot-evals/mbp-waveB-proof", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let source = try makeRichFixture(width: 680, height: 380)
        func save2x(_ view: NSView, _ name: String) throws {
            view.layoutSubtreeIfNeeded()
            let bounds = view.bounds
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int((bounds.width * 2).rounded()),
                pixelsHigh: Int((bounds.height * 2).rounded()),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = bounds.size
            view.cacheDisplay(in: bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: outDir.appendingPathComponent(name), options: .atomic)
        }

        let editor = try makeEditor(source: source, marks: [
            Mark(fields: ["type": "rectangle", "rect": [120, 90, 220, 120], "color": "#FF0000", "thickness": 3]),
            Mark(fields: ["type": "arrow", "points": [[370, 120], [520, 190]], "color": "#0000FF", "thickness": 4])
        ])
        let root = try XCTUnwrap(editor.window?.contentView)

        // 1. Editor-DrawGroup.png
        editor.clickGroupChip(0)
        try save2x(root, "Editor-DrawGroup.png")

        // 2. Editor-EraserRow2.png
        editor.armTool(.eraser)
        try save2x(root, "Editor-EraserRow2.png")

        // 3. Editor-EffectsGroup.png
        editor.clickGroupChip(3)
        try save2x(root, "Editor-EffectsGroup.png")

        // 4. Editor-ImageGroup.png (without added image -> no ExportGif)
        editor.clickGroupChip(4)
        try save2x(root, "Editor-ImageGroup.png")

        // 5. Editor-ImageGroup-WithAdded.png (with added image -> shows ExportGif)
        editor.canvas.addImage(try makeImage(width: 140, height: 90), origin: CGPoint(x: 420, y: 200))
        editor.clickGroupChip(4)
        try save2x(root, "Editor-ImageGroup-WithAdded.png")

        // 6. Editor-SelectionQuickBar.png
        editor.armTool(.select)
        editor.canvas.select(IndexSet(integer: 0))
        try save2x(root, "Editor-SelectionQuickBar.png")

        // 7. Editor-CropGuides.png
        editor.armTool(.crop)
        let a = editor.canvas.displayRect(CGRect(x: 90, y: 55, width: 0, height: 0)).origin
        let b = editor.canvas.displayRect(CGRect(x: 540, y: 310, width: 0, height: 0)).origin
        if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: editor.canvas.convert(a, to: nil), modifierFlags: [], timestamp: 0, windowNumber: editor.window?.windowNumber ?? 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
           let drag = NSEvent.mouseEvent(with: .leftMouseDragged, location: editor.canvas.convert(b, to: nil), modifierFlags: [], timestamp: 0, windowNumber: editor.window?.windowNumber ?? 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
           let up = NSEvent.mouseEvent(with: .leftMouseUp, location: editor.canvas.convert(b, to: nil), modifierFlags: [], timestamp: 0, windowNumber: editor.window?.windowNumber ?? 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) {
            editor.canvas.mouseDown(with: down)
            editor.canvas.mouseDragged(with: drag)
            editor.canvas.mouseUp(with: up)
        }
        try save2x(root, "Editor-CropGuides.png")

        // 8. Editor-ColorPicker.png (260 px Windows Color Picker with SV box, hue bar, opacity, presets)
        let picker = ChromeColorPicker(color: ShippedChrome.color(0xFFFF3B30), fillColor: ShippedChrome.color(0x400A84FF),
                                       showFillBorderTabs: true,
                                       preferences: try XCTUnwrap(UserDefaults(suiteName: suite)), apply: { _ in })
        picker.setMode(spectrum: true)
        let pickerGrid = ChromeColorPicker(color: ShippedChrome.color(0xFFFF3B30), fillColor: ShippedChrome.color(0x400A84FF),
                                           showFillBorderTabs: true,
                                           preferences: try XCTUnwrap(UserDefaults(suiteName: suite)), apply: { _ in })
        let specView = try XCTUnwrap(picker.contentViewController?.view)
        let gridView = try XCTUnwrap(pickerGrid.contentViewController?.view)
        specView.frame.size = picker.contentViewController?.preferredContentSize ?? CGSize(width: 284, height: 380)
        gridView.frame.size = pickerGrid.contentViewController?.preferredContentSize ?? CGSize(width: 284, height: 320)
        let stage = ShippedChrome.surface(ShippedChrome.canvas)
        stage.frame = CGRect(x: 0, y: 0, width: gridView.frame.width + specView.frame.width + 48,
                             height: max(gridView.frame.height, specView.frame.height) + 32)
        gridView.frame.origin = CGPoint(x: 16, y: stage.frame.height - gridView.frame.height - 16)
        specView.frame.origin = CGPoint(x: gridView.frame.maxX + 16, y: stage.frame.height - specView.frame.height - 16)
        stage.addSubview(gridView)
        stage.addSubview(specView)
        try save2x(stage, "Editor-ColorPicker.png")

        // 9. BackgroundComposer.png
        let composer = BackgroundComposer(project: Project(source: source),
                                          preferences: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                          apply: { _ in }, close: {})
        let compView = composer.view
        compView.setFrameSize(composer.preferredContentSize)
        try save2x(compView, "BackgroundComposer.png")
    }

    // MARK: - Helpers

    private func makeImage(width: Int = 240, height: Int = 160) throws -> CGImage {
        let ctx = try XCTUnwrap(Images.context(width, height))
        ctx.setFillColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func makeRichFixture(width: Int, height: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(Images.context(width, height))
        ctx.setFillColor(red: 0.96, green: 0.97, blue: 0.98, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0.14, green: 0.24, blue: 0.44, alpha: 1)
        ctx.fill(CGRect(x: 0, y: height - 54, width: width, height: 54))
        ctx.setFillColor(red: 0.88, green: 0.91, blue: 0.96, alpha: 1)
        ctx.fill(CGRect(x: 28, y: 36, width: 260, height: 240))
        ctx.setFillColor(red: 0.91, green: 0.95, blue: 0.92, alpha: 1)
        ctx.fill(CGRect(x: 320, y: 36, width: 332, height: 240))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func makeEditor(source: CGImage? = nil, marks: [Mark] = []) throws -> AnnotationEditor {
        _ = NSApplication.shared
        let window = AnnotationEditor.makeWindow(prepared: true)
        let editor = AnnotationEditor(project: Project(source: try source ?? makeImage(), marks: marks),
                                      window: window, zoomMode: .fit,
                                      preferences: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                      clipboard: NSPasteboard(name: .init(suite)),
                                      pin: { _ in }, report: { XCTFail("\($0)") })
        editors.append(editor)
        return editor
    }

    private func views(_ view: NSView) -> [NSView] {
        var result = [view]
        if let scroll = view as? NSScrollView, let doc = scroll.documentView {
            result += views(doc)
        }
        for sub in view.subviews {
            result += views(sub)
        }
        return result
    }

    private func button(_ label: String, in root: NSView) -> ChromeButton? {
        views(root).compactMap { $0 as? ChromeButton }
            .first { $0.title == label || $0.accessibilityLabel() == label }
    }

    private func keyEvent(_ chars: String, code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: chars,
                                       charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
    }
}
