import AppKit
import ScreenCaptureKit
import XCTest
@testable import WinShotX

final class RoundedCornersCleanlinessTests: XCTestCase {
    @MainActor
    func testBorderlessPanelSurfacesClipWithContinuousCorners() throws {
        _ = NSApplication.shared
        let quick = QuickAccess()
        defer { quick.dismiss() }
        let source = try fixture()
        quick.show(source, present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
        try checkSurface(XCTUnwrap(quick.panel), radius: 11)

        let pins = Pins()
        defer { pins.closeAll() }
        let known = Set(NSApp.windows.map(ObjectIdentifier.init))
        pins.add(source, border: true, edit: {}, copy: {}, save: {})
        let pin = try XCTUnwrap(NSApp.windows.first {
            $0.title == "Pinned Capture" && !known.contains(ObjectIdentifier($0))
        } as? RecordingPanel)
        try checkSurface(pin, radius: 7)
        pin.resizeSurface(to: CGSize(width: 220, height: 137))
        try checkSurface(pin, radius: 7)
        XCTAssertEqual(pin.contentView?.layer?.borderWidth, 1)
        XCTAssertEqual(pin.contentView?.bounds.size, CGSize(width: 220, height: 137))

        let hud = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:24"),
                                            pause: {}, restart: {}, stop: {}, discard: {})
        try checkSurface(hud, radius: 20)
        let countdown = RecordingPanel.countdown(label: NSTextField(labelWithString: "3"))
        try checkSurface(countdown, radius: 16)
        let choice = RecordingChoice(pixels: CGSize(width: 640, height: 400), defaults: .standard, preferGIF: false)
        XCTAssertFalse(choice.panel.isOpaque)
        XCTAssertEqual(choice.panel.backgroundColor, .clear)
        let cards = try XCTUnwrap(choice.panel.contentView).subviews.filter { $0.layer?.cornerRadius == 14 }
        XCTAssertEqual(cards.count, 2)
        for card in cards {
            XCTAssertEqual(card.layer?.cornerCurve, .continuous)
            XCTAssertEqual(card.layer?.masksToBounds, true)
        }
    }

    @MainActor
    func testFrostedThumbnailKeepsOpaqueEdgesAtDifferentAspectRatios() throws {
        _ = NSApplication.shared
        for (width, height) in [(320, 200), (17, 63), (614, 73), (1, 1)] {
            let context = try XCTUnwrap(Images.context(width, height))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let quick = QuickAccess()
            defer { quick.dismiss() }
            quick.show(try XCTUnwrap(context.makeImage()), present: false, copy: {}, save: {}, edit: {}, pin: {}, text: {})
            let card = try XCTUnwrap(quick.panel?.contentView)
            let thumbnail = try XCTUnwrap(card.subviews.first as? NSImageView)
            let image = try XCTUnwrap(thumbnail.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let raster = try Raster(image)
            let perimeter = (0..<raster.width).flatMap { [raster.pixel($0, 0), raster.pixel($0, raster.height - 1)] }
                + (0..<raster.height).flatMap { [raster.pixel(0, $0), raster.pixel(raster.width - 1, $0)] }
            XCTAssertTrue(perimeter.allSatisfy { $0 == [255, 255, 255, 255] }, "\(width)×\(height)")
        }
    }

    @MainActor
    func testRoundedEditorExportUsesSourceAlphaForShadow() throws {
        let width = 100, height = 80
        let context = try XCTUnwrap(Images.context(width, height))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.clear(CGRect(x: 28, y: 18, width: 44, height: 44))
        let project = Project(source: try XCTUnwrap(context.makeImage()),
                              backdrop: ["radius": 16, "padding": 12, "stops": [String](), "shadow": false])
        let exported = try Raster(XCTUnwrap(Images.decode(Renderer.sanitizedPNG(project))))
        XCTAssertEqual(exported.pixel(12, 12), [0, 0, 0, 0])
        let corner = (12..<28).flatMap { y in (12..<28).map { exported.pixel($0, y) } }
        let edge = corner.filter { (5..<250).contains($0[3]) }
        XCTAssertFalse(edge.isEmpty)
        XCTAssertTrue(edge.allSatisfy { abs($0[0] - $0[3]) <= 1 && abs($0[1] - $0[3]) <= 1 && abs($0[2] - $0[3]) <= 1 })
        var shadowed = project
        shadowed.backdrop?["shadow"] = true
        shadowed.backdrop?["shadowBlur"] = 3.0
        let shadow = try Raster(Renderer.flattened(shadowed))
        XCTAssertEqual(shadow.pixel(62, 52), [0, 0, 0, 0], "The source's transparent center must stay clear")
        let outsideSource = (0..<shadow.height).filter { $0 < 12 || $0 >= 92 }
        XCTAssertTrue(outsideSource.contains { (1..<255).contains(shadow.pixel(62, $0)[3]) },
                      "The clipped source should still cast a shadow")
    }

    @MainActor
    func testLiveWindowCornersOverThreeWallpapers() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["WINSHOT_TEST_LIVE_SCROLL"] == "1", "Requires the live desktop fixtures.")
        XCTAssertTrue(CGPreflightScreenCaptureAccess())
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        app.setActivationPolicy(.accessory)
        defer { app.setActivationPolicy(policy) }
        let folder = environment["WINSHOT_CORNER_PROOF_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let folder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let source = try fixture()
        let quick = QuickAccess()
        defer { quick.dismiss() }
        for light in [true, false] {
            quick.show(source, present: true, light: light, copy: {}, save: {}, edit: {}, pin: {}, text: {})
            let panel = try XCTUnwrap(quick.panel)
            let card = try XCTUnwrap(panel.contentView)
            let theme = light ? "light" : "dark"
            for hovered in [false, true] {
                let event = try XCTUnwrap(NSEvent.enterExitEvent(with: hovered ? .mouseEntered : .mouseExited,
                    location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
                if hovered { card.mouseEntered(with: event) } else { card.mouseExited(with: event) }
                try await checkWindow(panel, name: "quick-\(theme)-\(hovered ? "hover" : "idle")", radius: 11,
                                      brightThumbnail: true, folder: folder)
            }
            quick.dismiss()
        }

        let pins = Pins()
        defer { pins.closeAll() }
        let known = Set(app.windows.map(ObjectIdentifier.init))
        pins.add(source, border: true, edit: {}, copy: {}, save: {})
        let pin = try XCTUnwrap(app.windows.first {
            $0.title == "Pinned Capture" && !known.contains(ObjectIdentifier($0))
        } as? RecordingPanel)
        try await checkWindow(pin, name: "pin", radius: 7, brightThumbnail: true, folder: folder)
        pin.resizeSurface(to: CGSize(width: 384, height: 240))
        try await checkWindow(pin, name: "pin-resized", radius: 7, brightThumbnail: true, folder: folder)
        pins.closeAll()

        let hud = RecordingPanel.controlBar(timer: NSTextField(labelWithString: "00:24"),
                                            pause: {}, restart: {}, stop: {}, discard: {})
        let countdown = RecordingPanel.countdown(label: NSTextField(labelWithString: "3"))
        let scrolling = ScrollingCapture.makeHUD(status: NSTextField(labelWithString: "Scroll slowly within the selected area."),
            buttons: ["Auto-scroll", "Done", "Cancel"].map { NSButton(title: $0, target: nil, action: nil) })
        XCTAssertTrue(scrolling.styleMask.contains(.titled))
        for (panel, name, radius) in [(hud, "recording", CGFloat(20)), (countdown, "countdown", 16), (scrolling, "scrolling", 0)] {
            defer { panel.close() }
            panel.center()
            panel.hidesOnDeactivate = false
            panel.orderFrontRegardless()
            try await checkWindow(panel, name: name, radius: radius, folder: folder)
        }
    }

    @MainActor
    private func checkSurface(_ panel: NSPanel, radius: CGFloat) throws {
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.backgroundColor, .clear)
        XCTAssertTrue(panel.hasShadow)
        let content = try XCTUnwrap(panel.contentView)
        XCTAssertTrue(content.wantsLayer)
        XCTAssertEqual(content.layer?.cornerRadius, radius)
        XCTAssertEqual(content.layer?.cornerCurve, .continuous)
        XCTAssertEqual(content.layer?.masksToBounds, true)
    }

    @MainActor
    private func checkWindow(_ panel: NSPanel, name: String, radius: CGFloat, brightThumbnail: Bool = false,
                             folder: URL?) async throws {
        if radius > 0 { try checkSurface(panel, radius: radius) }
        panel.display()
        try await Task.sleep(for: .milliseconds(350))
        let windows = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).windows
        let window = try XCTUnwrap(windows.first { $0.windowID == CGWindowID(panel.windowNumber) }, name)
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.width = Int((window.frame.width * scale).rounded())
        config.height = Int((window.frame.height * scale).rounded())
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = false
        config.captureResolution = .best
        // ScreenCaptureKit borrows this color until it copies the configuration.
        let clear = NSColor.clear.cgColor
        config.backgroundColor = clear
        defer { withExtendedLifetime(clear) {} }
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let raw = try Raster(image)
        let cornerSide = Int((radius > 0 ? radius + 2 : 22) * scale)
        let corners = (0..<4).map { index in
            (0..<cornerSide).flatMap { y in
                (0..<cornerSide).map { x in
                    raw.pixel(index.isMultiple(of: 2) ? x : raw.width - 1 - x,
                              index < 2 ? y : raw.height - 1 - y)[3]
                }
            }
        }
        let clearCounts = corners.map { $0.filter { $0 <= 1 }.count }
        let edgeCounts = corners.map { $0.filter { (5..<200).contains($0) }.count }
        XCTAssertTrue(clearCounts.allSatisfy { $0 > 0 }, "\(name) clear corner pixels: \(clearCounts)")
        XCTAssertTrue(edgeCounts.allSatisfy { $0 > 0 }, "\(name) anti-aliased corner pixels: \(edgeCounts)")
        if radius > 0 {
            for corner in corners.dropFirst() {
                let difference = zip(corners[0], corner).reduce(0) { $0 + abs($1.0 - $1.1) }
                XCTAssertLessThanOrEqual(Double(difference) / Double(corner.count), 3, name)
            }
        }

        let padding = Int(12 * scale)
        for (wallpaper, rgb) in [("gray", [230, 235, 242]), ("white", [255, 255, 255]), ("dark", [24, 26, 32])] {
            let context = try XCTUnwrap(Images.context(raw.width + 2 * padding, raw.height + 2 * padding))
            context.setFillColor(red: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255, blue: CGFloat(rgb[2]) / 255, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
            context.draw(image, in: CGRect(x: padding, y: padding, width: raw.width, height: raw.height))
            let composite = try XCTUnwrap(context.makeImage())
            let pixels = try Raster(composite)
            var outside = 0, fringe = 0, inner = 0
            for index in 0..<4 {
                for y in 0..<cornerSide {
                    for x in 0..<cornerSide {
                        let px = index.isMultiple(of: 2) ? x : raw.width - 1 - x
                        let py = index < 2 ? y : raw.height - 1 - y
                        let pixel = pixels.pixel(px + padding, py + padding)
                        let alpha = corners[index][y * cornerSide + x]
                        // Check the outer tips independently of the captured alpha mask.
                        if x + y < max(1, Int((radius > 0 ? radius : 5) * scale * 0.18)),
                           pixel.prefix(3).elementsEqual(rgb) == false { outside += 1 }
                        if brightThumbnail, wallpaper != "dark", alpha >= 250,
                           min(x, y) >= Int(scale), min(x, y) <= Int(4 * scale) {
                            inner += 1
                            if pixel.prefix(3).min()! < 145 { fringe += 1 }
                        }
                    }
                }
            }
            XCTAssertEqual(outside, 0, "\(name) on \(wallpaper): changed pixels at the outer corner tips")
            XCTAssertEqual(fringe, 0, "\(name) on \(wallpaper): dark thumbnail edge pixels")
            if brightThumbnail, wallpaper != "dark" { XCTAssertGreaterThan(inner, 0, name) }
            print("Corner proof \(name)/\(wallpaper): clear=\(clearCounts), antialiased=\(edgeCounts), outside=\(outside), inner=\(inner), darkFringe=\(fringe)")
            if let folder {
                let file = folder.appendingPathComponent("\(name)-\(wallpaper).png")
                try Images.png(composite).write(to: file)
                try writeCornerCrops(composite, side: padding + Int(24 * scale),
                                     to: folder.appendingPathComponent("\(name)-\(wallpaper)-corners-4x.png"))
            }
        }
    }

    private func fixture() throws -> CGImage {
        let context = try XCTUnwrap(Images.context(320, 200))
        context.setFillColor(red: 0.95, green: 0.97, blue: 0.99, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        context.setFillColor(red: 0.42, green: 0.59, blue: 0.84, alpha: 1)
        context.fill(CGRect(x: 44, y: 124, width: 232, height: 27))
        context.setFillColor(red: 0.79, green: 0.86, blue: 0.95, alpha: 1)
        for x in [44, 124, 204] { context.fill(CGRect(x: x, y: 44, width: 72, height: 64)) }
        return try XCTUnwrap(context.makeImage())
    }

    private func writeCornerCrops(_ image: CGImage, side: Int, to url: URL) throws {
        let size = side * 4
        let context = try XCTUnwrap(Images.context(size * 2, size * 2))
        context.interpolationQuality = .none
        for column in 0..<2 {
            for row in 0..<2 {
                let crop = try XCTUnwrap(image.cropping(to: CGRect(x: column * (image.width - side),
                    y: row * (image.height - side), width: side, height: side)))
                context.draw(crop, in: CGRect(x: column * size, y: (1 - row) * size, width: size, height: size))
            }
        }
        try Images.png(XCTUnwrap(context.makeImage())).write(to: url)
    }

    private struct Raster {
        let context: CGContext
        let bytes: UnsafePointer<UInt8>
        var width: Int { context.width }
        var height: Int { context.height }

        init(_ image: CGImage) throws {
            context = try XCTUnwrap(Images.context(image.width, image.height))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            bytes = UnsafePointer(try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self))
        }

        func pixel(_ x: Int, _ y: Int) -> [Int] {
            let offset = y * context.bytesPerRow + x * 4
            return (0..<4).map { Int(bytes[offset + $0]) }
        }
    }
}
