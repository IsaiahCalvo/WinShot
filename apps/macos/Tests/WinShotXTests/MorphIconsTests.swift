import AppKit
import WinShotCoreBridge
import XCTest
@testable import WinShotX

@MainActor
final class MorphIconsTests: XCTestCase {
    private var savedMorphEnabled = true
    private var savedMotionPolicy: (() -> Bool)?

    override func setUp() {
        super.setUp()
        savedMorphEnabled = MorphIconSettings.enabled
        savedMotionPolicy = WinShotMotion.policy
        MorphIconSettings.enabled = true
    }

    override func tearDown() {
        MorphIconSettings.enabled = savedMorphEnabled
        WinShotMotion.policy = savedMotionPolicy
        super.tearDown()
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func fixtureImage(width: Int = 120, height: Int = 80) throws -> CGImage {
        let context = try XCTUnwrap(Images.context(width, height))
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    func testAllStatefulShippedGlyphsExposeValidSVGPathsAndImages() throws {
        let requiredGlyphs = [
            "Copy", "Check", "Lock", "Unlock", "Play", "Pause",
            "FitPage", "FitWidth", "FitHeight", "Magnet", "MagnetOff",
            "Snapping", "SnappingOff", "Eye", "EyeOff", "Plus", "Close",
            "Pin", "ChevronDown", "ChevronUp", "Grid", "Spectrum", "Eyedropper",
            "quick-access-copy", "quick-access-lock", "quick-access-unlock"
        ]
        var buffers = RustMorphBuffers(initialStrokeCapacity: 8, samplesPerStroke: 24)
        for name in requiredGlyphs {
            let svg = try XCTUnwrap(ShippedGlyph.svgPath(name), "Missing SVG path for \(name)")
            XCTAssertFalse(svg.isEmpty, "Empty SVG path for \(name)")
            XCTAssertNotNil(ShippedGlyph.image(name, size: 16), "Missing rendered image for \(name)")
            let anim = try XCTUnwrap(RustMorphAnimation(fromSVG: svg, toSVG: svg, samplesPerStroke: 24, reducedMotion: false),
                                     "Rust engine rejected SVG path for \(name): \(svg)")
            XCTAssertGreaterThan(anim.strokeCount, 0, "Zero strokes parsed for \(name)")
            XCTAssertTrue(anim.eval(into: &buffers))
            XCTAssertEqual(buffers.activeStrokeCount, anim.strokeCount)
        }
    }

    func testRustFFIMorphAnimationEvaluatesSmoothIntermediateStrokesForStatefulPairs() throws {
        let pairs: [(String, String)] = [
            ("Copy", "Check"),
            ("Lock", "Unlock"),
            ("Unlock", "Lock"),
            ("Play", "Pause"),
            ("Pause", "Play"),
            ("FitPage", "FitWidth"),
            ("FitWidth", "FitHeight"),
            ("FitHeight", "FitPage"),
            ("Magnet", "MagnetOff")
        ]
        var buffers = RustMorphBuffers(initialStrokeCapacity: 8, samplesPerStroke: 24)
        for (from, to) in pairs {
            let fromSVG = try XCTUnwrap(ShippedGlyph.svgPath(from))
            let toSVG = try XCTUnwrap(ShippedGlyph.svgPath(to))
            let anim = try XCTUnwrap(RustMorphAnimation(fromSVG: fromSVG, toSVG: toSVG, samplesPerStroke: 24, reducedMotion: false))
            XCTAssertGreaterThan(anim.strokeCount, 0, "\(from) -> \(to)")

            XCTAssertTrue(anim.eval(into: &buffers))
            let startPoints = Array(buffers.pointsXY.prefix(anim.strokeCount * 24 * 2))

            // Step partway through spring animation.
            var midPoints: [Float] = []
            var sawMoving = false
            for frame in 0..<8 {
                let status = anim.step(dtSeconds: 1.0 / 120.0)
                if status == .moving { sawMoving = true }
                XCTAssertTrue(anim.eval(into: &buffers))
                if frame == 5 {
                    midPoints = Array(buffers.pointsXY.prefix(anim.strokeCount * 24 * 2))
                }
            }
            XCTAssertTrue(sawMoving, "\(from) -> \(to) should animate smoothly")

            // Step until settled.
            var settled = false
            for _ in 0..<400 {
                if anim.step(dtSeconds: 1.0 / 120.0) == .settled {
                    settled = true
                    break
                }
            }
            XCTAssertTrue(settled, "\(from) -> \(to) should settle")
            XCTAssertTrue(anim.eval(into: &buffers))
            let endPoints = Array(buffers.pointsXY.prefix(anim.strokeCount * 24 * 2))

            XCTAssertEqual(startPoints.count, midPoints.count)
            XCTAssertEqual(midPoints.count, endPoints.count)
            XCTAssertTrue(midPoints.allSatisfy(\.isFinite), "\(from) -> \(to) produced non-finite coordinates")

            let movedFromStart = zip(startPoints, midPoints).contains { abs($0 - $1) > 0.05 }
            let differsFromEnd = zip(midPoints, endPoints).contains { abs($0 - $1) > 0.05 }
            XCTAssertTrue(movedFromStart, "\(from) -> \(to) mid-frame should move away from start")
            XCTAssertTrue(differsFromEnd, "\(from) -> \(to) mid-frame should not have snapped to end yet")
        }
    }

    func testRustFFIMidFlightRetargetPreservesContinuityAndZeroBufferReallocation() throws {
        let copySVG = try XCTUnwrap(ShippedGlyph.svgPath("Copy"))
        let checkSVG = try XCTUnwrap(ShippedGlyph.svgPath("Check"))
        let fitWidthSVG = try XCTUnwrap(ShippedGlyph.svgPath("FitWidth"))

        let anim = try XCTUnwrap(RustMorphAnimation(fromSVG: copySVG, toSVG: checkSVG, samplesPerStroke: 24, reducedMotion: false))
        var buffers = RustMorphBuffers(initialStrokeCapacity: 16, samplesPerStroke: 24)
        let initialPointsCap = buffers.pointsXY.count
        let initialStrokeCap = buffers.strokeCounts.count

        // Advance partway through Copy -> Check.
        for _ in 0..<8 {
            XCTAssertEqual(anim.step(dtSeconds: 1.0 / 120.0), .moving)
            XCTAssertTrue(anim.eval(into: &buffers))
        }
        let sharedStrokes = anim.strokeCount
        let beforeRetarget = Array(buffers.pointsXY.prefix(sharedStrokes * 24 * 2))

        // Mid-flight retarget to FitWidth; the current pose must remain continuous at dt = 0.
        XCTAssertTrue(anim.retarget(toSVG: fitWidthSVG))
        XCTAssertTrue(anim.eval(into: &buffers))
        let afterRetarget = Array(buffers.pointsXY.prefix(sharedStrokes * 24 * 2))
        for (a, b) in zip(beforeRetarget, afterRetarget) {
            XCTAssertEqual(a, b, accuracy: 0.001, "Mid-flight retarget must preserve stroke continuity")
        }

        // Run to settlement and confirm pre-sized flat buffers never grew/reallocated.
        var settled = false
        for _ in 0..<400 {
            let status = anim.step(dtSeconds: 1.0 / 120.0)
            XCTAssertTrue(anim.eval(into: &buffers))
            if status == .settled {
                settled = true
                break
            }
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(buffers.pointsXY.count, initialPointsCap)
        XCTAssertEqual(buffers.strokeCounts.count, initialStrokeCap)

        // Reduced motion snaps immediately on creation and retarget.
        let snapped = try XCTUnwrap(RustMorphAnimation(fromSVG: copySVG, toSVG: checkSVG, samplesPerStroke: 24, reducedMotion: true))
        XCTAssertEqual(snapped.step(dtSeconds: 0), .settled)
        XCTAssertTrue(snapped.retarget(toSVG: copySVG))
        XCTAssertEqual(snapped.step(dtSeconds: 0), .settled)
    }

    func testChromeButtonMorphsWhenEnabledAndSnapsImmediatelyWhenDisabledOrReducedMotion() throws {
        _ = NSApplication.shared
        WinShotMotion.policy = { true }
        MorphIconSettings.enabled = true

        let button = ChromeButton("Copy", glyph: "Copy", width: 32, height: 32, glyphOnly: true) {}
        button.setGlyph("Check", morph: true)
        XCTAssertEqual(button.glyph, "Check")
        XCTAssertTrue(button.isMorphingGlyph)
        XCTAssertTrue(button.hasMorphTimer)

        // Mid-flight retarget back to Copy while still animating.
        button.setGlyph("Copy", morph: true)
        XCTAssertEqual(button.glyph, "Copy")
        XCTAssertTrue(button.isMorphingGlyph)

        // Render active morph frame cleanly into an offscreen bitmap.
        let png = try VisualProof.bitmap(button, scale: 2)
        let rendered = try XCTUnwrap(Images.decode(png))
        XCTAssertEqual(rendered.width, 64)
        XCTAssertEqual(rendered.height, 64)

        // Turning off MorphIconSettings snaps immediately with zero timer overhead.
        MorphIconSettings.enabled = false
        button.setGlyph("Check", morph: true)
        XCTAssertEqual(button.glyph, "Check")
        XCTAssertFalse(button.isMorphingGlyph)
        XCTAssertFalse(button.hasMorphTimer)

        // macOS Reduce Motion (WinShotMotion.enabled == false) also snaps with zero timer overhead.
        MorphIconSettings.enabled = true
        WinShotMotion.policy = { false }
        button.setGlyph("Copy", morph: true)
        XCTAssertEqual(button.glyph, "Copy")
        XCTAssertFalse(button.isMorphingGlyph)
        XCTAssertFalse(button.hasMorphTimer)
    }

    func testStatefulControlsWireMorphIconsAcrossEditorQuickAccessPinsRecordingAndMedia() throws {
        _ = NSApplication.shared
        WinShotMotion.policy = { true }
        MorphIconSettings.enabled = true
        let image = try fixtureImage()

        // 1. AnnotationEditor: Copy -> Check, Snapping <-> SnappingOff, Fit mode changes
        let window = AnnotationEditor.makeWindow(prepared: true)
        let editor = AnnotationEditor(project: Project(source: image), window: window,
                                      snaps: true, pin: { _ in }, report: { XCTFail($0.localizedDescription) })
        defer { editor.close() }
        let editorRoot = try XCTUnwrap(editor.window?.contentView)
        let snapBtn = try XCTUnwrap(descendants(editorRoot).compactMap { $0 as? ChromeButton }.first { $0.title == "Snapping" })
        XCTAssertEqual(snapBtn.glyph, "Snapping")
        editor.canvas.snaps = false
        XCTAssertEqual(snapBtn.glyph, "SnappingOff")
        XCTAssertTrue(snapBtn.isMorphingGlyph)

        editor.canvas.fitZoom(axis: 1) // FitWidth
        let fitBtn = try XCTUnwrap(descendants(editorRoot).compactMap { $0 as? ChromeButton }
            .first { $0.accessibilityIdentifier() == "editor-fit-menu-btn" })
        XCTAssertEqual(fitBtn.toolTip, "Page fit: Fit width")
        editor.canvas.fitZoom(axis: 2) // FitHeight
        XCTAssertEqual(fitBtn.toolTip, "Page fit: Fit height")

        editor.copyImage()
        XCTAssertEqual(editor.copyButton?.glyph, "Check")
        XCTAssertEqual(editor.copyButton?.isMorphingGlyph, true)

        // 2. QuickAccess Copy button: quick-access-copy -> Check
        let quick = QuickAccess()
        defer { quick.shutDown() }
        quick.show(image, preferences: .standard, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        let qaCard = try XCTUnwrap(quick.panel?.contentView as? QuickAccessCard)
        let qaCopy = try XCTUnwrap(descendants(qaCard).compactMap { $0 as? ChromeButton }.first { $0.title == "Copy" })
        XCTAssertEqual(qaCopy.glyph, "quick-access-copy")
        qaCard.markCopied()
        XCTAssertEqual(qaCopy.glyph, "Check")
        XCTAssertTrue(qaCopy.isMorphingGlyph)

        // 3. Pin toolbar Lock <-> Unlock
        let pins = Pins()
        defer { pins.closeAll() }
        let beforePinWindows = Set(NSApp.windows)
        pins.add(image, edit: {}, copy: {}, save: {})
        let pinPanel = try XCTUnwrap(NSApp.windows.first {
            !beforePinWindows.contains($0) && $0.title == "Pinned Capture"
        })
        defer { pinPanel.close() }
        let pinSurface = try XCTUnwrap(pinPanel.contentView as? PinSurface)
        let lockBtn = try XCTUnwrap(descendants(pinSurface).compactMap { $0 as? ChromeButton }.first { $0.title == "Lock" })
        XCTAssertEqual(lockBtn.glyph, "quick-access-unlock")
        pinSurface.locked = true
        XCTAssertEqual(lockBtn.glyph, "quick-access-lock")
        XCTAssertTrue(lockBtn.isMorphingGlyph)

        // 4. Recording Control Bar Pause <-> Play
        let recTimer = NSTextField(labelWithString: "00:00")
        let recPanel = RecordingPanel.controlBar(timer: recTimer, pause: {}, restart: {}, stop: {}, discard: {})
        defer { recPanel.close() }
        let recBar = try XCTUnwrap(recPanel.contentView as? RecordingControlBarView)
        let pauseBtn = recBar.actionableButtons[0]
        XCTAssertEqual(pauseBtn.glyph, "Pause")
        recBar.togglePauseState()
        XCTAssertEqual(pauseBtn.glyph, "Play")
        XCTAssertTrue(pauseBtn.isMorphingGlyph)

        // 5. Color Picker Save color (+) -> Check feedback and Grid/Spectrum glyphs
        let suite = "MorphIconsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let picker = ChromeColorPicker(color: .systemRed, preferences: defaults) { _ in }
        let pickerRoot = try XCTUnwrap(picker.contentViewController?.view)
        let pickerButtons = descendants(pickerRoot).compactMap { $0 as? ChromeButton }
        XCTAssertEqual(pickerButtons.first { $0.title == "Preset colors" }?.glyph, "Grid")
        XCTAssertEqual(pickerButtons.first { $0.title == "Color spectrum" }?.glyph, "Spectrum")
        let saveColorBtn = try XCTUnwrap(pickerButtons.first { $0.title == "Save color" })
        XCTAssertEqual(saveColorBtn.glyph, "Plus")
        saveColorBtn.performClick(nil)
        XCTAssertEqual(saveColorBtn.glyph, "Check")
        XCTAssertTrue(saveColorBtn.isMorphingGlyph)

        // 6. MediaEditor (Video & GIF) Play <-> Pause
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let gifEditor = MediaEditor(url: tempDir.appendingPathComponent("demo.gif"), gif: true,
                                    proofImage: image, settingsStore: LocalStore(directory: tempDir), report: { _ in })
        defer { gifEditor.close() }
        let gifRoot = try XCTUnwrap(gifEditor.window?.contentView)
        let gifPlayBtn = try XCTUnwrap(descendants(gifRoot).compactMap { $0 as? ChromeButton }.first { $0.title == "Play" })
        XCTAssertEqual(gifPlayBtn.glyph, "Play")
        gifPlayBtn.performClick(nil)
        XCTAssertEqual(gifPlayBtn.glyph, "Pause")
        XCTAssertTrue(gifPlayBtn.isMorphingGlyph)

        // Disable motion before deferred teardowns so every test window closes synchronously
        // with zero lingering animations or DisplayClock timers.
        WinShotMotion.policy = { false }
        MorphIconSettings.enabled = false
    }

    func testMorphIconsSettingPersistsAcrossSettingsWindowLocalStoreAndWindowsSnapshot() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = LocalStore(directory: tempDir)

        // Default Settings() has morphIcons == true.
        XCTAssertEqual(Settings().morphIcons, true)

        // Legacy JSON omitting morphIcons decodes cleanly and defaults to true via ?? true.
        let legacyJSON = Data(#"{"keepHistory":true,"timer":3,"historyLimit":200}"#.utf8)
        try legacyJSON.write(to: tempDir.appendingPathComponent("settings.json"))
        let loadedLegacy = store.load("settings.json", fallback: Settings())
        XCTAssertTrue(loadedLegacy.morphIcons ?? true)

        // Round-trip false and true via LocalStore.
        var custom = Settings()
        custom.morphIcons = false
        try store.write(custom, as: "settings.json")
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).morphIcons, false)

        custom.morphIcons = true
        try store.write(custom, as: "settings.json")
        XCTAssertEqual(store.load("settings.json", fallback: Settings()).morphIcons, true)

        // Windows snapshot sync for MorphIcons (false, true, and omitted legacy).
        let winOff = Data(#"{"SettingsSchemaVersion":2,"MorphIcons":false}"#.utf8)
        let importedOff = try Settings.importingWindowsSnapshot(data: winOff, preservingSaveFolder: tempDir)
        XCTAssertEqual(importedOff.morphIcons, false)
        XCTAssertFalse(String(decoding: importedOff.windowsSnapshotRemainder ?? Data(), as: UTF8.self).contains("MorphIcons"))

        let winOn = Data(#"{"SettingsSchemaVersion":2,"MorphIcons":true}"#.utf8)
        let importedOn = try Settings.importingWindowsSnapshot(data: winOn, preservingSaveFolder: tempDir)
        XCTAssertEqual(importedOn.morphIcons, true)
        XCTAssertFalse(String(decoding: importedOn.windowsSnapshotRemainder ?? Data(), as: UTF8.self).contains("MorphIcons"))

        let winLegacy = Data(#"{"SettingsSchemaVersion":2}"#.utf8)
        let importedLegacy = try Settings.importingWindowsSnapshot(data: winLegacy, preservingSaveFolder: tempDir)
        XCTAssertEqual(importedLegacy.morphIcons, true)

        // SettingsWindow -> General has "Morph icons" toggle (default ON) + hint, wired live to MorphIconSettings.enabled.
        var latest = loadedLegacy
        MorphIconSettings.enabled = true
        let settingsWindow = SettingsWindow(settings: latest, conflicts: [], dataFolder: tempDir) { next in
            latest = next
            return []
        }
        defer { settingsWindow.close() }
        let root = try XCTUnwrap(settingsWindow.window?.contentView)
        let morphToggle = try XCTUnwrap(descendants(root).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Morph icons" })
        XCTAssertEqual(morphToggle.state, .on)
        let hint = descendants(root).compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "Smoothly morph icons between states using spring physics" }
        XCTAssertNotNil(hint)

        morphToggle.performClick(nil)
        XCTAssertEqual(morphToggle.state, .off)
        XCTAssertEqual(latest.morphIcons, false)
        XCTAssertFalse(MorphIconSettings.enabled)

        morphToggle.performClick(nil)
        XCTAssertEqual(morphToggle.state, .on)
        XCTAssertEqual(latest.morphIcons, true)
        XCTAssertTrue(MorphIconSettings.enabled)
    }
}
