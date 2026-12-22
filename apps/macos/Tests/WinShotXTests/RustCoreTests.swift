import AppKit
import ScreenCaptureKit
import WinShotCoreBridge
import XCTest
@testable import WinShotX

final class RustCoreTests: XCTestCase {
    private let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("evals/fixtures")

    private func png(_ path: String) throws -> CGImage {
        try XCTUnwrap(Images.decode(Data(contentsOf: fixtures.appendingPathComponent(path))))
    }

    func testRustABIAndGeometry() throws {
        XCTAssertEqual(RustCore.abiVersion, 1)
        XCTAssertEqual(RustCore.abiString, "1")
        let bounds = CGRect(x: -40, y: 20, width: 1920, height: 1080)
        let region = CGRect(x: -10, y: 80, width: 600, height: 500)
        XCTAssertEqual(RustCore.intersect(bounds, region), region)
        XCTAssertTrue(RustCore.intersect(bounds, region.offsetBy(dx: 5_000, dy: 0)).isNull)
        let sharedRatios: [Double] = [1, 1.25, 4.0/3, 1.4, 1.5, 1.6, 16.0/9, 1.85, 2.35, 0.8, 0.75, 2.0/3, 9.0/16]
        for (index, ratio) in sharedRatios.enumerated() {
            let crop = try XCTUnwrap(RustCore.recordingAspect(region, bounds: bounds, index: UInt32(index + 1)))
            XCTAssertTrue(bounds.contains(crop))
            XCTAssertEqual(crop.width / crop.height, ratio, accuracy: 0.006)
        }
        XCTAssertEqual(AspectPreset.all.count, 13)
        for preset in AspectPreset.all {
            let crop = AspectPreset.crop(region, ratio: preset.ratio)
            XCTAssertEqual(crop.width / crop.height, preset.ratio, accuracy: 0.000_001)
            XCTAssertTrue(region.contains(crop))
        }
    }

    func testRustColorRoundTrips() throws {
        let parsed = try XCTUnwrap(RustCore.parseColor("#80227FCC"))
        XCTAssertEqual([parsed.r, parsed.g, parsed.b, parsed.a], [34, 127, 204, 128])
        XCTAssertNil(RustCore.parseColor("invalid"))
        let rgb = [0.2, 0.65, 0.8, 1]
        let hsl = try XCTUnwrap(RustCore.convertColor(.rgbToHSL, values: rgb))
        let cmyk = try XCTUnwrap(RustCore.convertColor(.rgbToCMYK, values: rgb))
        for converted in [RustCore.convertColor(.hslToRGB, values: hsl), RustCore.convertColor(.cmykToRGB, values: cmyk)] {
            for (actual, expected) in zip(try XCTUnwrap(converted), rgb).prefix(3) {
                XCTAssertEqual(actual, expected, accuracy: 0.000_001)
            }
        }
    }

    func testRustQRDecodesFourRotationsAndRefusesBlank() throws {
        for angle in ["000", "090", "180", "270"] {
            XCTAssertEqual(try RustCore.decodeQR(png("qr-vectors/qr-\(angle).png")), "WINSHOT-X-QR-01")
        }
        XCTAssertNil(try RustCore.decodeQR(png("qr-vectors/blank.png")))
    }

    func testRustScrollFinishesFixtureAndConsumesSession() throws {
        for (name, horizontal, shifts) in [
            ("vertical", false, [29, 29, 26]), ("upward", false, [-27, -30, -27]),
            ("horizontal", true, [32, 35, 28])
        ] {
            let dir = "scroll-vectors/\(name)"
            let session = try RustScroll(first: png("\(dir)/frame-00.png"), horizontal: horizontal)
            for (index, shift) in shifts.enumerated() {
                XCTAssertEqual(try session.feed(png("\(dir)/frame-0\(index + 1).png")), shift)
            }
            let result = try session.finish()
            let reference = try png("\(dir)/stitched.png")
            XCTAssertEqual(result.width, reference.width)
            XCTAssertEqual(result.height, reference.height)
            XCTAssertEqual(try RustCore.encodeWebP(result), try RustCore.encodeWebP(reference))
            XCTAssertThrowsError(try session.finish())
        }
    }

    func testScrollingTrackingRecoversAndCanFinishOnlyTheMatchedPixels() throws {
        let directory = "scroll-vectors/vertical"
        let first = try png("\(directory)/frame-00.png")
        let second = try png("\(directory)/frame-01.png")
        let third = try png("\(directory)/frame-02.png")
        let fourth = try png("\(directory)/frame-03.png")
        let canvas = try XCTUnwrap(Images.context(first.width, first.height))
        canvas.setFillColor(gray: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: first.width, height: first.height))
        let lost = try XCTUnwrap(canvas.makeImage())

        let expected = try RustScroll(first: first, horizontal: false)
        XCTAssertEqual(try expected.track(second), .moved(29))
        let matched = try expected.finish()

        let partial = try RustScroll(first: first, horizontal: false)
        XCTAssertEqual(try partial.track(first), .stationary)
        XCTAssertEqual(try partial.track(second), .moved(29))
        XCTAssertEqual(try partial.track(lost), .lost)
        XCTAssertEqual(try partial.track(second), .stationary)
        XCTAssertEqual(try RustCore.encodeWebP(partial.finish(partial: true)), try RustCore.encodeWebP(matched))
        XCTAssertThrowsError(try partial.finish(partial: true))

        let resumed = try RustScroll(first: first, horizontal: false)
        XCTAssertEqual(try resumed.track(second), .moved(29))
        XCTAssertEqual(try resumed.track(lost), .lost)
        XCTAssertEqual(try resumed.track(third), .moved(29))
        XCTAssertEqual(try resumed.track(fourth), .moved(26))
        XCTAssertEqual(try RustCore.encodeWebP(resumed.finish()), try RustCore.encodeWebP(png("\(directory)/stitched.png")))
    }

    func testRustLosslessWebPPreservesStraightAlphaPixels() throws {
        let pixels = Data([10, 20, 58, 128, 25, 74, 228, 255, 0, 0, 0, 0, 134, 5, 60, 27])
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue))
        let image = try XCTUnwrap(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
                                         bytesPerRow: 8, space: color, bitmapInfo: info, provider: provider,
                                         decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let webp = try RustCore.encodeWebP(image)
        XCTAssertEqual(String(decoding: webp[8..<12], as: UTF8.self), "WEBP")
        let opened = try RustCore.decodeWebP(webp)
        XCTAssertEqual(opened.width, 2)
        XCTAssertEqual(opened.height, 2)
        let decoded = try XCTUnwrap(opened.dataProvider?.data)
        XCTAssertEqual(decoded as Data, pixels)
        XCTAssertNil(try? RustCore.decodeWebP(Data(webp.prefix(16))))
    }

    func testFastPNGSavesAnAlphaImageToDisk() throws {
        let context = try XCTUnwrap(Images.context(3, 2))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        context.fill(CGRect(x: 0, y: 1, width: 3, height: 1))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 2, y: 0, width: 1, height: 1))
        let source = try XCTUnwrap(context.makeImage())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try Images.png(source).write(to: url, options: .atomic)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(Array(data.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        let result = try XCTUnwrap(Images.decode(data))
        XCTAssertEqual(result.width, 3)
        XCTAssertEqual(result.height, 2)
        XCTAssertEqual(try RustCore.encodeWebP(result), try RustCore.encodeWebP(source))
    }

    func testScrollStitchesScreenFramesWithSmallColorChanges() throws {
        let width = 80, height = 100, shift = 30
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue))
        func frame(offset: Int, noise: Int, period: Int = .max) throws -> CGImage {
            var pixels = Data()
            for y in offset..<offset + height {
                let row = y % period
                for x in 0..<width {
                    let value = 16 + ((row * 73) ^ (x * 13) ^ (row * row)) % 192 + noise
                    pixels.append(contentsOf: [UInt8(value), UInt8(value + 4), UInt8(value + 8), 255])
                }
            }
            let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
            return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                         bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmap,
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        }
        let stitcher = ScrollStitcher(try frame(offset: 0, noise: 0), direction: .down)
        XCTAssertTrue(stitcher.add(try frame(offset: shift, noise: 2)))
        XCTAssertTrue(stitcher.add(try frame(offset: shift * 2, noise: 0)))
        XCTAssertEqual(stitcher.output()?.height, height + 2 * shift)

        let repeating = ScrollStitcher(try frame(offset: 0, noise: 0, period: 8), direction: .down)
        XCTAssertFalse(repeating.add(try frame(offset: shift, noise: 2, period: 8)))
        XCTAssertNil(repeating.output())
    }

    @MainActor
    func testLiveScreenScroll() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1",
                         "Set WINSHOT_TEST_LIVE_SCROLL=1 in a desktop session with Screen Recording access.")
        guard CGPreflightScreenCaptureAccess() else {
            return XCTFail("The test process needs Screen Recording access.")
        }
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        app.setActivationPolicy(.accessory)
        defer { app.setActivationPolicy(policy) }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let display = try XCTUnwrap(content.displays.first { $0.displayID == CGMainDisplayID() })
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let scale = CGFloat(filter.pointPixelScale)
        let crop = CGRect(x: 100, y: 100, width: 800, height: 600)
        let frame = CGRect(x: screen.frame.minX + crop.minX / scale,
                           y: screen.frame.maxY - crop.maxY / scale,
                           width: crop.width / scale, height: crop.height / scale)
        let window = NSPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.setFrame(frame, display: false)
        window.level = .screenSaver
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = NSImageView(frame: CGRect(origin: .zero, size: frame.size))
        view.imageScaling = .scaleAxesIndependently
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let snapshot = ScreenCapture.ScrollSnapshot(filter, pixels: crop)

        for dense in [false, true] {
            let context = try XCTUnwrap(Images.context(800, 1320))
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 1320))
            for row in 0..<1320 {
                let value = (row &* 16_777_619) ^ (row &* row &* 1_831_565_813)
                context.setFillColor(red: CGFloat((value >> 16) & 255) / 255,
                                     green: CGFloat((value >> 8) & 255) / 255,
                                     blue: CGFloat(value & 255) / 255, alpha: 1)
                if dense || row % 59 < 45 {
                    context.fill(CGRect(x: dense ? 0 : (row / 59 * 157) % 300, y: row,
                                        width: dense ? 800 : 400, height: 1))
                }
            }
            let source = try XCTUnwrap(context.makeImage())
            var session: RustScroll?
            var frames: [(offset: Int, image: CGImage)] = []
            for offset in [0, 180, 360, 540, 720] {
                let part = try XCTUnwrap(source.cropping(to: CGRect(x: 0, y: offset, width: 800, height: 600)))
                view.image = NSImage(cgImage: part, size: frame.size)
                window.display()
                try await Task.sleep(for: .milliseconds(180))
                let captured = try await snapshot.image()
                frames.append((offset, captured))
                if let session {
                    XCTAssertEqual(try session.feed(captured), 180)
                } else {
                    session = try RustScroll(first: captured, horizontal: false)
                }
            }
            let stitched = try XCTUnwrap(session).finish()
            XCTAssertEqual(stitched.width, 800)
            XCTAssertEqual(stitched.height, 1320)
            for frame in frames {
                let crop = try XCTUnwrap(stitched.cropping(to: CGRect(x: 0, y: frame.offset, width: 800, height: 600)))
                XCTAssertEqual(try RustCore.encodeWebP(crop), try RustCore.encodeWebP(frame.image),
                               "Stitched pixels differ at scroll offset \(frame.offset)")
            }
        }
    }

    func testRustV1ProjectRoundTripAndDestructiveRedaction() throws {
        let fixture = fixtures.appendingPathComponent("project-v1-sample/annotation-suite.winshot")
        let project = try Project.read(fixture)
        let rust = try project.makeRustProject()
        let reopened = try RustProject(data: rust.save())
        let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: reopened.schema()) as? [String: Any])
        let marks = try XCTUnwrap(schema["annotations"] as? [[String: Any]])
        XCTAssertEqual(marks.map { $0["type"] as? String }, project.marks.map(\.kind))
        let redactions = marks.filter { $0["type"] as? String == "redact" }
        XCTAssertEqual(redactions.count, 1)
        try reopened.setSchema(JSONSerialization.data(withJSONObject: ["version": 1, "annotations": redactions]))
        let flat = try XCTUnwrap(Images.decode(reopened.flatten()))
        let expected = try png("project-v1-sample/blackout-expected.png")
        XCTAssertEqual(try RustCore.encodeWebP(flat), try RustCore.encodeWebP(expected))
        let editable = try XCTUnwrap(reopened.image())
        XCTAssertNotEqual(try RustCore.encodeWebP(editable), try RustCore.encodeWebP(flat))

        let source = try png("scroll-vectors/vertical/frame-00.png")
        let area = CGRect(x: 4, y: 4, width: 20, height: 20)
        let before = ScreenColor.sample(source, x: 9, y: 9)
        for effect in [RustCore.Effect.blur(radius: 3), .mosaic(cell: 6, seed: 7), .blackout] {
            let image = try RustCore.effect(source, area: area, effect)
            XCTAssertEqual(ScreenColor.sample(image, x: 0, y: 0), ScreenColor.sample(source, x: 0, y: 0))
            XCTAssertNotEqual(ScreenColor.sample(image, x: 9, y: 9), before)
            if case .blackout = effect {
                XCTAssertEqual(ScreenColor.sample(image, x: 9, y: 9)?.hex, "#000000")
            }
        }
    }

    func testRustV1RoundTripKeepsSparseMacImageIDsAndUnusedImages() throws {
        let source = try png("qr-vectors/qr-000.png")
        let original = Project(source: source, marks: [Mark(fields: ["type": "image", "image": 7, "rect": [0, 0, 8, 8]])],
                               images: [7: source, 42: source])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".winshot")
        defer { try? FileManager.default.removeItem(at: url) }
        try original.write(to: url)
        let reopened = try Project.read(url)
        XCTAssertEqual(Set(reopened.images.keys), [7, 42])
        XCTAssertEqual(reopened.marks.first?.fields["image"] as? Int, 7)
    }

    func testRustGIFPlanDoesNotRepeatEndpointsAndKeepsCumulativeTiming() throws {
        let plan = try GIFTiming.plan(4, fps: 40, pingPong: true)
        XCTAssertEqual(plan.map(\.index), [0, 1, 2, 3, 2, 1])
        XCTAssertEqual(plan.map(\.delay), [3, 2, 3, 2, 3, 2])
    }
}
